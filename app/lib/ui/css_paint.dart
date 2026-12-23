// 把 CSS 的底（background 的值）畫到 Canvas 上。兩種用法：
// 1. 主題商店的小預覽（[CssPaint.parse]：logic/themes.dart 的 paintOf 收的那幾種寫法；網頁端 ThemeStore.tsx 的 ThemePreview
//    直接把值交給瀏覽器的 background）。認得的：
//    - 顏色：#rgb、#rgba、#rrggbb、#rrggbbaa，rgb()／rgba()、hsl()／hsla()（逗號或空白分隔，`/ 透明度`），oklch()，transparent。
//    - 漸層：linear-gradient（角度或 `to` 方向）、radial-gradient（形狀、大小、`at` 位置）、conic-gradient（`from`、`at`）；
//      repeating- 的照重複畫。長度認得 px、%、vw、vh、vmin、vmax（照畫面大小算，跟瀏覽器照視窗算一樣）。
//    - 好幾層時前面的疊在上面；漸層裡的 transparent 照 CSS 的預乘混色（淡到透明時顏色不變灰）。
// 2. 主題包的表面（[CssPaint.background]：paint 型別的設計變數代換完的值，--app-bg、--session-bg、--panel-bg、--composer-ring、
//    --greeting-paint 這類，見 theme/theme_paint.dart）。照 CSS Images 4 與 CSS Color 4 畫：
//    - 顏色：theme/css_value.dart 認得的每一種（含 color-mix()、light-dark()、lab()、color()）。
//    - 漸層：上面三種與 repeating- 的（照第一個到最後一個色標那一段重複）；`in <色彩空間> [<走法> hue]` 指定混色的空間；色標
//      的位置認得 %、px、em／rem（照 16px）、vw、vh、vmin、vmax，conic 另認角度；兩個色標中間單獨的位置是轉折點；色標的位置
//      照 CSS 的規則補齊（沒寫的平均分、往回寫的拉到前一個）。
//    - 混色：都是舊式的 sRGB 顏色（#…、名稱、rgb()、hsl()、hwb()）時在 sRGB 裡混，有其他寫法時在 oklab 裡混，都先乘上不透明度。
//      Flutter 的漸層照 sRGB 直接混、不預乘：一樣的那幾段直接交給它，其他的切成小段照 CSS 算好每一點。
//    - 主題自己的圖檔 `url(./assets/…)`：沒寫大小時照原本的大小，SVG 沒寫寬高時照比例縮到放得進那一塊（background-size: auto
//      的規則）。圖檔由呼叫的一方讀好（[CssImage]），還沒讀到時 [ready] 是 false。
//    - 每一層後面可以接 background 簡寫的位置、大小與重複（`center top / 40px 40px`、`max(100%, 1100px) auto no-repeat`；主題
//      第五步的掛勾 draft 用到）：位置 1 到 4 個值（關鍵字、長度、百分比），大小 cover、contain 或兩個（auto、長度、百分比），
//      重複 repeat、no-repeat、repeat-x、repeat-y、round（space 照 repeat 畫）；scroll、local、fixed 與 border-box、padding-box、
//      content-box 都照 border box 畫（App 的元素沒有捲動的背景、主題寫的框很細）。沒寫的照預設：左上角、auto、兩個方向重複。
//    - 長度另認 calc()、min()、max()、clamp()（加減乘除，百分比照那個方向）。
//    - 好幾層時前面的疊在上面，顏色只能是最後一層（可以跟圖寫在同一層，畫在所有的圖底下）。
// 長度的 px 乘上 [CssPaint.paint] 的 px（電腦版整個畫面放大 14/13，主題寫的 40px 在這裡是 40 × 13/14 才跟網頁端一樣大）。
// 認不得的寫法傳回 null，畫的地方照官方的顏色。
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

import '../logic/themes.dart' show splitTop;
import '../theme/color_mix.dart' show oklchColor;
import '../theme/css_value.dart';

/// CSS 的一個顏色；認不得是 null。
Color? cssColor(String raw) {
  final text = raw.trim().toLowerCase();
  if (text == 'transparent') return const Color(0x00000000);
  if (text.startsWith('#')) return _hexColor(text.substring(1));
  final call = RegExp(r'^(rgba?|hsla?|oklch)\((.*)\)$').firstMatch(text);
  if (call == null) return null;
  var body = call[2]!.trim();
  String? alpha;
  final slash = body.indexOf('/');
  if (slash >= 0) {
    alpha = body.substring(slash + 1).trim();
    body = body.substring(0, slash).trim();
  }
  var parts = body.contains(',') ? body.split(',').map((part) => part.trim()).toList() : body.split(RegExp(r'\s+'));
  if (parts.length == 4 && alpha == null) {
    alpha = parts[3];
    parts = parts.sublist(0, 3);
  }
  if (parts.length != 3) return null;
  final a = alpha == null ? 1.0 : _fraction(alpha);
  if (a == null) return null;
  switch (call[1]) {
    case 'rgb' || 'rgba':
      final channels = [for (final part in parts) _channel(part)];
      if (channels.contains(null)) return null;
      return Color.from(
        alpha: a.clamp(0.0, 1.0),
        red: channels[0]!.clamp(0.0, 1.0),
        green: channels[1]!.clamp(0.0, 1.0),
        blue: channels[2]!.clamp(0.0, 1.0),
      );
    case 'hsl' || 'hsla':
      final hue = _angle(parts[0], unitless: true);
      final saturation = _percent(parts[1]);
      final lightness = _percent(parts[2]);
      if (hue == null || saturation == null || lightness == null) return null;
      return _hsl(hue * 180 / math.pi, saturation, lightness, a);
    case 'oklch':
      final lightness = parts[0].endsWith('%') ? _percent(parts[0]) : double.tryParse(parts[0]);
      final chroma = parts[1].endsWith('%') ? (_percent(parts[1]) ?? 0) * 0.4 : double.tryParse(parts[1]);
      final hue = _angle(parts[2], unitless: true);
      if (lightness == null || chroma == null || hue == null) return null;
      return oklchColor(lightness, chroma, hue * 180 / math.pi, a.clamp(0.0, 1.0));
  }
  return null;
}

Color? _hexColor(String hex) {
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
  int byte(int at) => int.parse(full.substring(at, at + 2), radix: 16);
  return Color.fromARGB(byte(6), byte(0), byte(2), byte(4));
}

/// rgb() 的一個分量（0–255 或百分比）換成 0–1。
double? _channel(String text) {
  if (text.endsWith('%')) return _percent(text);
  final value = double.tryParse(text);
  return value == null ? null : value / 255;
}

/// 百分比換成 0–1；沒有 % 的照數字（hsl 的新寫法也收）。
double? _percent(String text) {
  if (text.endsWith('%')) {
    final value = double.tryParse(text.substring(0, text.length - 1));
    return value == null ? null : value / 100;
  }
  final value = double.tryParse(text);
  return value == null ? null : value / 100;
}

/// 透明度：0–1 或百分比。
double? _fraction(String text) {
  if (text.endsWith('%')) {
    final value = double.tryParse(text.substring(0, text.length - 1));
    return value == null ? null : value / 100;
  }
  return double.tryParse(text);
}

/// 角度換成弧度：deg、turn、rad、grad；[unitless] 時沒有單位的照度數（hsl、oklch 的色相）。
double? _angle(String text, {bool unitless = false}) {
  final match = RegExp(r'^(-?\d*\.?\d+)(deg|turn|rad|grad)?$').firstMatch(text.trim());
  if (match == null) return null;
  final value = double.parse(match[1]!);
  return switch (match[2]) {
    'deg' => value * math.pi / 180,
    'turn' => value * 2 * math.pi,
    'rad' => value,
    'grad' => value * math.pi / 200,
    _ => unitless || value == 0 ? value * math.pi / 180 : null,
  };
}

Color _hsl(double hue, double saturation, double lightness, double alpha) {
  final h = (hue % 360 + 360) % 360;
  final s = saturation.clamp(0.0, 1.0);
  final l = lightness.clamp(0.0, 1.0);
  double f(int n) {
    final k = (n + h / 30) % 12;
    final a = s * math.min(l, 1 - l);
    return l - a * math.max(-1, math.min(math.min(k - 3, 9 - k), 1));
  }

  return Color.from(alpha: alpha.clamp(0.0, 1.0), red: f(0), green: f(8), blue: f(4));
}

/// 漸層的一個色標：顏色與位置（0–1 是比例，px 照長度換算；沒寫的是 null）。
class _Stop {
  _Stop(this.color, this.at, {this.px = false});

  final Color color;
  final double? at;
  final bool px;
}

sealed class _Layer {}

class _Solid extends _Layer {
  _Solid(this.color);
  final Color color;
}

class _Linear extends _Layer {
  _Linear({this.angle, this.sides = const [], required this.stops, required this.repeating});

  /// 弧度（0 是往上，順時針）；用 `to` 寫方向時是 null，照 [sides]。
  final double? angle;
  final List<String> sides;
  final List<_Stop> stops;
  final bool repeating;
}

class _Radial extends _Layer {
  _Radial({required this.circle, required this.size, required this.at, required this.stops, required this.repeating});

  final bool circle;

  /// 大小：關鍵字（farthest-corner…）或一兩個長度（寫法原樣）。
  final List<String> size;
  final List<String> at;
  final List<_Stop> stops;
  final bool repeating;
}

class _Conic extends _Layer {
  _Conic({required this.from, required this.at, required this.stops, required this.repeating});

  final double from;
  final List<String> at;
  final List<_Stop> stops;
  final bool repeating;
}

/// 主題的一個圖檔解碼好的樣子：[image] 是點陣圖，[size] 是它在 CSS 裡原本的大小（CSS 像素；SVG 沒寫寬高時是 null：只有
/// 比例，照 background-size: auto 的規則縮到放得進那一塊）。
class CssImage {
  const CssImage(this.image, this.size);

  final ui.Image image;
  final Size? size;
}

/// 照 `url()` 裡寫的路徑找讀好的圖檔；還沒讀到、讀不到是 null。
typedef CssImageLookup = CssImage? Function(String url);

/// 一個 CSS 的底（background 的值），可以有好幾層。
class CssPaint {
  CssPaint._(this._layers, [List<_Placement?>? placements])
    : _placements = placements ?? List<_Placement?>.filled(_layers.length, null);

  final List<_Layer> _layers;

  /// 每一層的位置、大小與重複（跟 [_layers] 一樣長；null 是預設）。
  final List<_Placement?> _placements;

  /// 主題商店的小預覽讀一個值；有認不得的寫法時是 null。
  static CssPaint? parse(String text) {
    final layers = splitTop(text.trim());
    if (layers == null || layers.isEmpty) return null;
    final parsed = <_Layer>[];
    for (final layer in layers) {
      final one = _layer(layer);
      if (one == null) return null;
      parsed.add(one);
    }
    return CssPaint._(parsed);
  }

  /// 讀過的值（同一個值每次建畫面都拿到同一個物件：InsetDecoration 照 identical 比，沒變時不重畫）。
  static final _parsed = <(String, bool), CssPaint?>{};

  /// 主題包的一個 paint 型別的值（var() 已經代換好，見 theme/theme_paint.dart），或掛勾樣式裡 background 簡寫的圖那一半
  /// （theme/theme_parts.dart 拆好的）；[dark] 是現在的深淺（light-dark() 照它挑）。照 CSS 的 background：最多不限層數（驗證時
  /// 已限 4 層），每一層可以接位置、大小與重複，顏色只能是最後一層；有認不得的寫法時是 null。
  static CssPaint? background(String text, {bool dark = false}) {
    final key = (text, dark);
    if (_parsed.containsKey(key)) return _parsed[key];
    if (_parsed.length >= 256) _parsed.clear();
    return _parsed[key] = _background(text, dark: dark);
  }

  static CssPaint? _background(String text, {required bool dark}) {
    final nodes = meaningful(parseCss(text.trim()));
    if (nodes.isEmpty) return null;
    final layers = splitCss(nodes, ',');
    final parsed = <_Layer>[];
    final placements = <_Placement?>[];
    Color? under;
    for (final (index, layer) in layers.indexed) {
      final last = index == layers.length - 1;
      final one = _backgroundLayer(layer, last: last, dark: dark);
      if (one == null) return null;
      // `none` 是這一層什麼都不畫（只有一層 none 時整個沒有底）。
      if (one.image != null) {
        parsed.add(one.image!);
        placements.add(one.placement);
      }
      under = one.color;
    }
    if (under != null) {
      parsed.add(_Solid(under));
      placements.add(null);
    }
    return CssPaint._(parsed, placements);
  }

  /// 底下再鋪一層顏色（background-color 畫在所有的圖底下）；透明的不加。同一個顏色拿到同一個物件。
  CssPaint over(Color color) {
    if (color.a == 0) return this;
    return _over[color] ??= CssPaint._([..._layers, _Solid(color)], [..._placements, null]);
  }

  final _over = <Color, CssPaint>{};

  /// 只有一個顏色（不是漸層）時是那個顏色。
  Color? get color => _layers.length == 1 && _layers.first is _Solid ? (_layers.first as _Solid).color : null;

  /// 什麼都不畫（`none`、或只有 `none` 的層）。
  bool get empty => _layers.isEmpty;

  /// 用到的圖檔（`url()` 裡寫的路徑，照順序、不重複）。
  List<String> get urls => {
    for (final layer in _layers)
      if (layer is _Image) layer.url,
  }.toList();

  /// 圖檔都讀到了（沒有圖檔時一定是 true）。
  bool ready(CssImageLookup? image) => _layers.every((layer) => layer is! _Image || image?.call(layer.url) != null);

  /// 畫滿的地方都不透明：最後一層是不透明的顏色，或某一層是鋪滿整塊、色標都不透明的漸層（圖檔不算：可能有透明的地方）。
  bool get opaque => _layers.indexed.any(
    (entry) => switch (entry.$2) {
      _Solid(:final color) => color.a >= 1,
      _Gradient(:final marks) =>
        (_placements[entry.$1]?.covers ?? true) &&
            marks.every((mark) => mark.color == null || (mark.color!.alpha ?? 1) >= 1),
      _ => false,
    },
  );

  /// 畫滿 [rect]（外面自己裁成圓角）。[viewport] 是畫面的大小（vw、vh、vmin、vmax 照它算）；[image] 找讀好的圖檔（還沒讀到的
  /// 那一層不畫）；[px] 是一個 CSS 像素在這裡的長度（電腦版 13/14，見檔頭）。
  void paint(Canvas canvas, Rect rect, Size viewport, {CssImageLookup? image, double px = 1}) {
    final units = _Units(viewport, px);
    // 前面的疊在上面：從最後一層畫起。
    for (var index = _layers.length - 1; index >= 0; index--) {
      final layer = _layers[index];
      final paint = Paint();
      switch (layer) {
        case _Solid(:final color):
          paint.color = color;
        case _Linear():
          paint.shader = _linear(layer, rect);
        case _Radial():
          paint.shader = _radial(layer, rect, viewport);
        case _Conic():
          paint.shader = _conic(layer, rect, viewport);
        case _Gradient() || _Image():
          _paintPlaced(canvas, rect, layer, _placements[index] ?? _Placement.initial, units, image);
          continue;
      }
      canvas.drawRect(rect, paint);
    }
  }
}

/// 長度的換算：[viewport] 是畫面的大小（vw、vh、vmin、vmax），[px] 是一個 CSS 像素在這裡的長度（em、rem 照 16 個 CSS 像素）。
class _Units {
  const _Units(this.viewport, [this.px = 1]);

  final Size viewport;
  final double px;
}

/// 一層的位置、大小與重複（background 簡寫裡跟在圖後面的；寫法原樣、小寫）。
class _Placement {
  const _Placement({this.position = const [], this.size = const [], this.repeatX = 'repeat', this.repeatY = 'repeat'});

  static const initial = _Placement();

  /// background-position 的 1 到 4 個值；沒寫是 `0% 0%`。
  final List<String> position;

  /// background-size：cover、contain，或一兩個（auto、長度、百分比）；沒寫是 auto。
  final List<String> size;

  /// 兩個方向的重複：repeat、no-repeat、round、space（照 repeat 畫）。
  final String repeatX;
  final String repeatY;

  /// 兩個方向都重複（鋪滿整塊）。
  bool get covers => repeatX != 'no-repeat' && repeatY != 'no-repeat';
}

const _repeatWords = {'repeat', 'no-repeat', 'repeat-x', 'repeat-y', 'space', 'round'};

/// 不影響這裡畫法的關鍵字：background-attachment 與 background-origin、background-clip（見檔頭）。
const _ignoredWords = {'scroll', 'fixed', 'local', 'border-box', 'padding-box', 'content-box'};

const _mathNames = {'calc', 'min', 'max', 'clamp'};

/// 一個節點當成一個字：識別字、數字（小寫），calc() 這類算式照原文（小寫）；其他是 null。
String? _token(CssNode node) => switch (node) {
  CssWord(:final value) => value.toLowerCase(),
  CssFunction() when _mathNames.contains(node.lower) => node.toString().toLowerCase(),
  _ => null,
};

/// 長度（含 calc() 這類算式），只看寫法對不對。
bool _isLength(String word) => _length(word, 1, const _Units(Size(1, 1))) != null;

/// background 簡寫的一層：圖（漸層、url()、或 none 時是 null）與位置、大小、重複，最後一層還可以有顏色。認不得的是 null。
({_Layer? image, _Placement? placement, Color? color})? _backgroundLayer(
  List<CssNode> nodes, {
  required bool last,
  required bool dark,
}) {
  _Layer? image;
  var none = false;
  Color? color;
  final position = <String>[];
  final size = <String>[];
  final repeat = <String>[];
  var slash = false;
  var sizing = false;
  for (final node in nodes) {
    if (node is CssFunction && node.lower == 'url') {
      if (image != null || none) return null;
      final url = stringifyCss(node.nodes).trim().replaceAll(RegExp(r'''^['"]|['"]$'''), '');
      if (url.isEmpty) return null;
      image = _Image(url);
      continue;
    }
    if (node is CssFunction && node.lower.endsWith('gradient')) {
      if (image != null || none) return null;
      image = _gradient(node, dark: dark);
      if (image == null) return null;
      continue;
    }
    if (node is CssDiv) {
      // 大小寫在位置後面的 `/` 之後。
      if (node.value != '/' || position.isEmpty || slash) return null;
      slash = sizing = true;
      continue;
    }
    final word = _token(node);
    if (sizing) {
      // `/` 後面：cover、contain，或一兩個 auto、長度。
      final keyword = word == 'cover' || word == 'contain';
      final length = word != null && (word == 'auto' || _isLength(word));
      if (size.isEmpty && (keyword || length)) {
        size.add(word!);
        sizing = !keyword;
        continue;
      }
      if (size.length == 1 && length) {
        size.add(word);
        sizing = false;
        continue;
      }
      if (size.isEmpty) return null;
      sizing = false;
    }
    if (word == 'none') {
      if (image != null || none) return null;
      none = true;
      continue;
    }
    if (word != null && _repeatWords.contains(word)) {
      repeat.add(word);
      continue;
    }
    if (word != null && _ignoredWords.contains(word)) continue;
    if (word != null && (_positionWords.contains(word) || _isLength(word))) {
      // 位置要連著寫，寫在大小前面。
      if (slash) return null;
      position.add(word);
      continue;
    }
    final found = last && color == null ? colorNode(node, dark: dark) : null;
    if (found == null) return null;
    color = found.toColor();
  }
  if (sizing && size.isEmpty) return null;
  if (position.length > 4) return null;
  // 重複：一個值（repeat-x、repeat-y 是兩個方向各一個的簡寫）或兩個值。
  String repeatX;
  String repeatY;
  switch (repeat) {
    case []:
      repeatX = repeatY = 'repeat';
    case ['repeat-x']:
      repeatX = 'repeat';
      repeatY = 'no-repeat';
    case ['repeat-y']:
      repeatX = 'no-repeat';
      repeatY = 'repeat';
    case [final one]:
      repeatX = repeatY = one;
    case [final x, final y] when x != 'repeat-x' && x != 'repeat-y' && y != 'repeat-x' && y != 'repeat-y':
      repeatX = x;
      repeatY = y;
    default:
      return null;
  }
  if (image == null && !none && color == null) return null;
  final placement = position.isEmpty && size.isEmpty && repeatX == 'repeat' && repeatY == 'repeat'
      ? null
      : _Placement(position: position, size: size, repeatX: repeatX, repeatY: repeatY);
  return (image: image, placement: placement, color: color);
}

_Layer? _layer(String text) {
  final call = RegExp(r'^(repeating-)?(linear|radial|conic)-gradient\((.*)\)$', caseSensitive: false).firstMatch(text);
  if (call == null) {
    final color = cssColor(text);
    return color == null ? null : _Solid(color);
  }
  final repeating = call[1] != null;
  final args = splitTop(call[3]!);
  if (args == null || args.isEmpty) return null;
  // 第一段不是色標時是方向、形狀或位置。
  final head = _stop(args.first) == null ? args.first.toLowerCase().split(RegExp(r'\s+')) : null;
  final stops = <_Stop>[];
  for (final arg in head == null ? args : args.skip(1)) {
    final parsed = _stop(arg);
    if (parsed == null) return null;
    stops.addAll(parsed);
  }
  if (stops.length < 2) {
    if (stops.length == 1) return _Solid(stops.first.color);
    return null;
  }
  switch (call[2]!.toLowerCase()) {
    case 'linear':
      if (head == null) return _Linear(angle: math.pi, stops: stops, repeating: repeating);
      if (head.first == 'to') return _Linear(sides: head.skip(1).toList(), stops: stops, repeating: repeating);
      final angle = _angle(head.join(''));
      return angle == null ? null : _Linear(angle: angle, stops: stops, repeating: repeating);
    case 'radial':
      final words = head ?? const <String>[];
      final at = words.indexOf('at');
      final shape = at < 0 ? words : words.sublist(0, at);
      final size = [
        for (final word in shape)
          if (word != 'circle' && word != 'ellipse') word,
      ];
      final circle =
          shape.contains('circle') || (!shape.contains('ellipse') && size.length == 1 && !_keyword(size.first));
      return _Radial(
        circle: circle,
        size: size,
        at: at < 0 ? const [] : words.sublist(at + 1),
        stops: stops,
        repeating: repeating,
      );
    default:
      final words = head ?? const <String>[];
      final from = words.indexOf('from');
      final at = words.indexOf('at');
      final angle = from < 0 ? 0.0 : _angle(words[from + 1]) ?? 0.0;
      return _Conic(from: angle, at: at < 0 ? const [] : words.sublist(at + 1), stops: stops, repeating: repeating);
  }
}

bool _keyword(String word) =>
    const ['closest-side', 'closest-corner', 'farthest-side', 'farthest-corner'].contains(word);

/// 一個色標：顏色接零到兩個位置（兩個位置是同一個顏色的兩個色標）。不是色標時是 null。
List<_Stop>? _stop(String text) {
  final trimmed = text.trim();
  String color;
  String rest;
  final call = RegExp(r'^[a-z]+\([^()]*\)', caseSensitive: false).firstMatch(trimmed);
  if (call != null) {
    color = call[0]!;
    rest = trimmed.substring(call.end);
  } else {
    final space = trimmed.indexOf(RegExp(r'\s'));
    color = space < 0 ? trimmed : trimmed.substring(0, space);
    rest = space < 0 ? '' : trimmed.substring(space);
  }
  final parsed = cssColor(color);
  if (parsed == null) return null;
  final positions = rest.trim().isEmpty ? const <String>[] : rest.trim().split(RegExp(r'\s+'));
  if (positions.isEmpty) return [_Stop(parsed, null)];
  final stops = <_Stop>[];
  for (final position in positions.take(2)) {
    if (position.endsWith('%')) {
      final value = double.tryParse(position.substring(0, position.length - 1));
      if (value == null) return null;
      stops.add(_Stop(parsed, value / 100));
    } else if (position.endsWith('px') || position == '0') {
      final value = double.tryParse(position.replaceAll('px', ''));
      if (value == null) return null;
      stops.add(_Stop(parsed, value, px: true));
    } else {
      return null;
    }
  }
  return stops;
}

/// 色標的位置換成 0–1（px 照漸層長度換算），沒寫的照前後平均分；照 CSS 往後只增不減。透明的色標換成前後顏色的全透明，
/// 跟瀏覽器的預乘混色一樣（不會淡成灰）。
({List<Color> colors, List<double> stops}) _resolve(List<_Stop> given, double length) {
  final at = [for (final stop in given) stop.at == null ? null : (stop.px ? stop.at! / math.max(length, 1) : stop.at!)];
  at[0] ??= 0;
  at[at.length - 1] ??= 1;
  var last = at[0]!;
  for (var index = 1; index < at.length; index++) {
    final value = at[index];
    if (value != null) {
      at[index] = math.max(value, last);
      last = at[index]!;
    }
  }
  var start = 0;
  for (var index = 1; index < at.length; index++) {
    if (at[index] == null) continue;
    final gap = index - start;
    for (var step = 1; step < gap; step++) {
      at[start + step] = at[start]! + (at[index]! - at[start]!) * step / gap;
    }
    start = index;
  }
  final colors = <Color>[];
  final stops = <double>[];
  for (final (index, stop) in given.indexed) {
    final color = stop.color;
    if (color.a == 0) {
      final before = index > 0 ? given[index - 1].color : null;
      final after = index < given.length - 1 ? given[index + 1].color : null;
      if (before != null && before.a > 0) {
        colors.add(before.withValues(alpha: 0));
        stops.add(at[index]!);
      }
      if (after != null && after.a > 0) {
        colors.add(after.withValues(alpha: 0));
        stops.add(at[index]!);
      }
      if ((before == null || before.a == 0) && (after == null || after.a == 0)) {
        colors.add(color);
        stops.add(at[index]!);
      }
    } else {
      colors.add(color);
      stops.add(at[index]!);
    }
  }
  return (colors: colors, stops: [for (final stop in stops) stop.clamp(0.0, 1.0)]);
}

ui.Shader _linear(_Linear layer, Rect rect) {
  final (from, to, length) = _line(layer.angle, layer.sides, rect);
  final resolved = _resolve(layer.stops, length);
  return ui.Gradient.linear(
    from,
    to,
    resolved.colors,
    resolved.stops,
    layer.repeating ? TileMode.repeated : TileMode.clamp,
  );
}

/// 線性漸層的漸層線：起點（0%）、終點（100%）與長度。[angle] 是弧度（0 是往上，順時針）；用 `to` 寫方向時是 null，照 [sides]。
(Offset, Offset, double) _line(double? angle, List<String> sides, Rect rect) {
  final w = rect.width;
  final h = rect.height;
  var turn = angle;
  if (turn == null) {
    final up = sides.contains('top');
    final down = sides.contains('bottom');
    final left = sides.contains('left');
    final right = sides.contains('right');
    if ((up || down) && (left || right)) {
      // 朝著那個角：漸層線跟另外兩個角的連線垂直（CSS 的規則）。
      final x = right ? h : -h;
      final y = down ? w : -w;
      turn = math.atan2(x, -y);
    } else {
      turn = up
          ? 0
          : right
          ? math.pi / 2
          : left
          ? math.pi * 3 / 2
          : math.pi;
    }
  }
  final dx = math.sin(turn);
  final dy = -math.cos(turn);
  final length = (w * dx).abs() + (h * dy).abs();
  final center = rect.center;
  return (center - Offset(dx, dy) * (length / 2), center + Offset(dx, dy) * (length / 2), length);
}

final _plainLength = RegExp(r'^([+-]?\d*\.?\d+)(px|%|vw|vh|vmin|vmax|em|rem)?$');

/// 長度：px、%（照 [base]）、vw、vh、vmin、vmax（照畫面）、em、rem，或 calc()、min()、max()、clamp() 的算式；認不得是 null。
double? _length(String text, double base, _Units units) {
  final lower = text.trim().toLowerCase();
  final match = _plainLength.firstMatch(lower);
  if (match == null) {
    if (!lower.endsWith(')') || !_mathNames.any((name) => lower.startsWith('$name('))) return null;
    final nodes = meaningful(parseCss(lower));
    if (nodes.length != 1) return null;
    final value = _calc(nodes.single, base, units);
    // 算出來要是長度（沒有單位的數只有 0 算長度）。
    return value == null || (value.number && value.value != 0) ? null : value.value;
  }
  final value = double.parse(match[1]!);
  final viewport = units.viewport;
  return switch (match[2]) {
    '%' => value / 100 * base,
    'vw' => value / 100 * viewport.width,
    'vh' => value / 100 * viewport.height,
    'vmin' => value / 100 * math.min(viewport.width, viewport.height),
    'vmax' => value / 100 * math.max(viewport.width, viewport.height),
    // em、rem 照 16px（網頁端根元素的字級；背景的長度很少這樣寫）。
    'em' || 'rem' => value * 16 * units.px,
    _ => value * units.px,
  };
}

/// calc()、min()、max()、clamp() 算出來的值：[number] 是沒有單位的數（乘除用），不然是長度。
typedef _Calc = ({double value, bool number});

/// 一個算式裡的值：數、長度，或再一層算式（沒有名稱的括號照 calc()）。
_Calc? _calc(CssNode node, double base, _Units units) {
  if (node is CssWord) {
    final number = double.tryParse(node.value);
    if (number != null) return (value: number, number: true);
    final length = _plainLength.hasMatch(node.value.toLowerCase()) ? _length(node.value, base, units) : null;
    return length == null ? null : (value: length, number: false);
  }
  if (node is! CssFunction) return null;
  switch (node.lower) {
    case 'calc' || '':
      return _sum(node.nodes, base, units);
    case 'min' || 'max' || 'clamp':
      final args = [for (final part in splitCss(node.nodes, ',')) _sum(part, base, units)];
      if (args.isEmpty || args.contains(null)) return null;
      final values = args.cast<_Calc>();
      final number = values.first.number;
      if (values.any((value) => value.number != number)) return null;
      if (node.lower == 'clamp') {
        if (values.length != 3) return null;
        return (value: math.max(values[0].value, math.min(values[1].value, values[2].value)), number: number);
      }
      var pick = values.first.value;
      for (final value in values.skip(1)) {
        pick = node.lower == 'min' ? math.min(pick, value.value) : math.max(pick, value.value);
      }
      return (value: pick, number: number);
  }
  return null;
}

/// 加減乘除（先乘除後加減）：加減的兩邊要同一種，乘的一邊、除的右邊要是數。
_Calc? _sum(List<CssNode> nodes, double base, _Units units) {
  // 攤成值與運算子：`*` 可以不留空白（寫在字裡），`/` 是分隔，`+`、`-` 前後要有空白（CSS 的規定）。
  final items = <Object>[];
  for (final node in meaningful(nodes)) {
    if (node is CssDiv) {
      if (node.value != '/') return null;
      items.add('/');
    } else if (node is CssWord && (node.value == '+' || node.value == '-')) {
      items.add(node.value);
    } else if (node is CssWord && node.value.contains('*')) {
      final parts = node.value.split('*');
      for (final (index, part) in parts.indexed) {
        if (index > 0) items.add('*');
        if (part.isNotEmpty) items.add(CssWord(part));
      }
    } else {
      items.add(node);
    }
  }
  var at = 0;
  _Calc? factor() {
    if (at >= items.length || items[at] is! CssNode) return null;
    return _calc(items[at++] as CssNode, base, units);
  }

  _Calc? product() {
    var left = factor();
    while (left != null && at < items.length && (items[at] == '*' || items[at] == '/')) {
      final op = items[at++];
      final right = factor();
      if (right == null) return null;
      if (op == '*') {
        if (!left.number && !right.number) return null;
        left = (value: left.value * right.value, number: left.number && right.number);
      } else {
        if (!right.number || right.value == 0) return null;
        left = (value: left.value / right.value, number: left.number);
      }
    }
    return left;
  }

  var total = product();
  while (total != null && at < items.length && (items[at] == '+' || items[at] == '-')) {
    final op = items[at++];
    final right = product();
    if (right == null || right.number != total.number) return null;
    total = (value: op == '+' ? total.value + right.value : total.value - right.value, number: total.number);
  }
  return at == items.length ? total : null;
}

/// `at` 後面的位置換成畫面上的點（預設置中）。
Offset _position(List<String> words, Rect rect, _Units units) {
  if (words.isEmpty) return rect.center;
  var x = 0.5 * rect.width;
  var y = 0.5 * rect.height;
  final list = [...words];
  // 只有一個值：另一個置中；top、bottom 寫在前面時是垂直的。
  if (list.length == 1) list.add('center');
  if (const ['top', 'bottom'].contains(list[0]) || const ['left', 'right'].contains(list[1])) {
    list.setAll(0, [list[1], list[0]]);
  }
  double axis(String word, double size) => switch (word) {
    'left' || 'top' => 0,
    'right' || 'bottom' => size,
    'center' => size / 2,
    _ => _length(word, size, units) ?? size / 2,
  };
  if (list.isNotEmpty) x = axis(list[0], rect.width);
  if (list.length > 1) y = axis(list[1], rect.height);
  return rect.topLeft + Offset(x, y);
}

ui.Shader _radial(_Radial layer, Rect rect, Size viewport) {
  final units = _Units(viewport);
  final center = _position(layer.at, rect, units);
  final (rx, ry) = _radii(layer.circle, layer.size, center, rect, units);
  final resolved = _resolve(layer.stops, rx);
  return ui.Gradient.radial(
    center,
    rx,
    resolved.colors,
    resolved.stops,
    layer.repeating ? TileMode.repeated : TileMode.clamp,
    _squash(center, rx, ry),
  );
}

/// 徑向漸層的大小（兩個半徑）：關鍵字（closest-side…，沒寫是 farthest-corner）照中心到各邊的距離算，或照寫的長度。
(double, double) _radii(bool circle, List<String> size, Offset center, Rect rect, _Units units) {
  final left = center.dx - rect.left;
  final right = rect.right - center.dx;
  final top = center.dy - rect.top;
  final bottom = rect.bottom - center.dy;
  final keyword = size.isEmpty ? 'farthest-corner' : (_keyword(size.first) ? size.first : null);
  double rx;
  double ry;
  if (keyword != null) {
    final closest = keyword.startsWith('closest');
    final sideX = closest ? math.min(left, right) : math.max(left, right);
    final sideY = closest ? math.min(top, bottom) : math.max(top, bottom);
    if (circle) {
      final radius = keyword.endsWith('side')
          ? (closest ? math.min(sideX, sideY) : math.max(sideX, sideY))
          : math.sqrt(sideX * sideX + sideY * sideY);
      rx = ry = radius;
    } else if (keyword.endsWith('side')) {
      rx = sideX;
      ry = sideY;
    } else {
      rx = sideX * math.sqrt2;
      ry = sideY * math.sqrt2;
    }
  } else {
    rx = _length(size.first, rect.width, units) ?? rect.width / 2;
    ry = size.length > 1 ? _length(size[1], rect.height, units) ?? rx : rx;
  }
  return (math.max(rx, 0.001), math.max(ry, 0.001));
}

/// 橢圓：照圓畫，再沿著中心把高壓成 ry／rx。
Float64List _squash(Offset center, double rx, double ry) {
  final scale = ry / rx;
  return Float64List(16)
    ..[0] = 1
    ..[5] = scale
    ..[10] = 1
    ..[13] = center.dy * (1 - scale)
    ..[15] = 1;
}

ui.Shader _conic(_Conic layer, Rect rect, Size viewport) {
  final center = _position(layer.at, rect, _Units(viewport));
  final resolved = _resolve(layer.stops, 1);
  return ui.Gradient.sweep(
    center,
    resolved.colors,
    resolved.stops,
    layer.repeating ? TileMode.repeated : TileMode.clamp,
    0,
    math.pi * 2,
    _spin(center, layer.from),
  );
}

/// 圓錐漸層的轉法：CSS 從正上方順時針；Flutter 的掃描從右邊（三點鐘）順時針：轉回去 90 度再加上 from（弧度）。
Float64List _spin(Offset center, double from) {
  final turn = from - math.pi / 2;
  final cos = math.cos(turn);
  final sin = math.sin(turn);
  return Float64List(16)
    ..[0] = cos
    ..[1] = sin
    ..[4] = -sin
    ..[5] = cos
    ..[10] = 1
    ..[12] = center.dx - cos * center.dx + sin * center.dy
    ..[13] = center.dy - sin * center.dx - cos * center.dy
    ..[15] = 1;
}

// ---------------------------------------------------------------------------------------------------------------
// 主題包的漸層與圖檔（[CssPaint.background]）

/// 漸層裡一個色標或轉折點的位置：數字與單位（%、px、em、rem、vw、vh、vmin、vmax；conic 的角度換成 deg），或 calc() 這類算式
/// （[unit] 是 calc，原文在 [text]）。
class _At {
  const _At(this.value, this.unit, [this.text = '']);

  final double value;
  final String unit;
  final String text;
}

/// 漸層裡的一個色標（[color] 有值）或轉折點（[color] 是 null，一定有位置）。
class _Mark {
  const _Mark(this.color, this.at);

  final CssColor? color;
  final _At? at;
}

class _Gradient extends _Layer {
  _Gradient({
    required this.kind,
    required this.marks,
    required this.repeating,
    required this.space,
    required this.way,
    required this.legacy,
    this.angle,
    this.sides = const [],
    this.circle = false,
    this.size = const [],
    this.at = const [],
    this.from = 0,
  });

  /// linear、radial、conic。
  final String kind;
  final List<_Mark> marks;
  final bool repeating;

  /// 混色的空間與色相的走法（沒寫 `in` 時：顏色都是舊式的 sRGB 寫法時是 sRGB，否則 oklab）。
  final CssSpace space;
  final CssHueWay way;

  /// 照舊式的 sRGB 混（沒寫 `in`、顏色都是舊式的寫法）：透明度一樣的兩個色標之間直接交給 Flutter。
  final bool legacy;

  /// linear：弧度（0 是往上，順時針）；用 `to` 寫方向時是 null，照 [sides]。
  final double? angle;
  final List<String> sides;

  /// radial：形狀與大小（寫法原樣，小寫）。
  final bool circle;
  final List<String> size;

  /// radial、conic：`at` 後面的位置（寫法原樣，小寫）。
  final List<String> at;

  /// conic：`from` 的角度（弧度）。
  final double from;
}

class _Image extends _Layer {
  _Image(this.url);

  final String url;
}

/// `in <空間>` 認得的色彩空間（CSS Color 4 的 `<color-interpolation-method>`）。
const _gradientSpaces = {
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

const _sideWords = {'top', 'bottom', 'left', 'right'};
const _positionWords = {'top', 'bottom', 'left', 'right', 'center'};

/// 舊式的 sRGB 寫法（CSS Color 4：#…、名稱、rgb()、hsl()、hwb() 在 sRGB 裡混，其他的在 oklab 裡混）。
bool _legacyColor(CssNode node) =>
    node is CssWord || (node is CssFunction && const {'rgb', 'rgba', 'hsl', 'hsla', 'hwb'}.contains(node.lower));

/// 一個漸層函式；認不得的寫法是 null。
_Gradient? _gradient(CssFunction node, {required bool dark}) {
  final match = RegExp(r'^(repeating-)?(linear|radial|conic)-gradient$').firstMatch(node.lower);
  if (match == null) return null;
  final kind = match[2]!;
  final args = [for (final part in splitCss(node.nodes, ',')) meaningful(part)];
  if (args.any((arg) => arg.isEmpty)) return null;
  // 第一段開頭不是顏色時是方向、形狀、位置與混色的空間。
  final head = colorNode(args.first.first, dark: dark) == null ? args.first : null;
  final words = [for (final item in head ?? const <CssNode>[]) _token(item)];
  if (words.contains(null)) return null;
  final list = words.cast<String>().toList();
  var space = CssSpace.oklab;
  var way = CssHueWay.shorter;
  var explicit = false;
  final inAt = list.indexOf('in');
  if (inAt >= 0) {
    if (inAt + 1 >= list.length) return null;
    final found = _gradientSpaces[list[inAt + 1]];
    if (found == null) return null;
    space = found;
    var end = inAt + 2;
    if (end + 1 < list.length && list[end + 1] == 'hue') {
      final given = CssHueWay.values.where((item) => item.name == list[end]).firstOrNull;
      if (given == null || space.hueAt < 0) return null;
      way = given;
      end += 2;
    }
    list.removeRange(inAt, end);
    explicit = true;
  }

  final marks = <_Mark>[];
  var legacy = true;
  for (final arg in head == null ? args : args.skip(1)) {
    final color = colorNode(arg.first, dark: dark);
    if (color == null) {
      // 轉折點：單獨一個位置。
      final at = arg.length == 1 ? _markAt(arg.first, kind) : null;
      if (at == null) return null;
      marks.add(_Mark(null, at));
      continue;
    }
    legacy = legacy && _legacyColor(arg.first);
    if (arg.length == 1) {
      marks.add(_Mark(color, null));
      continue;
    }
    if (arg.length > 3) return null;
    for (final item in arg.skip(1)) {
      final at = _markAt(item, kind);
      if (at == null) return null;
      marks.add(_Mark(color, at));
    }
  }
  // 頭尾要是色標，轉折點不能連著兩個。
  if (marks.isEmpty || marks.first.color == null || marks.last.color == null) return null;
  for (var index = 1; index < marks.length; index++) {
    if (marks[index].color == null && marks[index - 1].color == null) return null;
  }
  if (!explicit) space = legacy ? CssSpace.srgb : CssSpace.oklab;
  final repeating = match[1] != null;
  final srgb = legacy && !explicit;

  bool lengthWord(String word) => _isLength(word);
  bool position(List<String> words) =>
      words.isNotEmpty && words.length <= 2 && words.every((word) => _positionWords.contains(word) || lengthWord(word));
  _Gradient make({
    double? angle,
    List<String> sides = const [],
    bool circle = false,
    List<String> size = const [],
    List<String> at = const [],
    double from = 0,
  }) => _Gradient(
    kind: kind,
    marks: marks,
    repeating: repeating,
    space: space,
    way: way,
    legacy: srgb,
    angle: angle,
    sides: sides,
    circle: circle,
    size: size,
    at: at,
    from: from,
  );

  switch (kind) {
    case 'linear':
      if (list.isEmpty) return make(angle: math.pi);
      if (list.first == 'to') {
        final sides = list.skip(1).toList();
        if (sides.isEmpty || sides.length > 2 || !sides.every(_sideWords.contains)) return null;
        if (sides.length == 2 && sides.contains('top') == sides.contains('bottom')) return null;
        return make(sides: sides);
      }
      if (list.length != 1) return null;
      final angle = _angle(list.single);
      return angle == null ? null : make(angle: angle);
    case 'radial':
      final at = list.indexOf('at');
      final shape = at < 0 ? list : list.sublist(0, at);
      final where = at < 0 ? const <String>[] : list.sublist(at + 1);
      if (at >= 0 && !position(where)) return null;
      final size = [
        for (final word in shape)
          if (word != 'circle' && word != 'ellipse') word,
      ];
      if (shape.length - size.length > 1 || size.length > 2) return null;
      if (size.isNotEmpty && !(size.length == 1 && _keyword(size.single)) && !size.every(lengthWord)) return null;
      final circle =
          shape.contains('circle') || (!shape.contains('ellipse') && size.length == 1 && !_keyword(size.first));
      if (circle && size.length == 2) return null;
      return make(circle: circle, size: size, at: where);
    default:
      final from = list.indexOf('from');
      final at = list.indexOf('at');
      double turn = 0;
      if (from >= 0) {
        final angle = from + 1 < list.length ? _angle(list[from + 1]) : null;
        if (angle == null) return null;
        turn = angle;
      }
      final where = at < 0 ? const <String>[] : list.sublist(at + 1);
      if (at >= 0 && !position(where)) return null;
      if ((from >= 0 ? 2 : 0) + (at >= 0 ? 1 + where.length : 0) != list.length) return null;
      return make(at: where, from: turn);
  }
}

/// 色標或轉折點的位置（conic 收角度與百分比，其他收長度與百分比；長度另收 calc() 這類算式）。
_At? _markAt(CssNode node, String kind) {
  if (node is CssFunction && kind != 'conic') {
    final text = _token(node);
    return text != null && _isLength(text) ? _At(0, 'calc', text) : null;
  }
  if (node is! CssWord) return null;
  final match = RegExp(
    r'^([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)(%|px|em|rem|vw|vh|vmin|vmax|deg|grad|rad|turn)?$',
    caseSensitive: false,
  ).firstMatch(node.value);
  if (match == null) return null;
  final value = double.parse(match[1]!);
  final unit = (match[2] ?? '').toLowerCase();
  if (unit.isEmpty) return value == 0 ? _At(0, kind == 'conic' ? 'deg' : 'px') : null;
  if (kind == 'conic') {
    return switch (unit) {
      '%' => _At(value, '%'),
      'deg' => _At(value, 'deg'),
      'grad' => _At(value * 0.9, 'deg'),
      'rad' => _At(value * 180 / math.pi, 'deg'),
      'turn' => _At(value * 360, 'deg'),
      _ => null,
    };
  }
  if (const {'deg', 'grad', 'rad', 'turn'}.contains(unit)) return null;
  return _At(value, unit);
}

/// 位置換成漸層線上的比例（0 是起點、1 是終點）：長度照漸層線的 [length] 換算，角度照一整圈。
double _offsetOf(_At at, double length, _Units units) {
  switch (at.unit) {
    case '%':
      return at.value / 100;
    case 'deg':
      return at.value / 360;
  }
  final viewport = units.viewport;
  final px = switch (at.unit) {
    'calc' => _length(at.text, length, units) ?? 0,
    'em' || 'rem' => at.value * 16 * units.px,
    'vw' => at.value / 100 * viewport.width,
    'vh' => at.value / 100 * viewport.height,
    'vmin' => at.value / 100 * math.min(viewport.width, viewport.height),
    'vmax' => at.value / 100 * math.max(viewport.width, viewport.height),
    _ => at.value * units.px,
  };
  return length <= 0 ? 0 : px / length;
}

/// 照 CSS Images 4 補齊每一個色標與轉折點的位置：第一個色標沒寫是 0、最後一個是 1；比前面小的拉到前面最大的那一個；中間沒寫
/// 的色標在前後有位置的兩個之間平均分。
List<double> _fixup(List<_Mark> marks, double length, _Units units) {
  final at = [for (final mark in marks) mark.at == null ? null : _offsetOf(mark.at!, length, units)];
  at[0] ??= 0;
  at[at.length - 1] ??= 1;
  var most = double.negativeInfinity;
  for (var index = 0; index < at.length; index++) {
    final value = at[index];
    if (value == null) continue;
    if (value < most) {
      at[index] = most;
    } else {
      most = value;
    }
  }
  var start = 0;
  for (var index = 1; index < at.length; index++) {
    if (at[index] == null) continue;
    final gap = index - start;
    for (var step = 1; step < gap; step++) {
      at[start + step] = at[start]! + (at[index]! - at[start]!) * step / gap;
    }
    start = index;
  }
  return [for (final value in at) value!];
}

/// 一段 CSS 混色切成這麼多小段（每一小段之間 Flutter 照 sRGB 直接混；16 段時跟 oklab 混出來的差不到一個色階）。
const _subdivide = 16;

typedef _Ramp = ({List<Color> colors, List<double> stops});

/// 漸層線上的顏色：照 CSS 混好的每一點與位置（可以超出 0–1；Flutter 在相鄰的兩點之間照 sRGB 直接混）。
_Ramp _ramp(_Gradient gradient, List<double> at) {
  final colors = <Color>[];
  final stops = <double>[];
  void add(Color color, double t) {
    if (stops.isNotEmpty && stops.last == t && colors.last == color) return;
    colors.add(color);
    stops.add(t);
  }

  final marks = gradient.marks;
  final indices = [
    for (final (index, mark) in marks.indexed)
      if (mark.color != null) index,
  ];
  if (indices.length == 1) {
    // 只有一個色標：整片那個顏色。
    final color = marks[indices.single].color!.toColor();
    return (colors: [color, color], stops: const [0.0, 1.0]);
  }
  for (var k = 0; k + 1 < indices.length; k++) {
    final i = indices[k];
    final j = indices[k + 1];
    final a = marks[i].color!;
    final b = marks[j].color!;
    final ta = at[i];
    final tb = at[j];
    final hint = j - i == 2 ? at[i + 1] : null;
    final ca = a.toColor();
    final cb = b.toColor();
    if (tb <= ta) {
      add(ca, ta);
      add(cb, tb);
      continue;
    }
    if (hint == null && gradient.legacy) {
      final aa = a.alpha ?? 1;
      final ab = b.alpha ?? 1;
      if (aa == ab) {
        add(ca, ta);
        add(cb, tb);
        continue;
      }
      // 淡到透明（或從透明出來）：透明的那一端換成另一端的顏色、透明度 0，跟預乘混色一樣。
      if (aa == 0) {
        add(cb.withValues(alpha: 0), ta);
        add(cb, tb);
        continue;
      }
      if (ab == 0) {
        add(ca, ta);
        add(ca.withValues(alpha: 0), tb);
        continue;
      }
    }
    final mid = hint == null ? 0.5 : (hint - ta) / (tb - ta);
    final samples = [
      for (var step = 0; step <= _subdivide; step++)
        mixCss(a, 1 - _hinted(step / _subdivide, mid), b, space: gradient.space, way: gradient.way).toColor(),
    ];
    // 透明的一端（transparent 是透明的黑）：CSS 預乘之後混，它的顏色不算；Flutter 在相鄰兩點之間照非預乘混，要換成旁邊那一點的
    // 顏色、透明度 0，不然第一小段會混出一圈灰（Stripe 风格新会话頁淡到 --bg 的那一層，白底上看得到一圈淡灰的環）。
    if (samples.first.a == 0) samples.first = samples[1].withValues(alpha: 0);
    if (samples.last.a == 0) samples.last = samples[_subdivide - 1].withValues(alpha: 0);
    for (final (step, color) in samples.indexed) {
      add(color, ta + (tb - ta) * step / _subdivide);
    }
  }
  return (colors: colors, stops: stops);
}

/// 轉折點：在 [mid]（兩個色標之間的比例）剛好混一半（CSS Images 4 的 transition hint）。
double _hinted(double f, double mid) {
  if (mid <= 0) return f > 0 ? 1 : 0;
  if (mid >= 1) return f < 1 ? 0 : 1;
  if ((mid - 0.5).abs() < 1e-9) return f;
  return math.pow(f, math.log(0.5) / math.log(mid)).toDouble();
}

/// 一點的顏色：照 [ramp] 相鄰兩點之間照 sRGB 直接混（跟 Flutter 畫的一樣）。
Color _rampAt(_Ramp ramp, double t) {
  final stops = ramp.stops;
  final colors = ramp.colors;
  if (t <= stops.first) return colors.first;
  if (t >= stops.last) return colors.last;
  for (var index = 1; index < stops.length; index++) {
    if (t <= stops[index]) {
      final span = stops[index] - stops[index - 1];
      return Color.lerp(colors[index - 1], colors[index], span <= 0 ? 1.0 : (t - stops[index - 1]) / span)!;
    }
  }
  return colors.last;
}

/// 只留 [lo]–[hi] 之間的那一段，兩端補上那兩點的顏色。
_Ramp _clip(_Ramp ramp, double lo, double hi) {
  final colors = <Color>[_rampAt(ramp, lo)];
  final stops = <double>[lo];
  for (final (index, t) in ramp.stops.indexed) {
    if (t > lo && t < hi) {
      colors.add(ramp.colors[index]);
      stops.add(t);
    }
  }
  colors.add(_rampAt(ramp, hi));
  stops.add(hi);
  return (colors: colors, stops: stops);
}

/// 換成 Flutter 的色標：位置照 [start]–[end] 換成 0–1。
List<double> _rescale(List<double> stops, double start, double end) {
  final span = end - start;
  return [for (final t in stops) span <= 0 ? 0.0 : ((t - start) / span).clamp(0.0, 1.0)];
}

/// 重複的漸層：照第一個到最後一個色標那一段重複，挪到從 0 與一個週期之間起（重複的圖樣不變）；那一段的長度是 0 時是 null。
_Ramp? _period(_Ramp ramp) {
  final first = ramp.stops.first;
  final span = ramp.stops.last - first;
  if (span <= 1e-9) return null;
  final shift = (first / span).floorToDouble() * span;
  return (colors: ramp.colors, stops: [for (final t in ramp.stops) t - shift]);
}

/// 重複的一段（[_period] 挪好的，從 s 到 s + 週期）換成從 0 到一個週期：週期之後的那一截接到前面（重複的圖樣不變）。
/// 徑向與圓錐的漸層從中心、從正上方起算，用這個不必另外指定起點。
_Ramp _rotate(_Ramp period) {
  final stops = period.stops;
  final span = stops.last - stops.first;
  final colors = <Color>[_rampAt(period, span)];
  final out = <double>[0];
  for (final (index, t) in stops.indexed) {
    if (t > span) {
      colors.add(period.colors[index]);
      out.add(t - span);
    }
  }
  for (final (index, t) in stops.indexed) {
    if (t <= span) {
      colors.add(period.colors[index]);
      out.add(t);
    }
  }
  colors.add(_rampAt(period, span));
  out.add(span);
  return (colors: colors, stops: out);
}

ui.Shader? _gradientShader(_Gradient gradient, Rect rect, _Units units) {
  final mode = gradient.repeating ? TileMode.repeated : TileMode.clamp;
  switch (gradient.kind) {
    case 'linear':
      final (from, to, length) = _line(gradient.angle, gradient.sides, rect);
      var ramp = _ramp(gradient, _fixup(gradient.marks, length, units));
      if (gradient.repeating) {
        final period = _period(ramp);
        if (period == null) return _flat(ramp.colors.last);
        ramp = period;
      }
      // 色標超出漸層線時把線拉長（Flutter 的色標要在 0–1 之間）。
      final start = gradient.repeating ? ramp.stops.first : math.min(ramp.stops.first, 0.0);
      final end = gradient.repeating ? ramp.stops.last : math.max(ramp.stops.last, 1.0);
      final direction = to - from;
      return ui.Gradient.linear(
        from + direction * start,
        from + direction * end,
        ramp.colors,
        _rescale(ramp.stops, start, end),
        mode,
      );
    case 'radial':
      final center = _position(gradient.at, rect, units);
      final (rx, ry) = _radii(gradient.circle, gradient.size, center, rect, units);
      var ramp = _ramp(gradient, _fixup(gradient.marks, rx, units));
      if (gradient.repeating) {
        final period = _period(ramp);
        if (period == null) return _flat(ramp.colors.last);
        // 從中心起一個週期一圈，往外重複。
        final turn = _rotate(period);
        final span = turn.stops.last;
        return ui.Gradient.radial(
          center,
          rx * span,
          turn.colors,
          _rescale(turn.stops, 0, span),
          mode,
          _squash(center, rx, ry),
        );
      }
      // 半徑不能是負的：0 以內的那一段照 0 那一點的顏色。
      if (ramp.stops.first < 0) ramp = _clip(ramp, 0, math.max(ramp.stops.last, 0));
      final end = math.max(ramp.stops.last, 1e-6);
      return ui.Gradient.radial(
        center,
        rx * end,
        ramp.colors,
        _rescale(ramp.stops, 0, end),
        mode,
        _squash(center, rx, ry),
      );
    default:
      final center = _position(gradient.at, rect, units);
      var ramp = _ramp(gradient, _fixup(gradient.marks, 1, units));
      if (gradient.repeating) {
        final period = _period(ramp);
        if (period == null) return _flat(ramp.colors.last);
        // 從正上方（轉過 from）起一個週期，照角度重複。
        final turn = _rotate(period);
        final span = turn.stops.last;
        return ui.Gradient.sweep(
          center,
          turn.colors,
          _rescale(turn.stops, 0, span),
          mode,
          0,
          span * math.pi * 2,
          _spin(center, gradient.from),
        );
      }
      // 一圈之外的那一段不畫：0 與一整圈那兩點照原本算的顏色。
      ramp = _clip(ramp, 0, 1);
      return ui.Gradient.sweep(center, ramp.colors, ramp.stops, mode, 0, math.pi * 2, _spin(center, gradient.from));
  }
}

/// 整片一個顏色（重複的漸層那一段長度是 0 時）。
ui.Shader _flat(Color color) => ui.Gradient.linear(Offset.zero, const Offset(1, 0), [color, color]);

/// 圖檔照一格（[tile]）的位置與大小鋪，往兩個方向重複（不重複的方向由畫的範圍裁掉）。
ui.Shader _imageShader(CssImage found, Rect tile) {
  final image = found.image;
  final matrix = Float64List(16)
    ..[0] = tile.width / image.width
    ..[5] = tile.height / image.height
    ..[10] = 1
    ..[12] = tile.left
    ..[13] = tile.top
    ..[15] = 1;
  return ImageShader(image, TileMode.repeated, TileMode.repeated, matrix);
}

// ---------------------------------------------------------------------------------------------------------------
// 每一層的位置、大小與重複（CSS Backgrounds 3）

/// 一格一格畫時最多這麼多格（很小的格子鋪滿大畫面時不畫那一層，免得一畫就是幾萬次）。
const _tileLimit = 4096;

/// 照 [placement] 畫一層漸層或圖檔：[area] 是那一塊（background-origin 與 background-clip 都照它）。漸層一格就蓋住看得到的
/// 範圍時畫一次；沿著軸的線性漸層（網格線）整排用同一個 Flutter 漸層照週期重複；其他的一格一格平移同一個漸層畫。
void _paintPlaced(Canvas canvas, Rect area, _Layer layer, _Placement placement, _Units units, CssImageLookup? image) {
  CssImage? found;
  if (layer is _Image) {
    found = image?.call(layer.url);
    if (found == null) return;
  }
  final size = _tileSize(placement, area.size, units, found);
  if (size == null || !(size.width > 0 && size.height > 0) || !size.isFinite) return;
  final tile = (area.topLeft + _tileOffset(placement.position, area.size, size, units)) & size;
  final repeatX = placement.repeatX != 'no-repeat';
  final repeatY = placement.repeatY != 'no-repeat';
  final visible = Rect.fromLTRB(
    repeatX ? area.left : math.max(area.left, tile.left),
    repeatY ? area.top : math.max(area.top, tile.top),
    repeatX ? area.right : math.min(area.right, tile.right),
    repeatY ? area.bottom : math.min(area.bottom, tile.bottom),
  );
  if (visible.width <= 0 || visible.height <= 0) return;
  if (found != null) {
    canvas.drawRect(
      visible,
      Paint()
        ..shader = _imageShader(found, tile)
        ..filterQuality = FilterQuality.medium,
    );
    return;
  }
  final gradient = layer as _Gradient;
  const slack = 1e-6;
  final covered =
      tile.left <= visible.left + slack &&
      tile.top <= visible.top + slack &&
      tile.right >= visible.right - slack &&
      tile.bottom >= visible.bottom - slack;
  if (covered) {
    final shader = _gradientShader(gradient, tile, units);
    if (shader != null) canvas.drawRect(visible, Paint()..shader = shader);
    return;
  }
  final strip = _tiledLinear(gradient, tile, units);
  if (strip != null) {
    canvas.drawRect(visible, Paint()..shader = strip);
    return;
  }
  final shader = _gradientShader(gradient, Offset.zero & size, units);
  if (shader == null) return;
  final x0 = repeatX ? ((visible.left - tile.left) / size.width).floor() : 0;
  final x1 = repeatX ? ((visible.right - tile.left) / size.width).ceil() : 1;
  final y0 = repeatY ? ((visible.top - tile.top) / size.height).floor() : 0;
  final y1 = repeatY ? ((visible.bottom - tile.top) / size.height).ceil() : 1;
  if ((x1 - x0) * (y1 - y0) > _tileLimit) return;
  // 格子之間不反鋸齒：相鄰兩格的邊各算一次會在接縫多疊一層半透明的顏色。
  final paint = Paint()
    ..shader = shader
    ..isAntiAlias = false;
  canvas.save();
  canvas.clipRect(visible);
  for (var y = y0; y < y1; y++) {
    for (var x = x0; x < x1; x++) {
      canvas.save();
      canvas.translate(tile.left + x * size.width, tile.top + y * size.height);
      canvas.drawRect(Offset.zero & size, paint);
      canvas.restore();
    }
  }
  canvas.restore();
}

/// 沿著軸的線性漸層（to right、to bottom、90deg 這類）一格一格鋪：漸層在另一個方向不變，沿著軸照一格的長度重複，整排用
/// 同一個 Flutter 漸層畫。不是沿著軸、本身是 repeating-、色標超出那一格時是 null。
ui.Shader? _tiledLinear(_Gradient gradient, Rect tile, _Units units) {
  if (gradient.kind != 'linear' || gradient.repeating) return null;
  final angle = gradient.angle;
  final quarter = angle == null ? null : angle / (math.pi / 2);
  final axis = angle == null ? gradient.sides.length == 1 : (quarter! - quarter.roundToDouble()).abs() < 1e-9;
  if (!axis) return null;
  final (from, to, length) = _line(angle, gradient.sides, tile);
  final ramp = _ramp(gradient, _fixup(gradient.marks, length, units));
  if (ramp.stops.first < 0 || ramp.stops.last > 1) return null;
  // 頭尾補上 0 與 1（一格裡第一個色標之前、最後一個之後照那兩個顏色）。
  final colors = [ramp.colors.first, ...ramp.colors, ramp.colors.last];
  final stops = [0.0, ...ramp.stops, 1.0];
  return ui.Gradient.linear(from, to, colors, stops, TileMode.repeated);
}

/// 一格的大小（background-size）。漸層沒有原本的大小與比例：auto 是整塊；圖檔的原本大小照 CSS 像素換算，SVG 沒寫寬高時
/// 只有比例（auto 照 contain）。寫法認不得時是 null。
Size? _tileSize(_Placement placement, Size area, _Units units, CssImage? found) {
  final natural = found?.size == null ? null : found!.size! * units.px;
  final ratio = found == null
      ? null
      : found.size != null
      ? found.size!.width / math.max(found.size!.height, 1e-6)
      : found.image.width / math.max(found.image.height, 1);
  final given = placement.size;
  Size contain(bool cover) {
    if (ratio == null) return area;
    final wide = area.width / math.max(area.height, 1e-6) > ratio;
    return wide != cover ? Size(area.height * ratio, area.height) : Size(area.width, area.width / ratio);
  }

  if (given.length == 1 && (given.first == 'cover' || given.first == 'contain')) return contain(given.first == 'cover');
  final sx = given.isEmpty ? 'auto' : given[0];
  final sy = given.length < 2 ? 'auto' : given[1];
  var x = sx == 'auto' ? null : _length(sx, area.width, units);
  var y = sy == 'auto' ? null : _length(sy, area.height, units);
  if ((sx != 'auto' && x == null) || (sy != 'auto' && y == null)) return null;
  if (x == null && y == null) {
    if (natural != null) return _rounded(placement, area, natural, keepRatio: true);
    return _rounded(placement, area, ratio != null ? contain(false) : area, keepRatio: true);
  }
  if (y == null) {
    y = ratio != null ? x! / ratio : (natural?.height ?? area.height);
  } else {
    x ??= ratio != null ? y * ratio : (natural?.width ?? area.width);
  }
  return _rounded(placement, area, Size(x!, y), keepRatio: sx == 'auto' || sy == 'auto');
}

/// background-repeat: round：照放得下的整數格縮放；只有一個方向 round、另一個方向的大小是 auto 時照比例跟著縮放。
Size _rounded(_Placement placement, Size area, Size size, {required bool keepRatio}) {
  final roundX = placement.repeatX == 'round' && size.width > 0;
  final roundY = placement.repeatY == 'round' && size.height > 0;
  if (!roundX && !roundY) return size;
  var x = size.width;
  var y = size.height;
  if (roundX) x = area.width / math.max(1, (area.width / size.width).round());
  if (roundY) y = area.height / math.max(1, (area.height / size.height).round());
  if (keepRatio && roundX && !roundY) y = size.height * x / size.width;
  if (keepRatio && roundY && !roundX) x = size.width * y / size.height;
  return Size(x, y);
}

const _horizontal = {'left', 'right'};
const _vertical = {'top', 'bottom'};

/// 一格左上角在那一塊裡的位置（background-position）：百分比照「那一塊減一格」的空間算；3、4 個值是邊加上離那一邊的距離
/// （`right 10px bottom 20px`，center 不接距離）。
Offset _tileOffset(List<String> words, Size area, Size tile, _Units units) {
  if (words.isEmpty) return Offset.zero;
  final roomX = area.width - tile.width;
  final roomY = area.height - tile.height;
  double at(String word, double room) => switch (word) {
    'left' || 'top' => 0,
    'right' || 'bottom' => room,
    'center' => room / 2,
    _ => _length(word, room, units) ?? 0,
  };
  if (words.length <= 2) {
    var x = words[0];
    var y = words.length > 1 ? words[1] : 'center';
    if (_vertical.contains(x) || _horizontal.contains(y)) (x, y) = (y, x);
    return Offset(at(x, roomX), at(y, roomY));
  }
  String? xEdge;
  String? yEdge;
  String? xOff;
  String? yOff;
  for (var index = 0; index < words.length; index++) {
    final edge = words[index];
    final offset = index + 1 < words.length && !_positionWords.contains(words[index + 1]) ? words[++index] : null;
    if (_horizontal.contains(edge) && xEdge == null) {
      xEdge = edge;
      xOff = offset;
    } else if (_vertical.contains(edge) && yEdge == null) {
      yEdge = edge;
      yOff = offset;
    } else if (edge != 'center' || offset != null) {
      return Offset.zero;
    }
  }
  double place(String? edge, String? offset, double room) {
    final distance = offset == null ? 0.0 : (_length(offset, room, units) ?? 0);
    return switch (edge) {
      'left' || 'top' => distance,
      'right' || 'bottom' => room - distance,
      _ => room / 2,
    };
  }

  return Offset(place(xEdge, xOff, roomX), place(yEdge, yOff, roomY));
}
