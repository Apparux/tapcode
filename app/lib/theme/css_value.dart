// CSS 的值（主題的設計變數）：網頁端交給瀏覽器算，App 自己算。
// - 拆成節點：照 postcss-value-parser（網頁端 scripts/theme-check/themeCheck.ts 驗證主題時用的）的分法：字（word）、字串、
//   分隔（, / :）、空白、註解、函式（裡面再拆）。驗證（lib/logic/theme_check.dart）與推導（theme_look.dart）都用這一份。
// - 顏色：#rgb、#rgba、#rrggbb、#rrggbbaa、CSS 的顏色名稱（含 transparent），rgb()／rgba()、hsl()／hsla()、hwb()、lab()、
//   lch()、oklab()、oklch()、color(srgb | srgb-linear | display-p3 | xyz | xyz-d50 | xyz-d65 …)，color-mix() 與 light-dark()。
//   照 CSS Color 4／5：各色彩空間的值照原樣留著（不先截到 sRGB），color-mix 在指定的空間裡混（不透明度先乘進去、色相走
//   指定的那一段弧、彩度是 0 的色相不算數），最後才換成 sRGB、各分量截斷（跟 Chromium 畫到 sRGB 一樣）。
// - 陰影：box-shadow 的每一層（px 的長度、顏色、inset）。
// 認不得的寫法（currentcolor、相對色彩語法、calc()、em／rem 這類）一律傳回 null，用的地方照官方的值。
import 'dart:math' as math;

import 'package:flutter/painting.dart';

// ---------------------------------------------------------------------------------------------------------------
// 節點

/// postcss-value-parser 的一個節點。
sealed class CssNode {
  const CssNode();
}

/// 字：識別字、數字帶單位、#色碼、關鍵字（`12px`、`#fff`、`transparent`、`--bg`）。
class CssWord extends CssNode {
  const CssWord(this.value);
  final String value;

  @override
  String toString() => value;
}

/// 引號裡的字串（顏色從來不會有）。
class CssString extends CssNode {
  const CssString(this.value, this.quote);
  final String value;
  final String quote;

  @override
  String toString() => '$quote$value$quote';
}

/// 分隔：`,`、`/`、`:`。
class CssDiv extends CssNode {
  const CssDiv(this.value);
  final String value;

  @override
  String toString() => value;
}

/// 空白。
class CssBlank extends CssNode {
  const CssBlank();

  @override
  String toString() => ' ';
}

/// 註解（`/* … */`）。
class CssComment extends CssNode {
  const CssComment(this.value);
  final String value;

  @override
  String toString() => '/*$value*/';
}

/// 函式：`name(…)`（沒有名稱的是單純的括號）；`url(` 裡面不再拆。
class CssFunction extends CssNode {
  const CssFunction(this.name, this.nodes);
  final String name;
  final List<CssNode> nodes;

  /// 小寫的名稱（CSS 的函式名稱不分大小寫）。
  String get lower => name.toLowerCase();

  @override
  String toString() => '$name(${stringifyCss(nodes)})';
}

/// 把一段 CSS 的值拆成節點。括號不成對、字串沒收尾時照瀏覽器盡量讀（收到最後）。
List<CssNode> parseCss(String text) => _Parser(text).nodes(top: true);

/// 節點換回文字（分隔前後不留空白、空白收成一個）。
String stringifyCss(List<CssNode> nodes) => nodes.map((node) => node.toString()).join();

/// 拿掉空白與註解（themeCheck.ts 的 meaningful）。
List<CssNode> meaningful(List<CssNode> nodes) => [
  for (final node in nodes)
    if (node is! CssBlank && node is! CssComment) node,
];

/// 走遍每個節點（含函式裡面的）。
void walkCss(List<CssNode> nodes, void Function(CssNode node) visit) {
  for (final node in nodes) {
    visit(node);
    if (node is CssFunction) walkCss(node.nodes, visit);
  }
}

/// 照某種分隔切開（只切這一層，函式裡面的不切）；每一段不含分隔本身。
List<List<CssNode>> splitCss(List<CssNode> nodes, String div) {
  final parts = <List<CssNode>>[[]];
  for (final node in nodes) {
    if (node is CssDiv && node.value == div) {
      parts.add([]);
    } else {
      parts.last.add(node);
    }
  }
  return parts;
}

class _Parser {
  _Parser(this.text);

  final String text;
  var _at = 0;

  bool get _done => _at >= text.length;

  static bool _space(String char) => char == ' ' || char == '\n' || char == '\t' || char == '\r' || char == '\f';

  List<CssNode> nodes({bool top = false}) {
    final out = <CssNode>[];
    while (!_done) {
      final char = text[_at];
      if (char == ')') {
        if (top) {
          // 多出來的右括號：照字留著（驗證會因為認不得而不收）。
          out.add(const CssWord(')'));
          _at++;
          continue;
        }
        return out;
      }
      if (_space(char)) {
        while (!_done && _space(text[_at])) {
          _at++;
        }
        out.add(const CssBlank());
        continue;
      }
      if (char == ',' || char == '/' || char == ':') {
        if (char == '/' && _at + 1 < text.length && text[_at + 1] == '*') {
          final end = text.indexOf('*/', _at + 2);
          final close = end < 0 ? text.length : end;
          out.add(CssComment(text.substring(_at + 2, close)));
          _at = end < 0 ? text.length : end + 2;
          continue;
        }
        // 分隔前後的空白算在分隔裡（postcss-value-parser 的 before、after）。
        if (out.isNotEmpty && out.last is CssBlank) out.removeLast();
        out.add(CssDiv(char));
        _at++;
        while (!_done && _space(text[_at])) {
          _at++;
        }
        continue;
      }
      if (char == '"' || char == "'") {
        _at++;
        final start = _at;
        while (!_done && text[_at] != char) {
          if (text[_at] == r'\') _at++;
          _at++;
        }
        out.add(CssString(text.substring(start, math.min(_at, text.length)), char));
        _at++;
        continue;
      }
      if (char == '(') {
        _at++;
        out.add(CssFunction('', _inner()));
        continue;
      }
      // 字：到空白、分隔、括號、引號為止。
      final start = _at;
      while (!_done) {
        final next = text[_at];
        if (_space(next) ||
            next == ',' ||
            next == '/' ||
            next == ':' ||
            next == '(' ||
            next == ')' ||
            next == '"' ||
            next == "'") {
          break;
        }
        _at++;
      }
      final word = text.substring(start, _at);
      if (!_done && text[_at] == '(') {
        _at++;
        if (word.toLowerCase() == 'url') {
          // url( 裡面照原樣是一個字（沒有引號時）或一個字串。
          final close = text.indexOf(')', _at);
          final end = close < 0 ? text.length : close;
          final inner = text.substring(_at, end).trim();
          _at = close < 0 ? text.length : close + 1;
          out.add(CssFunction(word, [CssWord(inner)]));
          continue;
        }
        out.add(CssFunction(word, _inner()));
        continue;
      }
      out.add(CssWord(word));
    }
    return out;
  }

  /// 括號裡面：拆到對應的右括號（前後的空白拿掉，跟 postcss-value-parser 一樣放在 before、after）。
  List<CssNode> _inner() {
    final inner = nodes();
    if (!_done && text[_at] == ')') _at++;
    while (inner.isNotEmpty && inner.first is CssBlank) {
      inner.removeAt(0);
    }
    while (inner.isNotEmpty && inner.last is CssBlank) {
      inner.removeLast();
    }
    return inner;
  }
}

// ---------------------------------------------------------------------------------------------------------------
// 顏色

/// 色彩空間（CSS Color 4 的那幾種；hsl、hwb 是 sRGB 換個寫法）。
enum CssSpace {
  srgb,
  srgbLinear,
  displayP3,
  a98Rgb,
  prophotoRgb,
  rec2020,
  xyzD50,
  xyzD65,
  lab,
  lch,
  oklab,
  oklch,
  hsl,
  hwb;

  /// 色相在第幾個分量（沒有色相的是 -1）。
  int get hueAt => switch (this) {
    lch || oklch => 2,
    hsl || hwb => 0,
    _ => -1,
  };
}

/// 一個 CSS 顏色：在它自己的色彩空間裡的三個分量與不透明度（還沒截到 sRGB）；分量是 null 的是 `none`（混色時照另一個）。
class CssColor {
  const CssColor(this.space, this.c0, this.c1, this.c2, [this.alpha = 1]);

  final CssSpace space;
  final double? c0;
  final double? c1;
  final double? c2;

  /// 0–1；null 是 `none`。
  final double? alpha;

  List<double?> get components => [c0, c1, c2];

  /// 換到另一個色彩空間（`none` 的分量照 0 算，色相變得不算數的換成 null）。
  CssColor to(CssSpace target) {
    if (target == space) return this;
    final xyz = _toXyz65(space, [c0 ?? 0, c1 ?? 0, c2 ?? 0]);
    final out = _fromXyz65(target, xyz);
    return CssColor(target, out[0], out[1], out[2], alpha);
  }

  /// 畫得出來的顏色：換成 sRGB，各分量截在 0–1。
  Color toColor() {
    final srgb = to(CssSpace.srgb);
    double channel(double? value) => (value ?? 0).isNaN ? 0 : (value ?? 0).clamp(0.0, 1.0);
    return Color.from(
      alpha: (alpha ?? 0).clamp(0.0, 1.0),
      red: channel(srgb.c0),
      green: channel(srgb.c1),
      blue: channel(srgb.c2),
    );
  }

  @override
  String toString() => 'CssColor($space, $c0, $c1, $c2, $alpha)';
}

/// 解析一個顏色（var() 要先換掉）；[dark] 是現在的深淺（`light-dark()` 照它挑）。認不得是 null。
Color? cssColorOf(String text, {bool dark = false}) => parseCssColor(text, dark: dark)?.toColor();

/// 解析一個顏色，留在它自己的色彩空間。
CssColor? parseCssColor(String text, {bool dark = false}) {
  final nodes = meaningful(parseCss(text.trim()));
  return nodes.length == 1 ? colorNode(nodes.single, dark: dark) : null;
}

/// 一個節點是顏色（字或函式）時解出來。
CssColor? colorNode(CssNode node, {bool dark = false}) {
  if (node is CssWord) return _wordColor(node.value);
  if (node is! CssFunction) return null;
  final args = meaningful(node.nodes);
  return switch (node.lower) {
    'rgb' || 'rgba' => _rgb(args),
    'hsl' || 'hsla' => _hsl(args),
    'hwb' => _hwb(args),
    'lab' => _lab(args, oklab: false),
    'oklab' => _lab(args, oklab: true),
    'lch' => _lch(args, oklch: false),
    'oklch' => _lch(args, oklch: true),
    'color' => _colorFunction(args),
    'color-mix' => _colorMix(node.nodes, dark: dark),
    'light-dark' => _lightDark(node.nodes, dark: dark),
    _ => null,
  };
}

CssColor? _wordColor(String raw) {
  final word = raw.toLowerCase();
  if (word.startsWith('#')) return _hex(word.substring(1));
  if (word == 'transparent') return const CssColor(CssSpace.srgb, 0, 0, 0, 0);
  final named = cssNamedColors[word];
  if (named == null) return null;
  return CssColor(CssSpace.srgb, ((named >> 16) & 0xff) / 255, ((named >> 8) & 0xff) / 255, (named & 0xff) / 255);
}

CssColor? _hex(String hex) {
  if (!RegExp(r'^[0-9a-f]+$').hasMatch(hex)) return null;
  final full = switch (hex.length) {
    3 => '${hex[0]}${hex[0]}${hex[1]}${hex[1]}${hex[2]}${hex[2]}ff',
    4 => '${hex[0]}${hex[0]}${hex[1]}${hex[1]}${hex[2]}${hex[2]}${hex[3]}${hex[3]}',
    6 => '${hex}ff',
    8 => hex,
    _ => null,
  };
  if (full == null) return null;
  // 一段一段讀（網頁版的位移只有 32 位元）。
  double byte(int at) => int.parse(full.substring(at, at + 2), radix: 16) / 255;
  return CssColor(CssSpace.srgb, byte(0), byte(2), byte(4), byte(6));
}

/// 一個分量：數字、百分比（照 [percent] 換算成 1 是多少）、`none`（null）；角度另外讀。認不得的丟 _Invalid。
double? _number(CssNode node, {double percent = 1, bool allowNone = true}) {
  if (node is! CssWord) throw const _Invalid();
  final text = node.value.toLowerCase();
  if (text == 'none' && allowNone) return null;
  final match = RegExp(r'^([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)(%?)$').firstMatch(text);
  if (match == null) throw const _Invalid();
  final value = double.parse(match[1]!);
  return match[2]!.isEmpty ? value : value / 100 * percent;
}

/// hsl、hwb 的飽和度、亮度、白與黑：百分比（新寫法也收數字，照百分比的數），換成 0–1。
double? _percentish(CssNode node, {bool allowNone = true}) {
  final value = _number(node, percent: 100, allowNone: allowNone);
  return value == null ? null : value / 100;
}

/// 色相：數字照度數，帶 deg、rad、grad、turn 換成度。
double? _hue(CssNode node) {
  if (node is! CssWord) throw const _Invalid();
  final text = node.value.toLowerCase();
  if (text == 'none') return null;
  final match = RegExp(r'^([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)(deg|rad|grad|turn)?$').firstMatch(text);
  if (match == null) throw const _Invalid();
  final value = double.parse(match[1]!);
  return switch (match[2]) {
    'rad' => value * 180 / math.pi,
    'grad' => value * 0.9,
    'turn' => value * 360,
    _ => value,
  };
}

class _Invalid implements Exception {
  const _Invalid();
}

/// 函式裡的分量：新寫法用空白分開、`/` 後面是不透明度；舊寫法用逗號分開（第四個是不透明度）。
({List<CssNode> parts, CssNode? alpha, bool legacy})? _args(List<CssNode> args) {
  if (args.any((node) => node is CssDiv && node.value == ',')) {
    final parts = splitCss(args, ',');
    if (parts.any((part) => part.length != 1)) return null;
    final flat = [for (final part in parts) part.single];
    if (flat.length == 4) return (parts: flat.sublist(0, 3), alpha: flat[3], legacy: true);
    return (parts: flat, alpha: null, legacy: true);
  }
  final slash = args.indexWhere((node) => node is CssDiv && node.value == '/');
  if (slash < 0) return (parts: args, alpha: null, legacy: false);
  if (slash != args.length - 2) return null;
  return (parts: args.sublist(0, slash), alpha: args.last, legacy: false);
}

double? _alphaOf(CssNode? node) {
  if (node == null) return 1;
  final value = _number(node);
  return value?.clamp(0.0, 1.0);
}

CssColor? _rgb(List<CssNode> args) {
  final parsed = _args(args);
  if (parsed == null || parsed.parts.length != 3) return null;
  try {
    final channels = [
      for (final part in parsed.parts)
        // 數字是 0–255、百分比是 0–100%。
        switch (_number(part, percent: 255, allowNone: !parsed.legacy)) {
          final double value => value / 255,
          null => null,
        },
    ];
    return CssColor(
      CssSpace.srgb,
      channels[0]?.clamp(0.0, 1.0),
      channels[1]?.clamp(0.0, 1.0),
      channels[2]?.clamp(0.0, 1.0),
      _alphaOf(parsed.alpha),
    );
  } on _Invalid {
    return null;
  }
}

CssColor? _hsl(List<CssNode> args) {
  final parsed = _args(args);
  if (parsed == null || parsed.parts.length != 3) return null;
  try {
    final hue = _hue(parsed.parts[0]);
    final saturation = _percentish(parsed.parts[1], allowNone: !parsed.legacy);
    final lightness = _percentish(parsed.parts[2], allowNone: !parsed.legacy);
    return CssColor(CssSpace.hsl, hue, saturation?.clamp(0.0, 1.0), lightness?.clamp(0.0, 1.0), _alphaOf(parsed.alpha));
  } on _Invalid {
    return null;
  }
}

CssColor? _hwb(List<CssNode> args) {
  final parsed = _args(args);
  if (parsed == null || parsed.legacy || parsed.parts.length != 3) return null;
  try {
    return CssColor(
      CssSpace.hwb,
      _hue(parsed.parts[0]),
      _percentish(parsed.parts[1])?.clamp(0.0, 1.0),
      _percentish(parsed.parts[2])?.clamp(0.0, 1.0),
      _alphaOf(parsed.alpha),
    );
  } on _Invalid {
    return null;
  }
}

CssColor? _lab(List<CssNode> args, {required bool oklab}) {
  final parsed = _args(args);
  if (parsed == null || parsed.legacy || parsed.parts.length != 3) return null;
  try {
    // lab：L 0–100（100% = 100），a、b 的 100% = 125；oklab：L 0–1（100% = 1），a、b 的 100% = 0.4。
    final lightness = _number(parsed.parts[0], percent: oklab ? 1 : 100);
    final a = _number(parsed.parts[1], percent: oklab ? 0.4 : 125);
    final b = _number(parsed.parts[2], percent: oklab ? 0.4 : 125);
    final upper = oklab ? 1.0 : 100.0;
    return CssColor(oklab ? CssSpace.oklab : CssSpace.lab, lightness?.clamp(0.0, upper), a, b, _alphaOf(parsed.alpha));
  } on _Invalid {
    return null;
  }
}

CssColor? _lch(List<CssNode> args, {required bool oklch}) {
  final parsed = _args(args);
  if (parsed == null || parsed.legacy || parsed.parts.length != 3) return null;
  try {
    // lch：L 0–100，C 的 100% = 150；oklch：L 0–1，C 的 100% = 0.4。彩度不會是負的。
    final lightness = _number(parsed.parts[0], percent: oklch ? 1 : 100);
    final chroma = _number(parsed.parts[1], percent: oklch ? 0.4 : 150);
    final upper = oklch ? 1.0 : 100.0;
    return CssColor(
      oklch ? CssSpace.oklch : CssSpace.lch,
      lightness?.clamp(0.0, upper),
      chroma == null ? null : math.max(0, chroma),
      _hue(parsed.parts[2]),
      _alphaOf(parsed.alpha),
    );
  } on _Invalid {
    return null;
  }
}

const _predefined = {
  'srgb': CssSpace.srgb,
  'srgb-linear': CssSpace.srgbLinear,
  'display-p3': CssSpace.displayP3,
  'a98-rgb': CssSpace.a98Rgb,
  'prophoto-rgb': CssSpace.prophotoRgb,
  'rec2020': CssSpace.rec2020,
  'xyz': CssSpace.xyzD65,
  'xyz-d65': CssSpace.xyzD65,
  'xyz-d50': CssSpace.xyzD50,
};

CssColor? _colorFunction(List<CssNode> args) {
  if (args.isEmpty || args.first is! CssWord) return null;
  final space = _predefined[(args.first as CssWord).value.toLowerCase()];
  if (space == null) return null;
  final parsed = _args(args.sublist(1));
  if (parsed == null || parsed.legacy || parsed.parts.length != 3) return null;
  try {
    final values = [for (final part in parsed.parts) _number(part)];
    return CssColor(space, values[0], values[1], values[2], _alphaOf(parsed.alpha));
  } on _Invalid {
    return null;
  }
}

CssColor? _lightDark(List<CssNode> nodes, {required bool dark}) {
  final parts = splitCss(nodes, ',').map(meaningful).toList();
  if (parts.length != 2 || parts.any((part) => part.length != 1)) return null;
  final light = colorNode(parts[0].single, dark: dark);
  final other = colorNode(parts[1].single, dark: dark);
  if (light == null || other == null) return null;
  return dark ? other : light;
}

/// 色相怎麼走（`shorter hue` 是預設）。
enum CssHueWay { shorter, longer, increasing, decreasing }

const _mixSpaces = {
  'srgb': CssSpace.srgb,
  'srgb-linear': CssSpace.srgbLinear,
  'display-p3': CssSpace.displayP3,
  'a98-rgb': CssSpace.a98Rgb,
  'prophoto-rgb': CssSpace.prophotoRgb,
  'rec2020': CssSpace.rec2020,
  'lab': CssSpace.lab,
  'oklab': CssSpace.oklab,
  'xyz': CssSpace.xyzD65,
  'xyz-d65': CssSpace.xyzD65,
  'xyz-d50': CssSpace.xyzD50,
  'hsl': CssSpace.hsl,
  'hwb': CssSpace.hwb,
  'lch': CssSpace.lch,
  'oklch': CssSpace.oklch,
};

/// `color-mix(in <空間> [<走法> hue], <顏色> [<百分比>], <顏色> [<百分比>])`（CSS Color 5）。
CssColor? _colorMix(List<CssNode> nodes, {required bool dark}) {
  final parts = splitCss(nodes, ',').map(meaningful).toList();
  if (parts.length != 3) return null;
  final head = parts[0];
  if (head.length < 2 || head[0] is! CssWord || (head[0] as CssWord).value.toLowerCase() != 'in') return null;
  final space = head[1] is CssWord ? _mixSpaces[(head[1] as CssWord).value.toLowerCase()] : null;
  if (space == null) return null;
  var way = CssHueWay.shorter;
  if (head.length == 4) {
    if (space.hueAt < 0 || head[3] is! CssWord || (head[3] as CssWord).value.toLowerCase() != 'hue') return null;
    final given = head[2] is CssWord ? (head[2] as CssWord).value.toLowerCase() : '';
    final found = CssHueWay.values.where((item) => item.name == given).firstOrNull;
    if (found == null) return null;
    way = found;
  } else if (head.length != 2) {
    return null;
  }
  ({CssColor color, double? share})? item(List<CssNode> part) {
    if (part.isEmpty || part.length > 2) return null;
    CssColor? color;
    double? share;
    for (final node in part) {
      final percent = node is CssWord ? RegExp(r'^([+-]?(?:\d+\.?\d*|\.\d+))%$').firstMatch(node.value) : null;
      if (percent != null && share == null) {
        share = double.parse(percent[1]!) / 100;
      } else if (color == null) {
        color = colorNode(node, dark: dark);
        if (color == null) return null;
      } else {
        return null;
      }
    }
    if (color == null) return null;
    if (share != null && (share < 0 || share > 1)) return null;
    return (color: color, share: share);
  }

  final first = item(parts[1]);
  final second = item(parts[2]);
  if (first == null || second == null) return null;
  // 沒寫的補成 100% 減另一個；都沒寫各一半。
  final given1 = first.share;
  final given2 = second.share;
  final p1 = given1 ?? (given2 == null ? 0.5 : 1 - given2);
  final p2 = given2 ?? 1 - p1;
  final sum = p1 + p2;
  if (sum <= 0) return null;
  // 兩個加起來不到 100% 時，混出來的不透明度照比例變淡。
  final multiplier = sum < 1 ? sum : 1.0;
  return mixCss(first.color, p1 / sum, second.color, space: space, way: way, alphaScale: multiplier);
}

/// 在 [space] 裡混兩個顏色：a 佔 [share]（0–1），b 佔其餘（CSS Color 5 的 color-mix：不透明度先乘進各分量、色相不乘；
/// 一邊是 `none` 的分量照另一邊；彩度是 0 的色相不算數）。
CssColor mixCss(
  CssColor a,
  double share,
  CssColor b, {
  CssSpace space = CssSpace.oklch,
  CssHueWay way = CssHueWay.shorter,
  double alphaScale = 1,
}) {
  final hueAt = space.hueAt;
  List<double?> inSpace(CssColor color) {
    // 本來就寫在這個空間的照原樣（只有 none 是 none，彩度是 0 也照寫的色相：Chromium 這樣做）；換了空間的，色相變得不算數時
    // 當成 none（彩度太低，見 [_powerlessHue]）。
    if (color.space == space) return [...color.components];
    final values = [...color.to(space).components];
    if (hueAt >= 0 && _powerlessHue(space, values)) values[hueAt] = null;
    return values;
  }

  final ca = inSpace(a);
  final cb = inSpace(b);
  for (var index = 0; index < 3; index++) {
    ca[index] ??= cb[index];
    cb[index] ??= ca[index];
  }
  final aa = a.alpha ?? b.alpha ?? 1;
  final ab = b.alpha ?? a.alpha ?? 1;
  final wa = share.clamp(0.0, 1.0);
  final wb = 1 - wa;
  final alpha = aa * wa + ab * wb;
  if (hueAt >= 0 && ca[hueAt] != null && cb[hueAt] != null) {
    var ha = ca[hueAt]! % 360;
    var hb = cb[hueAt]! % 360;
    if (ha < 0) ha += 360;
    if (hb < 0) hb += 360;
    final delta = hb - ha;
    switch (way) {
      case CssHueWay.shorter:
        if (delta > 180) {
          ha += 360;
        } else if (delta < -180) {
          hb += 360;
        }
      case CssHueWay.longer:
        if (delta > 0 && delta < 180) {
          ha += 360;
        } else if (delta > -180 && delta <= 0) {
          hb += 360;
        }
      case CssHueWay.increasing:
        if (delta < 0) hb += 360;
      case CssHueWay.decreasing:
        if (delta > 0) ha += 360;
    }
    ca[hueAt] = ha;
    cb[hueAt] = hb;
  }
  final out = <double?>[];
  for (var index = 0; index < 3; index++) {
    final x = ca[index];
    final y = cb[index];
    if (x == null || y == null) {
      out.add(null);
    } else if (index == hueAt) {
      out.add(x * wa + y * wb);
    } else if (alpha <= 0) {
      out.add(x * wa + y * wb);
    } else {
      out.add((x * aa * wa + y * ab * wb) / alpha);
    }
  }
  return CssColor(space, out[0], out[1], out[2], (alpha * alphaScale).clamp(0.0, 1.0));
}

/// 換到 oklch 時彩度不到這個值的，色相不算數（照 Chromium 實測閾值：彩度 0.0199 的色相不算、0.0201
/// 的算；CSS Color 4 附的程式是 0.000004）。主題包的 #rrggbb 這類低彩度的暖灰（#e8e6dc 是 0.0135）因此照另一個顏色的色相混。
const oklchAchromatic = 0.02;

/// lch 的門檻（CSS Color 4 的 Lab → LCH：0.0015；Chromium 在彩度 0.11 時照樣算色相）。
const _lchAchromatic = 0.0015;

/// hsl、hwb 的門檻（幾乎是 0：Chromium 在飽和度 1% 時照樣算色相）。
const _achromatic = 1e-6;

bool _powerlessHue(CssSpace space, List<double?> values) => switch (space) {
  CssSpace.oklch => (values[1] ?? 0).abs() < oklchAchromatic,
  CssSpace.lch => (values[1] ?? 0).abs() < _lchAchromatic,
  CssSpace.hsl => (values[1] ?? 0).abs() < _achromatic,
  CssSpace.hwb => (values[1] ?? 0) + (values[2] ?? 0) >= 1 - _achromatic,
  _ => false,
};

// ---------------------------------------------------------------------------------------------------------------
// 色彩空間的換算（CSS Color 4 附的換算程式，都經過 D65 的 XYZ）

typedef _Vec = List<double>;

_Vec _mul(List<_Vec> m, _Vec v) => [
  m[0][0] * v[0] + m[0][1] * v[1] + m[0][2] * v[2],
  m[1][0] * v[0] + m[1][1] * v[1] + m[1][2] * v[2],
  m[2][0] * v[0] + m[2][1] * v[1] + m[2][2] * v[2],
];

double _srgbToLinear(double c) {
  final sign = c < 0 ? -1.0 : 1.0;
  final abs = c.abs();
  return abs <= 0.04045 ? c / 12.92 : sign * math.pow((abs + 0.055) / 1.055, 2.4).toDouble();
}

double _linearToSrgb(double c) {
  final sign = c < 0 ? -1.0 : 1.0;
  final abs = c.abs();
  return abs > 0.0031308 ? sign * (1.055 * math.pow(abs, 1 / 2.4) - 0.055) : 12.92 * c;
}

const _srgbToXyz = [
  [506752 / 1228815, 87881 / 245763, 12673 / 70218],
  [87098 / 409605, 175762 / 245763, 12673 / 175545],
  [7918 / 409605, 87881 / 737289, 1001167 / 1053270],
];
const _xyzToSrgb = [
  [12831 / 3959, -329 / 214, -1974 / 3959],
  [-851781 / 878810, 1648619 / 878810, 36519 / 878810],
  [705 / 12673, -2585 / 12673, 705 / 667],
];
const _p3ToXyz = [
  [608311 / 1250200, 189793 / 714400, 198249 / 1000160],
  [35783 / 156275, 247089 / 357200, 198249 / 2500400],
  [0 / 1, 32229 / 714400, 5220557 / 5000800],
];
const _xyzToP3 = [
  [446124 / 178915, -333277 / 357830, -72051 / 178915],
  [-14852 / 17905, 63121 / 35810, 423 / 17905],
  [11844 / 330415, -50337 / 660830, 316169 / 330415],
];
const _a98ToXyz = [
  [573536 / 994567, 263643 / 1420810, 187206 / 994567],
  [591459 / 1989134, 6239551 / 9945670, 374412 / 4972835],
  [53769 / 1989134, 351524 / 4972835, 4929758 / 4972835],
];
const _xyzToA98 = [
  [1829569 / 896150, -506331 / 896150, -308931 / 896150],
  [-851781 / 878810, 1648619 / 878810, 36519 / 878810],
  [16779 / 1248040, -147721 / 1248040, 1266979 / 1248040],
];
const _rec2020ToXyz = [
  [63426534 / 99577255, 20160776 / 139408157, 47086771 / 278816314],
  [26158966 / 99577255, 472592308 / 697040785, 8267143 / 139408157],
  [0 / 1, 19567812 / 697040785, 295819943 / 278816314],
];
const _xyzToRec2020 = [
  [30757411 / 17917100, -6372589 / 17917100, -4539589 / 17917100],
  [-19765991 / 29648200, 47925759 / 29648200, 467509 / 29648200],
  [792561 / 44930125, -1921689 / 44930125, 42328811 / 44930125],
];
// ProPhoto 是 D50 的。
const _prophotoToXyz50 = [
  [0.7977666449006423, 0.13518129740053308, 0.0313477341283922],
  [0.2880748288194013, 0.711835234241873, 0.00008993693872564],
  [0.0, 0.0, 0.8251046025104602],
];
const _xyz50ToProphoto = [
  [1.3457868816471583, -0.25557208737979464, -0.05110186497554526],
  [-0.5446307051249019, 1.5082477428451468, 0.02052744743642139],
  [0.0, 0.0, 1.2119675456389452],
];
// D50 與 D65 互換（Bradford）。
const _d65ToD50 = [
  [1.0479297925449969, 0.022946870601609652, -0.05019226628920524],
  [0.02962780877005599, 0.9904344267538799, -0.017073799063418826],
  [-0.009243040646204504, 0.015055191490298152, 0.7518742814281371],
];
const _d50ToD65 = [
  [0.955473421488075, -0.02309845494876471, 0.06325924320057072],
  [-0.0283697093338637, 1.0099953980813041, 0.021041441191917323],
  [0.012314014864481998, -0.020507649298898964, 1.330365926242124],
];
// OKLab（XYZ D65 ↔ LMS ↔ OKLab）。
const _xyzToLms = [
  [0.8190224379967030, 0.3619062600528904, -0.1288737815209879],
  [0.0329836539323885, 0.9292868615863434, 0.0361446663506424],
  [0.0481771893596242, 0.2642395317527308, 0.6335478284694309],
];
const _lmsToOklab = [
  [0.2104542683093140, 0.7936177747023054, -0.0040720430116193],
  [1.9779985324311684, -2.4285922420485799, 0.4505937096174110],
  [0.0259040424655478, 0.7827717124575296, -0.8086757549230774],
];
const _oklabToLms = [
  [1.0, 0.3963377773761749, 0.2158037573099136],
  [1.0, -0.1055613458156586, -0.0638541728258133],
  [1.0, -0.0894841775298119, -1.2914855480194092],
];
const _lmsToXyz = [
  [1.2268798758459243, -0.5578149944602171, 0.2813910456659647],
  [-0.0405757452148008, 1.1122868032803170, -0.0717110580655164],
  [-0.0763729366746601, -0.4214933324022432, 1.5869240198367816],
];
// D50 的白點（Lab 用）。
const _d50White = [0.3457 / 0.3585, 1.0, (1.0 - 0.3457 - 0.3585) / 0.3585];

double _cbrt(double x) => x < 0 ? -math.pow(-x, 1 / 3).toDouble() : math.pow(x, 1 / 3).toDouble();

_Vec _hslToSrgb(_Vec hsl) {
  final h = ((hsl[0] % 360) + 360) % 360;
  final s = hsl[1];
  final l = hsl[2];
  double f(int n) {
    final k = (n + h / 30) % 12;
    final a = s * math.min(l, 1 - l);
    return l - a * math.max(-1, math.min(math.min(k - 3, 9 - k), 1));
  }

  return [f(0), f(8), f(4)];
}

_Vec _srgbToHsl(_Vec rgb) {
  final r = rgb[0], g = rgb[1], b = rgb[2];
  final max = math.max(r, math.max(g, b));
  final min = math.min(r, math.min(g, b));
  var hue = double.nan;
  var saturation = 0.0;
  final lightness = (min + max) / 2;
  final delta = max - min;
  if (delta != 0) {
    saturation = (lightness == 0 || lightness == 1) ? 0 : (max - lightness) / math.min(lightness, 1 - lightness);
    if (max == r) {
      hue = (g - b) / delta + (g < b ? 6 : 0);
    } else if (max == g) {
      hue = (b - r) / delta + 2;
    } else {
      hue = (r - g) / delta + 4;
    }
    hue *= 60;
  }
  // 飽和度是負的（超出 sRGB）：色相轉半圈、飽和度取正。
  if (saturation < 0) {
    hue += 180;
    saturation = saturation.abs();
  }
  if (hue >= 360) hue -= 360;
  return [hue.isNaN ? 0 : hue, saturation, lightness];
}

_Vec _hwbToSrgb(_Vec hwb) {
  var white = hwb[1];
  var black = hwb[2];
  if (white + black >= 1) {
    final gray = white / (white + black);
    return [gray, gray, gray];
  }
  final rgb = _hslToSrgb([hwb[0], 1, 0.5]);
  return [for (final c in rgb) c * (1 - white - black) + white];
}

_Vec _srgbToHwb(_Vec rgb) {
  final hsl = _srgbToHsl(rgb);
  final white = math.min(rgb[0], math.min(rgb[1], rgb[2]));
  final black = 1.0 - math.max(rgb[0], math.max(rgb[1], rgb[2]));
  return [hsl[0], white, black];
}

double _prophotoLinear(double c) {
  final abs = c.abs();
  return abs <= 16 / 512 ? c / 16 : (c < 0 ? -1 : 1) * math.pow(abs, 1.8).toDouble();
}

double _prophotoGamma(double c) {
  final abs = c.abs();
  return abs >= 1 / 512 ? (c < 0 ? -1 : 1) * math.pow(abs, 1 / 1.8).toDouble() : 16 * c;
}

double _a98Linear(double c) => (c < 0 ? -1 : 1) * math.pow(c.abs(), 563 / 256).toDouble();
double _a98Gamma(double c) => (c < 0 ? -1 : 1) * math.pow(c.abs(), 256 / 563).toDouble();

const _rec2020Alpha = 1.09929682680944;
const _rec2020Beta = 0.018053968510807;

double _rec2020Linear(double c) {
  final abs = c.abs();
  return abs < _rec2020Beta * 4.5
      ? c / 4.5
      : (c < 0 ? -1 : 1) * math.pow((abs + _rec2020Alpha - 1) / _rec2020Alpha, 1 / 0.45).toDouble();
}

double _rec2020Gamma(double c) {
  final abs = c.abs();
  return abs > _rec2020Beta ? (c < 0 ? -1 : 1) * (_rec2020Alpha * math.pow(abs, 0.45) - (_rec2020Alpha - 1)) : 4.5 * c;
}

_Vec _toXyz65(CssSpace space, _Vec v) {
  switch (space) {
    case CssSpace.srgb:
      return _mul(_srgbToXyz, v.map(_srgbToLinear).toList());
    case CssSpace.srgbLinear:
      return _mul(_srgbToXyz, v);
    case CssSpace.displayP3:
      return _mul(_p3ToXyz, v.map(_srgbToLinear).toList());
    case CssSpace.a98Rgb:
      return _mul(_a98ToXyz, v.map(_a98Linear).toList());
    case CssSpace.prophotoRgb:
      return _mul(_d50ToD65, _mul(_prophotoToXyz50, v.map(_prophotoLinear).toList()));
    case CssSpace.rec2020:
      return _mul(_rec2020ToXyz, v.map(_rec2020Linear).toList());
    case CssSpace.xyzD65:
      return v;
    case CssSpace.xyzD50:
      return _mul(_d50ToD65, v);
    case CssSpace.lab:
      return _mul(_d50ToD65, _labToXyz50(v));
    case CssSpace.lch:
      return _mul(_d50ToD65, _labToXyz50(_lchToLab(v)));
    case CssSpace.oklab:
      return _oklabToXyz(v);
    case CssSpace.oklch:
      return _oklabToXyz(_lchToLab(v));
    case CssSpace.hsl:
      return _toXyz65(CssSpace.srgb, _hslToSrgb(v));
    case CssSpace.hwb:
      return _toXyz65(CssSpace.srgb, _hwbToSrgb(v));
  }
}

_Vec _fromXyz65(CssSpace space, _Vec xyz) {
  switch (space) {
    case CssSpace.srgb:
      return _mul(_xyzToSrgb, xyz).map(_linearToSrgb).toList();
    case CssSpace.srgbLinear:
      return _mul(_xyzToSrgb, xyz);
    case CssSpace.displayP3:
      return _mul(_xyzToP3, xyz).map(_linearToSrgb).toList();
    case CssSpace.a98Rgb:
      return _mul(_xyzToA98, xyz).map(_a98Gamma).toList();
    case CssSpace.prophotoRgb:
      return _mul(_xyz50ToProphoto, _mul(_d65ToD50, xyz)).map(_prophotoGamma).toList();
    case CssSpace.rec2020:
      return _mul(_xyzToRec2020, xyz).map(_rec2020Gamma).toList();
    case CssSpace.xyzD65:
      return xyz;
    case CssSpace.xyzD50:
      return _mul(_d65ToD50, xyz);
    case CssSpace.lab:
      return _xyz50ToLab(_mul(_d65ToD50, xyz));
    case CssSpace.lch:
      return _labToLch(_xyz50ToLab(_mul(_d65ToD50, xyz)));
    case CssSpace.oklab:
      return _xyzToOklab(xyz);
    case CssSpace.oklch:
      return _labToLch(_xyzToOklab(xyz));
    case CssSpace.hsl:
      return _srgbToHsl(_fromXyz65(CssSpace.srgb, xyz));
    case CssSpace.hwb:
      return _srgbToHwb(_fromXyz65(CssSpace.srgb, xyz));
  }
}

const _labE = 216 / 24389;
const _labK = 24389 / 27;

_Vec _labToXyz50(_Vec lab) {
  final f1 = (lab[0] + 16) / 116;
  final f0 = lab[1] / 500 + f1;
  final f2 = f1 - lab[2] / 200;
  final x = math.pow(f0, 3) > _labE ? math.pow(f0, 3).toDouble() : (116 * f0 - 16) / _labK;
  final y = lab[0] > _labK * _labE ? math.pow((lab[0] + 16) / 116, 3).toDouble() : lab[0] / _labK;
  final z = math.pow(f2, 3) > _labE ? math.pow(f2, 3).toDouble() : (116 * f2 - 16) / _labK;
  return [x * _d50White[0], y * _d50White[1], z * _d50White[2]];
}

_Vec _xyz50ToLab(_Vec xyz) {
  final scaled = [for (var index = 0; index < 3; index++) xyz[index] / _d50White[index]];
  final f = [for (final value in scaled) value > _labE ? _cbrt(value) : (_labK * value + 16) / 116];
  return [116 * f[1] - 16, 500 * (f[0] - f[1]), 200 * (f[1] - f[2])];
}

_Vec _lchToLab(_Vec lch) {
  final hue = lch[2] * math.pi / 180;
  return [lch[0], lch[1] * math.cos(hue), lch[1] * math.sin(hue)];
}

_Vec _labToLch(_Vec lab) {
  final chroma = math.sqrt(lab[1] * lab[1] + lab[2] * lab[2]);
  var hue = math.atan2(lab[2], lab[1]) * 180 / math.pi;
  if (hue < 0) hue += 360;
  return [lab[0], chroma, hue];
}

_Vec _oklabToXyz(_Vec lab) {
  final lms = _mul(_oklabToLms, lab).map((value) => value * value * value).toList();
  return _mul(_lmsToXyz, lms);
}

_Vec _xyzToOklab(_Vec xyz) => _mul(_lmsToOklab, _mul(_xyzToLms, xyz).map(_cbrt).toList());

// ---------------------------------------------------------------------------------------------------------------
// 長度與陰影

/// px 的長度：`0` 或帶 px 的數字；em、rem、calc() 這類傳回 null。
double? cssPxOf(CssNode node) {
  if (node is! CssWord) return null;
  final text = node.value.toLowerCase();
  if (text == '0') return 0;
  final match = RegExp(r'^([+-]?(?:\d+\.?\d*|\.\d+))px$').firstMatch(text);
  return match == null ? null : double.parse(match[1]!);
}

/// box-shadow 的一層。
class CssShadow {
  const CssShadow({
    required this.x,
    required this.y,
    this.blur = 0,
    this.spread = 0,
    required this.color,
    this.inset = false,
  });

  final double x;
  final double y;

  /// CSS 的模糊半徑（高斯分佈 σ 的兩倍）。
  final double blur;
  final double spread;
  final Color color;
  final bool inset;

  /// 換成 Flutter 的陰影：CSS 的模糊 B 是 σ 的兩倍，Flutter 的 blurRadius r 換成 σ = 0.57735·r + 0.5（convertRadiusToSigma），
  /// 照同一個 σ 換算（跟 tool/spec/tokens.mjs 產生 tokens.dart 的換法一樣）。
  BoxShadow toBoxShadow() => BoxShadow(
    color: color,
    offset: Offset(x, y),
    blurRadius: math.max(0, ((blur / 2 - 0.5) / 0.57735 * 100).roundToDouble() / 100),
    spreadRadius: spread,
  );

  @override
  bool operator ==(Object other) =>
      other is CssShadow &&
      other.x == x &&
      other.y == y &&
      other.blur == blur &&
      other.spread == spread &&
      other.color == color &&
      other.inset == inset;

  @override
  int get hashCode => Object.hash(x, y, blur, spread, color, inset);
}

/// 解析 box-shadow（var() 要先換掉）；`none` 是空的清單，認不得是 null。沒寫顏色的一層照 CSS 是字色（currentcolor），
/// App 不知道那裡的字色，整個值當成認不得。
List<CssShadow>? parseCssShadow(String text, {bool dark = false}) {
  final nodes = meaningful(parseCss(text.trim()));
  if (nodes.length == 1 && nodes.single is CssWord && (nodes.single as CssWord).value.toLowerCase() == 'none') {
    return const [];
  }
  final layers = <CssShadow>[];
  for (final layer in splitCss(nodes, ',')) {
    if (layer.isEmpty) return null;
    final lengths = <double>[];
    Color? color;
    var inset = false;
    for (final node in layer) {
      if (node is CssWord && node.value.toLowerCase() == 'inset') {
        if (inset) return null;
        inset = true;
        continue;
      }
      final px = cssPxOf(node);
      if (px != null) {
        lengths.add(px);
        continue;
      }
      final found = colorNode(node, dark: dark);
      if (found == null || color != null) return null;
      color = found.toColor();
    }
    if (lengths.length < 2 || lengths.length > 4 || color == null) return null;
    // 模糊不能是負的（CSS 照無效處理）。
    if (lengths.length > 2 && lengths[2] < 0) return null;
    layers.add(
      CssShadow(
        x: lengths[0],
        y: lengths[1],
        blur: lengths.length > 2 ? lengths[2] : 0,
        spread: lengths.length > 3 ? lengths[3] : 0,
        color: color,
        inset: inset,
      ),
    );
  }
  return layers;
}

// ---------------------------------------------------------------------------------------------------------------
// 顏色名稱（CSS Color 4 的 148 個，transparent 另外處理）

const cssNamedColors = <String, int>{
  'aliceblue': 0xf0f8ff,
  'antiquewhite': 0xfaebd7,
  'aqua': 0x00ffff,
  'aquamarine': 0x7fffd4,
  'azure': 0xf0ffff,
  'beige': 0xf5f5dc,
  'bisque': 0xffe4c4,
  'black': 0x000000,
  'blanchedalmond': 0xffebcd,
  'blue': 0x0000ff,
  'blueviolet': 0x8a2be2,
  'brown': 0xa52a2a,
  'burlywood': 0xdeb887,
  'cadetblue': 0x5f9ea0,
  'chartreuse': 0x7fff00,
  'chocolate': 0xd2691e,
  'coral': 0xff7f50,
  'cornflowerblue': 0x6495ed,
  'cornsilk': 0xfff8dc,
  'crimson': 0xdc143c,
  'cyan': 0x00ffff,
  'darkblue': 0x00008b,
  'darkcyan': 0x008b8b,
  'darkgoldenrod': 0xb8860b,
  'darkgray': 0xa9a9a9,
  'darkgreen': 0x006400,
  'darkgrey': 0xa9a9a9,
  'darkkhaki': 0xbdb76b,
  'darkmagenta': 0x8b008b,
  'darkolivegreen': 0x556b2f,
  'darkorange': 0xff8c00,
  'darkorchid': 0x9932cc,
  'darkred': 0x8b0000,
  'darksalmon': 0xe9967a,
  'darkseagreen': 0x8fbc8f,
  'darkslateblue': 0x483d8b,
  'darkslategray': 0x2f4f4f,
  'darkslategrey': 0x2f4f4f,
  'darkturquoise': 0x00ced1,
  'darkviolet': 0x9400d3,
  'deeppink': 0xff1493,
  'deepskyblue': 0x00bfff,
  'dimgray': 0x696969,
  'dimgrey': 0x696969,
  'dodgerblue': 0x1e90ff,
  'firebrick': 0xb22222,
  'floralwhite': 0xfffaf0,
  'forestgreen': 0x228b22,
  'fuchsia': 0xff00ff,
  'gainsboro': 0xdcdcdc,
  'ghostwhite': 0xf8f8ff,
  'gold': 0xffd700,
  'goldenrod': 0xdaa520,
  'gray': 0x808080,
  'green': 0x008000,
  'greenyellow': 0xadff2f,
  'grey': 0x808080,
  'honeydew': 0xf0fff0,
  'hotpink': 0xff69b4,
  'indianred': 0xcd5c5c,
  'indigo': 0x4b0082,
  'ivory': 0xfffff0,
  'khaki': 0xf0e68c,
  'lavender': 0xe6e6fa,
  'lavenderblush': 0xfff0f5,
  'lawngreen': 0x7cfc00,
  'lemonchiffon': 0xfffacd,
  'lightblue': 0xadd8e6,
  'lightcoral': 0xf08080,
  'lightcyan': 0xe0ffff,
  'lightgoldenrodyellow': 0xfafad2,
  'lightgray': 0xd3d3d3,
  'lightgreen': 0x90ee90,
  'lightgrey': 0xd3d3d3,
  'lightpink': 0xffb6c1,
  'lightsalmon': 0xffa07a,
  'lightseagreen': 0x20b2aa,
  'lightskyblue': 0x87cefa,
  'lightslategray': 0x778899,
  'lightslategrey': 0x778899,
  'lightsteelblue': 0xb0c4de,
  'lightyellow': 0xffffe0,
  'lime': 0x00ff00,
  'limegreen': 0x32cd32,
  'linen': 0xfaf0e6,
  'magenta': 0xff00ff,
  'maroon': 0x800000,
  'mediumaquamarine': 0x66cdaa,
  'mediumblue': 0x0000cd,
  'mediumorchid': 0xba55d3,
  'mediumpurple': 0x9370db,
  'mediumseagreen': 0x3cb371,
  'mediumslateblue': 0x7b68ee,
  'mediumspringgreen': 0x00fa9a,
  'mediumturquoise': 0x48d1cc,
  'mediumvioletred': 0xc71585,
  'midnightblue': 0x191970,
  'mintcream': 0xf5fffa,
  'mistyrose': 0xffe4e1,
  'moccasin': 0xffe4b5,
  'navajowhite': 0xffdead,
  'navy': 0x000080,
  'oldlace': 0xfdf5e6,
  'olive': 0x808000,
  'olivedrab': 0x6b8e23,
  'orange': 0xffa500,
  'orangered': 0xff4500,
  'orchid': 0xda70d6,
  'palegoldenrod': 0xeee8aa,
  'palegreen': 0x98fb98,
  'paleturquoise': 0xafeeee,
  'palevioletred': 0xdb7093,
  'papayawhip': 0xffefd5,
  'peachpuff': 0xffdab9,
  'peru': 0xcd853f,
  'pink': 0xffc0cb,
  'plum': 0xdda0dd,
  'powderblue': 0xb0e0e6,
  'purple': 0x800080,
  'rebeccapurple': 0x663399,
  'red': 0xff0000,
  'rosybrown': 0xbc8f8f,
  'royalblue': 0x4169e1,
  'saddlebrown': 0x8b4513,
  'salmon': 0xfa8072,
  'sandybrown': 0xf4a460,
  'seagreen': 0x2e8b57,
  'seashell': 0xfff5ee,
  'sienna': 0xa0522d,
  'silver': 0xc0c0c0,
  'skyblue': 0x87ceeb,
  'slateblue': 0x6a5acd,
  'slategray': 0x708090,
  'slategrey': 0x708090,
  'snow': 0xfffafa,
  'springgreen': 0x00ff7f,
  'steelblue': 0x4682b4,
  'tan': 0xd2b48c,
  'teal': 0x008080,
  'thistle': 0xd8bfd8,
  'tomato': 0xff6347,
  'turquoise': 0x40e0d0,
  'violet': 0xee82ee,
  'wheat': 0xf5deb3,
  'white': 0xffffff,
  'whitesmoke': 0xf5f5f5,
  'yellow': 0xffff00,
  'yellowgreen': 0x9acd32,
};
