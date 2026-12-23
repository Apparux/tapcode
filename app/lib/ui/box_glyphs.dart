// 終端裡的框線與方塊字元自己畫（網頁端 xterm.js 的 customGlyphs：設定「性能」的 GPU 加速預設開著，由 @xterm/addon-webgl
// 的 CustomGlyphs.ts 照格子畫）。照字型畫的話線的粗細跟著字型（Inconsolata 12px 約 1.2px，抗鋸齒成兩三個像素），格與格
// 接縫的地方重疊得亮一點，看起來像虛線（Flutter 網頁版 1 倍縮放時最明顯）。這裡照格子畫：
// - 框線（U+2500–U+257F）照 xterm.js 的路徑定義（下面的 [_box] 由 CustomGlyphs.ts 的 boxDrawingDefinitions 轉過來，
//   座標是一格的比例），細線 1 個 CSS 像素、粗線 3 個。直的、橫的畫成實心的長方形，邊對齊裝置像素：到格子邊的接上隔壁
//   那一格，轉角與 T 字的接點補到另一條線的外緣；圓角（╭╮╯╰）與斜線（╱╲╳）照路徑描邊，直的那一段同樣對齊。
// - 方塊（U+2580–U+259F 與 legacy computing 的幾個）照八分之一格的長方形；陰影（░▒▓）照 xterm.js 的點陣，一點一個裝置像素。
// 整個畫面裡同一個顏色的收在一起，畫完字再一次畫（[BoxGlyphs.paint]）；一整格寬的橫線、方塊連著同一個字元時併成一段。
//
// 跟 xterm.js 不同：xterm.js 把線心放在半個裝置像素上，2 倍螢幕時 2 像素寬的線糊成 3 像素，這裡照線寬的奇偶對齊，每一倍
// 都是實的；轉角補滿（xterm.js 粗細不同的兩段在轉角缺一小角）；powerline 的符號照字型畫。路徑與點陣的定義的版權：xterm.js
// （MIT）。
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

/// 要自己畫的字元：框線、方塊（U+2500–U+259F 全部），與 legacy computing 裡 xterm.js 也自己畫的幾個方塊。
bool isBoxGlyph(int code) => (code >= 0x2500 && code <= 0x259f) || (code >= 0x1fb70 && _blocks.containsKey(code));

/// 要自己畫的字元：照顏色收集，[paint] 一次畫完（同一個顏色一次 drawPath：半透明的淡色字在接點不會疊成兩倍深）。
class BoxGlyphs {
  final _fills = <Color, Path>{};
  final _strokes = <(Color, double), Path>{};
  final _shaded = <(int, Color), Path>{};

  /// 裝置像素比（陰影的點陣照它對齊）。
  double _ratio = 1;

  bool get isEmpty => _fills.isEmpty && _strokes.isEmpty && _shaded.isEmpty;

  /// 連著幾格同一個字元能不能併成一段畫（整格寬的橫線、方塊與陰影）。每一格都會問，記下來。
  static bool mergeable(int code) =>
      _mergeable[code] ??= _shades.containsKey(code) || (_shapeOf(code, 0.15, 0.15)?.spans ?? false);

  static final _mergeable = <int, bool>{};

  /// [code] 畫在 [cell]（一格的位置與大小；[count] 格連著的同一個字元時從第一格的左緣起），[ratio] 是一個邏輯像素幾個
  /// 裝置像素。
  void add(int code, Color color, Rect cell, double ratio, {int count = 1}) {
    if (cell.width <= 0 || cell.height <= 0) return;
    _ratio = ratio;
    final box = Rect.fromLTRB(
      _edge(cell.left, ratio),
      _edge(cell.top, ratio),
      _edge(cell.left + cell.width * count, ratio),
      _edge(cell.bottom, ratio),
    );
    if (_shades.containsKey(code)) {
      (_shaded[(code, color)] ??= Path()).addRect(box);
      return;
    }
    final blocks = _blocks[code];
    if (blocks != null) {
      final path = _fills[color] ??= Path();
      final width = cell.width * count;
      for (final (x, y, w, h) in blocks) {
        // 整格寬的（併成一段時）照整段的寬；其他的照第一格。
        final unit = w == 8 && x == 0 ? width / 8 : cell.width / 8;
        path.addRect(
          Rect.fromLTRB(
            _edge(cell.left + x * unit, ratio),
            _edge(cell.top + y * cell.height / 8, ratio),
            _edge(cell.left + (x + w) * unit, ratio),
            _edge(cell.top + (y + h) * cell.height / 8, ratio),
          ),
        );
      }
      return;
    }
    // xterm.js 的 xp、yp：雙線之間的距離照一格的寬（0.15 格寬）換成高的比例。
    final shape = _shapeOf(code, 0.15, 0.15 * cell.width / cell.height);
    if (shape == null) return;
    final frame = Rect.fromLTWH(cell.left, cell.top, cell.width * count, cell.height);
    if (shape.lines.isNotEmpty) {
      final path = _fills[color] ??= Path();
      for (final line in shape.lines) {
        path.addRect(_lineRect(line, frame, ratio));
      }
    }
    for (final stroke in shape.strokes) {
      final width = _deviceWidth(stroke.weight, ratio);
      final path = _strokes[(color, width / ratio)] ??= Path();
      path.addPath(_strokePath(stroke, frame, ratio, width), Offset.zero);
    }
  }

  /// 畫出收集的、清空。
  void paint(Canvas canvas) {
    for (final MapEntry(key: color, value: path) in _fills.entries) {
      canvas.drawPath(path, Paint()..color = color);
    }
    for (final MapEntry(key: (color, width), value: path) in _strokes.entries) {
      canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = width
          ..strokeCap = StrokeCap.butt
          ..strokeJoin = StrokeJoin.miter,
      );
    }
    // 陰影：點陣（白點）平鋪、一點一個裝置像素，染成字的顏色。
    final scale = Float64List(16)
      ..[0] = 1 / _ratio
      ..[5] = 1 / _ratio
      ..[10] = 1
      ..[15] = 1;
    for (final MapEntry(key: (code, color), value: path) in _shaded.entries) {
      canvas.drawPath(
        path,
        Paint()
          ..shader = ImageShader(
            _patternOf(code),
            TileMode.repeated,
            TileMode.repeated,
            scale,
            filterQuality: FilterQuality.none,
          )
          ..colorFilter = ColorFilter.mode(color, BlendMode.srcIn),
      );
    }
    _fills.clear();
    _strokes.clear();
    _shaded.clear();
  }
}

/// 陰影的點陣畫成一張小圖（白點、其他透明），每種一張。
final _patterns = <int, Image>{};

Image _patternOf(int code) => _patterns[code] ??= () {
  final rows = _shades[code]!;
  final recorder = PictureRecorder();
  final canvas = Canvas(recorder);
  final white = Paint()..color = const Color(0xffffffff);
  for (var y = 0; y < rows.length; y++) {
    for (var x = 0; x < rows[y].length; x++) {
      if (rows[y][x] == 1) canvas.drawRect(Rect.fromLTWH(x.toDouble(), y.toDouble(), 1, 1), white);
    }
  }
  final picture = recorder.endRecording();
  final image = picture.toImageSync(rows.first.length, rows.length);
  picture.dispose();
  return image;
}();

// ── 對齊裝置像素 ──

/// 一個邊（格子的邊、方塊的邊）對齊到最近的裝置像素。
double _edge(double value, double ratio) => (value * ratio).roundToDouble() / ratio;

/// 一條線寬幾個裝置像素（細線 1 個 CSS 像素、粗線 3 個，至少 1 個裝置像素）。
double _deviceWidth(int weight, double ratio) => math.max(1, (weight * ratio).roundToDouble());

/// 線心在 [center]（邏輯像素）、寬 [width] 個裝置像素的線佔哪一段（對齊裝置像素，寬度奇偶都是實的）。
(double, double) _span(double center, double width, double ratio) {
  final start = (center * ratio - width / 2).roundToDouble();
  return (start / ratio, (start + width) / ratio);
}

/// 一段直的或橫的線畫成的長方形：到格子邊的接上隔壁（照 [_edge]），接到另一條線的那一端補到那條線的外緣，其他的端點
/// 照原位置對齊（虛線）。
Rect _lineRect(_Line line, Rect frame, double ratio) {
  final width = _deviceWidth(line.weight, ratio);
  double along(double fraction, double origin, double size, double join, {required bool low}) {
    if (fraction <= 0) return _edge(origin, ratio);
    if (fraction >= 1) return _edge(origin + size, ratio);
    if (join > 0) {
      final span = _span(origin + fraction * size, _deviceWidth(join.round(), ratio), ratio);
      return low ? span.$1 : span.$2;
    }
    return _edge(origin + fraction * size, ratio);
  }

  if (line.horizontal) {
    final (top, bottom) = _span(frame.top + line.y1 * frame.height, width, ratio);
    final left = along(line.x1, frame.left, frame.width, line.join1, low: true);
    final right = along(line.x2, frame.left, frame.width, line.join2, low: false);
    return Rect.fromLTRB(left, top, right, bottom);
  }
  final (left, right) = _span(frame.left + line.x1 * frame.width, width, ratio);
  final top = along(line.y1, frame.top, frame.height, line.join1, low: true);
  final bottom = along(line.y2, frame.top, frame.height, line.join2, low: false);
  return Rect.fromLTRB(left, top, right, bottom);
}

/// 描邊的那幾筆（圓角、斜線）：格子邊與正中的座標照直線的對齊方式放，圓角的直段、接到隔壁的那一端跟橫線、直線接得上。
Path _strokePath(_Stroke stroke, Rect frame, double ratio, double width) {
  double map(double fraction, double origin, double size) {
    if (fraction <= 0) return _edge(origin, ratio);
    if (fraction >= 1) return _edge(origin + size, ratio);
    if (fraction == 0.5) {
      final (start, end) = _span(origin + size / 2, width, ratio);
      return (start + end) / 2;
    }
    return origin + fraction * size;
  }

  final path = Path();
  for (final (command, points) in stroke.commands) {
    final mapped = [
      for (var index = 0; index < points.length; index += 2) ...[
        map(points[index], frame.left, frame.width),
        map(points[index + 1], frame.top, frame.height),
      ],
    ];
    switch (command) {
      case 'M':
        path.moveTo(mapped[0], mapped[1]);
      case 'L':
        path.lineTo(mapped[0], mapped[1]);
      case 'C':
        path.cubicTo(mapped[0], mapped[1], mapped[2], mapped[3], mapped[4], mapped[5]);
    }
  }
  return path;
}

// ── 形狀：照 xterm.js 的定義解出來的直線段與描邊 ──

/// 一段直的或橫的線（座標是一格的比例，[x1] ≤ [x2]、[y1] ≤ [y2]）。[join1]、[join2] 是兩端接到的另一條線的粗細
/// （沒接到是 0）：那一端補到那條線的外緣。
class _Line {
  _Line(this.weight, double x1, double y1, double x2, double y2)
    : x1 = math.min(x1, x2),
      x2 = math.max(x1, x2),
      y1 = math.min(y1, y2),
      y2 = math.max(y1, y2);

  final int weight;
  final double x1;
  final double y1;
  final double x2;
  final double y2;
  double join1 = 0;
  double join2 = 0;

  bool get horizontal => y1 == y2;
}

/// 描邊的一筆（含曲線或斜線的那一段路徑）。
class _Stroke {
  _Stroke(this.weight, this.commands);

  final int weight;
  final List<(String, List<double>)> commands;
}

class _Shape {
  _Shape(this.lines, this.strokes);

  final List<_Line> lines;
  final List<_Stroke> strokes;

  /// 只有從左邊到右邊整格寬的橫線：連著的同一個字元可以併成一段。
  bool get spans => strokes.isEmpty && lines.every((line) => line.horizontal && line.x1 <= 0 && line.x2 >= 1);
}

/// 解好的形狀：跟寬高比無關的照字元記（每一格都要查，一次就找到），雙線、圓角的照字元與寬高比記。
final _plain = <int, _Shape>{};
final _shapes = <(int, double, double), _Shape>{};

_Shape? _shapeOf(int code, double xp, double yp) {
  final plain = _plain[code];
  if (plain != null) return plain;
  final definition = _box[code];
  if (definition == null) {
    // 方塊與陰影另外畫；整格寬的方塊可以併。
    final blocks = _blocks[code];
    if (blocks != null && blocks.every((block) => block.$1 == 0 && block.$3 == 8)) {
      return _plain[code] = _Shape([_Line(1, 0, 0, 1, 0)], const []);
    }
    return null;
  }
  if (definition.values.every((value) => value is String)) return _plain[code] = _parse(definition, 0, 0);
  if (_shapes.length > 512) _shapes.clear();
  return _shapes.putIfAbsent((code, xp, yp), () => _parse(definition, xp, yp));
}

_Shape _parse(Map<int, Object> definition, double xp, double yp) {
  final lines = <_Line>[];
  final strokes = <_Stroke>[];
  for (final MapEntry(key: weight, value: value) in definition.entries) {
    final text = value is String ? value : (value as String Function(double, double))(xp, yp);
    // 一筆一筆（M 開頭）：有曲線或斜的線段的整筆描邊，其他的拆成直的、橫的線段。
    final commands = <(String, List<double>)>[];
    void finish() {
      if (commands.isEmpty) return;
      final curved = commands.any((command) => command.$1 == 'C');
      var straight = !curved;
      for (var index = 1; index < commands.length && straight; index++) {
        final from = commands[index - 1].$2;
        final to = commands[index].$2;
        straight = from[from.length - 2] == to[0] || from[from.length - 1] == to[1];
      }
      if (straight) {
        for (var index = 1; index < commands.length; index++) {
          final from = commands[index - 1].$2;
          final to = commands[index].$2;
          lines.add(_Line(weight, from[from.length - 2], from[from.length - 1], to[0], to[1]));
        }
      } else {
        strokes.add(_Stroke(weight, List.of(commands)));
      }
      commands.clear();
    }

    for (final token in text.split(' ')) {
      if (token.isEmpty) continue;
      final type = token[0];
      final numbers = [
        for (final part in token.substring(1).split(','))
          double.parse(part.startsWith('.') ? '0$part' : (part.startsWith('-.') ? '-0${part.substring(1)}' : part)),
      ];
      if (type == 'M') finish();
      commands.add((type, numbers));
    }
    finish();
  }
  // 接點：一段線的端點落在另一條垂直的線上（轉角、T 字、雙線的轉角）時，記下那條線的粗細，畫的時候補到它的外緣。
  const tolerance = 1e-9;
  bool within(double value, double low, double high) => value >= low - tolerance && value <= high + tolerance;
  for (final line in lines) {
    for (final other in lines) {
      if (identical(other, line) || other.horizontal == line.horizontal) continue;
      if (line.horizontal) {
        if (!within(line.y1, other.y1, other.y2)) continue;
        if ((other.x1 - line.x1).abs() < tolerance) line.join1 = math.max(line.join1, other.weight.toDouble());
        if ((other.x1 - line.x2).abs() < tolerance) line.join2 = math.max(line.join2, other.weight.toDouble());
      } else {
        if (!within(line.x1, other.x1, other.x2)) continue;
        if ((other.y1 - line.y1).abs() < tolerance) line.join1 = math.max(line.join1, other.weight.toDouble());
        if ((other.y1 - line.y2).abs() < tolerance) line.join2 = math.max(line.join2, other.weight.toDouble());
      }
    }
  }
  return _Shape(lines, strokes);
}

// ── 定義（xterm.js CustomGlyphs.ts） ──

/// 陰影（░▒▓，patternCharacterDefinitions）：一列一列的點，1 是亮的，一點一個裝置像素。
const _shades = <int, List<List<int>>>{
  0x2591: [
    [1, 0, 0, 0],
    [0, 0, 0, 0],
    [0, 0, 1, 0],
    [0, 0, 0, 0],
  ], // ░
  0x2592: [
    [1, 0],
    [0, 0],
    [0, 1],
    [0, 0],
  ], // ▒
  0x2593: [
    [0, 1],
    [1, 1],
    [1, 0],
    [1, 1],
  ], // ▓
};

/// 方塊（blockElementDefinitions）：八分之一格為單位的長方形（x、y、寬、高）。
const _blocks = <int, List<(int, int, int, int)>>{
  0x2580: [(0, 0, 8, 4)], // ▀
  0x2581: [(0, 7, 8, 1)], // ▁
  0x2582: [(0, 6, 8, 2)], // ▂
  0x2583: [(0, 5, 8, 3)], // ▃
  0x2584: [(0, 4, 8, 4)], // ▄
  0x2585: [(0, 3, 8, 5)], // ▅
  0x2586: [(0, 2, 8, 6)], // ▆
  0x2587: [(0, 1, 8, 7)], // ▇
  0x2588: [(0, 0, 8, 8)], // █
  0x2589: [(0, 0, 7, 8)], // ▉
  0x258a: [(0, 0, 6, 8)], // ▊
  0x258b: [(0, 0, 5, 8)], // ▋
  0x258c: [(0, 0, 4, 8)], // ▌
  0x258d: [(0, 0, 3, 8)], // ▍
  0x258e: [(0, 0, 2, 8)], // ▎
  0x258f: [(0, 0, 1, 8)], // ▏
  0x2590: [(4, 0, 4, 8)], // ▐
  0x2594: [(0, 0, 8, 1)], // ▔
  0x2595: [(7, 0, 1, 8)], // ▕
  0x2596: [(0, 4, 4, 4)], // ▖
  0x2597: [(4, 4, 4, 4)], // ▗
  0x2598: [(0, 0, 4, 4)], // ▘
  0x2599: [(0, 0, 4, 8), (0, 4, 8, 4)], // ▙
  0x259a: [(0, 0, 4, 4), (4, 4, 4, 4)], // ▚
  0x259b: [(0, 0, 4, 8), (4, 0, 4, 4)], // ▛
  0x259c: [(0, 0, 8, 4), (4, 0, 4, 8)], // ▜
  0x259d: [(4, 0, 4, 4)], // ▝
  0x259e: [(4, 0, 4, 4), (0, 4, 4, 4)], // ▞
  0x259f: [(4, 0, 4, 8), (0, 4, 8, 4)], // ▟
  0x1fb70: [(1, 0, 1, 8)],
  0x1fb71: [(2, 0, 1, 8)],
  0x1fb72: [(3, 0, 1, 8)],
  0x1fb73: [(4, 0, 1, 8)],
  0x1fb74: [(5, 0, 1, 8)],
  0x1fb75: [(6, 0, 1, 8)],
  0x1fb76: [(0, 1, 8, 1)],
  0x1fb77: [(0, 2, 8, 1)],
  0x1fb78: [(0, 3, 8, 1)],
  0x1fb79: [(0, 4, 8, 1)],
  0x1fb7a: [(0, 5, 8, 1)],
  0x1fb7b: [(0, 6, 8, 1)],
  0x1fb7c: [(0, 0, 1, 8), (0, 7, 8, 1)],
  0x1fb7d: [(0, 0, 1, 8), (0, 0, 8, 1)],
  0x1fb7e: [(7, 0, 1, 8), (0, 0, 8, 1)],
  0x1fb7f: [(7, 0, 1, 8), (0, 7, 8, 1)],
  0x1fb80: [(0, 0, 8, 1), (0, 7, 8, 1)],
  0x1fb81: [(0, 0, 8, 1), (0, 2, 8, 1), (0, 4, 8, 1), (0, 7, 8, 1)],
  0x1fb82: [(0, 0, 8, 2)],
  0x1fb83: [(0, 0, 8, 3)],
  0x1fb84: [(0, 0, 8, 5)],
  0x1fb85: [(0, 0, 8, 6)],
  0x1fb86: [(0, 0, 8, 7)],
  0x1fb87: [(6, 0, 2, 8)],
  0x1fb88: [(5, 0, 3, 8)],
  0x1fb89: [(3, 0, 5, 8)],
  0x1fb8a: [(2, 0, 6, 8)],
  0x1fb8b: [(1, 0, 7, 8)],
  0x1fb95: [
    (0, 0, 2, 2),
    (4, 0, 2, 2),
    (2, 2, 2, 2),
    (6, 2, 2, 2),
    (0, 4, 2, 2),
    (4, 4, 2, 2),
    (2, 6, 2, 2),
    (6, 6, 2, 2),
  ],
  0x1fb96: [
    (2, 0, 2, 2),
    (6, 0, 2, 2),
    (0, 2, 2, 2),
    (4, 2, 2, 2),
    (2, 4, 2, 2),
    (6, 4, 2, 2),
    (0, 6, 2, 2),
    (4, 6, 2, 2),
  ],
  0x1fb97: [(0, 2, 8, 2), (0, 6, 8, 2)],
};

/// 框線（boxDrawingDefinitions）：粗細（1 細、3 粗）對應 SVG 路徑（只有 M、L、C，座標是一格的比例）；雙線與圓角的
/// 定義跟著 xp、yp（一格寬的 0.15，yp 換成高的比例）。
final _box = <int, Map<int, Object>>{
  // 一般與粗的單線
  0x2500: {1: 'M0,.5 L1,.5'}, // ─
  0x2501: {3: 'M0,.5 L1,.5'}, // ━
  0x2502: {1: 'M.5,0 L.5,1'}, // │
  0x2503: {3: 'M.5,0 L.5,1'}, // ┃
  0x250c: {1: 'M0.5,1 L.5,.5 L1,.5'}, // ┌
  0x250f: {3: 'M0.5,1 L.5,.5 L1,.5'}, // ┏
  0x2510: {1: 'M0,.5 L.5,.5 L.5,1'}, // ┐
  0x2513: {3: 'M0,.5 L.5,.5 L.5,1'}, // ┓
  0x2514: {1: 'M.5,0 L.5,.5 L1,.5'}, // └
  0x2517: {3: 'M.5,0 L.5,.5 L1,.5'}, // ┗
  0x2518: {1: 'M.5,0 L.5,.5 L0,.5'}, // ┘
  0x251b: {3: 'M.5,0 L.5,.5 L0,.5'}, // ┛
  0x251c: {1: 'M.5,0 L.5,1 M.5,.5 L1,.5'}, // ├
  0x2523: {3: 'M.5,0 L.5,1 M.5,.5 L1,.5'}, // ┣
  0x2524: {1: 'M.5,0 L.5,1 M.5,.5 L0,.5'}, // ┤
  0x252b: {3: 'M.5,0 L.5,1 M.5,.5 L0,.5'}, // ┫
  0x252c: {1: 'M0,.5 L1,.5 M.5,.5 L.5,1'}, // ┬
  0x2533: {3: 'M0,.5 L1,.5 M.5,.5 L.5,1'}, // ┳
  0x2534: {1: 'M0,.5 L1,.5 M.5,.5 L.5,0'}, // ┴
  0x253b: {3: 'M0,.5 L1,.5 M.5,.5 L.5,0'}, // ┻
  0x253c: {1: 'M0,.5 L1,.5 M.5,0 L.5,1'}, // ┼
  0x254b: {3: 'M0,.5 L1,.5 M.5,0 L.5,1'}, // ╋
  0x2574: {1: 'M.5,.5 L0,.5'}, // ╴
  0x2578: {3: 'M.5,.5 L0,.5'}, // ╸
  0x2575: {1: 'M.5,.5 L.5,0'}, // ╵
  0x2579: {3: 'M.5,.5 L.5,0'}, // ╹
  0x2576: {1: 'M.5,.5 L1,.5'}, // ╶
  0x257a: {3: 'M.5,.5 L1,.5'}, // ╺
  0x2577: {1: 'M.5,.5 L.5,1'}, // ╷
  0x257b: {3: 'M.5,.5 L.5,1'}, // ╻
  // 雙線
  0x2550: {1: (xp, yp) => 'M0,${0.5 - yp} L1,${0.5 - yp} M0,${0.5 + yp} L1,${0.5 + yp}'}, // ═
  0x2551: {1: (xp, yp) => 'M${0.5 - xp},0 L${0.5 - xp},1 M${0.5 + xp},0 L${0.5 + xp},1'}, // ║
  0x2552: {1: (xp, yp) => 'M.5,1 L.5,${0.5 - yp} L1,${0.5 - yp} M.5,${0.5 + yp} L1,${0.5 + yp}'}, // ╒
  0x2553: {1: (xp, yp) => 'M${0.5 - xp},1 L${0.5 - xp},.5 L1,.5 M${0.5 + xp},.5 L${0.5 + xp},1'}, // ╓
  0x2554: {
    1: (xp, yp) =>
        'M1,${0.5 - yp} L${0.5 - xp},${0.5 - yp} L${0.5 - xp},1 M1,${0.5 + yp} L${0.5 + xp},${0.5 + yp} L${0.5 + xp},1',
  }, // ╔
  0x2555: {1: (xp, yp) => 'M0,${0.5 - yp} L.5,${0.5 - yp} L.5,1 M0,${0.5 + yp} L.5,${0.5 + yp}'}, // ╕
  0x2556: {1: (xp, yp) => 'M${0.5 + xp},1 L${0.5 + xp},.5 L0,.5 M${0.5 - xp},.5 L${0.5 - xp},1'}, // ╖
  0x2557: {
    1: (xp, yp) =>
        'M0,${0.5 + yp} L${0.5 - xp},${0.5 + yp} L${0.5 - xp},1 M0,${0.5 - yp} L${0.5 + xp},${0.5 - yp} L${0.5 + xp},1',
  }, // ╗
  0x2558: {1: (xp, yp) => 'M.5,0 L.5,${0.5 + yp} L1,${0.5 + yp} M.5,${0.5 - yp} L1,${0.5 - yp}'}, // ╘
  0x2559: {1: (xp, yp) => 'M1,.5 L${0.5 - xp},.5 L${0.5 - xp},0 M${0.5 + xp},.5 L${0.5 + xp},0'}, // ╙
  0x255a: {
    1: (xp, yp) =>
        'M1,${0.5 - yp} L${0.5 + xp},${0.5 - yp} L${0.5 + xp},0 M1,${0.5 + yp} L${0.5 - xp},${0.5 + yp} L${0.5 - xp},0',
  }, // ╚
  0x255b: {1: (xp, yp) => 'M0,${0.5 + yp} L.5,${0.5 + yp} L.5,0 M0,${0.5 - yp} L.5,${0.5 - yp}'}, // ╛
  0x255c: {1: (xp, yp) => 'M0,.5 L${0.5 + xp},.5 L${0.5 + xp},0 M${0.5 - xp},.5 L${0.5 - xp},0'}, // ╜
  0x255d: {
    1: (xp, yp) =>
        'M0,${0.5 - yp} L${0.5 - xp},${0.5 - yp} L${0.5 - xp},0 M0,${0.5 + yp} L${0.5 + xp},${0.5 + yp} L${0.5 + xp},0',
  }, // ╝
  0x255e: {1: (xp, yp) => 'M.5,0 L.5,1 M.5,${0.5 - yp} L1,${0.5 - yp} M.5,${0.5 + yp} L1,${0.5 + yp}'}, // ╞
  0x255f: {1: (xp, yp) => 'M${0.5 - xp},0 L${0.5 - xp},1 M${0.5 + xp},0 L${0.5 + xp},1 M${0.5 + xp},.5 L1,.5'}, // ╟
  0x2560: {
    1: (xp, yp) =>
        'M${0.5 - xp},0 L${0.5 - xp},1 M1,${0.5 + yp} L${0.5 + xp},${0.5 + yp} L${0.5 + xp},1 M1,${0.5 - yp} L${0.5 + xp},${0.5 - yp} L${0.5 + xp},0',
  }, // ╠
  0x2561: {1: (xp, yp) => 'M.5,0 L.5,1 M0,${0.5 - yp} L.5,${0.5 - yp} M0,${0.5 + yp} L.5,${0.5 + yp}'}, // ╡
  0x2562: {1: (xp, yp) => 'M0,.5 L${0.5 - xp},.5 M${0.5 - xp},0 L${0.5 - xp},1 M${0.5 + xp},0 L${0.5 + xp},1'}, // ╢
  0x2563: {
    1: (xp, yp) =>
        'M${0.5 + xp},0 L${0.5 + xp},1 M0,${0.5 + yp} L${0.5 - xp},${0.5 + yp} L${0.5 - xp},1 M0,${0.5 - yp} L${0.5 - xp},${0.5 - yp} L${0.5 - xp},0',
  }, // ╣
  0x2564: {1: (xp, yp) => 'M0,${0.5 - yp} L1,${0.5 - yp} M0,${0.5 + yp} L1,${0.5 + yp} M.5,${0.5 + yp} L.5,1'}, // ╤
  0x2565: {1: (xp, yp) => 'M0,.5 L1,.5 M${0.5 - xp},.5 L${0.5 - xp},1 M${0.5 + xp},.5 L${0.5 + xp},1'}, // ╥
  0x2566: {
    1: (xp, yp) =>
        'M0,${0.5 - yp} L1,${0.5 - yp} M0,${0.5 + yp} L${0.5 - xp},${0.5 + yp} L${0.5 - xp},1 M1,${0.5 + yp} L${0.5 + xp},${0.5 + yp} L${0.5 + xp},1',
  }, // ╦
  0x2567: {1: (xp, yp) => 'M.5,0 L.5,${0.5 - yp} M0,${0.5 - yp} L1,${0.5 - yp} M0,${0.5 + yp} L1,${0.5 + yp}'}, // ╧
  0x2568: {1: (xp, yp) => 'M0,.5 L1,.5 M${0.5 - xp},.5 L${0.5 - xp},0 M${0.5 + xp},.5 L${0.5 + xp},0'}, // ╨
  0x2569: {
    1: (xp, yp) =>
        'M0,${0.5 + yp} L1,${0.5 + yp} M0,${0.5 - yp} L${0.5 - xp},${0.5 - yp} L${0.5 - xp},0 M1,${0.5 - yp} L${0.5 + xp},${0.5 - yp} L${0.5 + xp},0',
  }, // ╩
  0x256a: {1: (xp, yp) => 'M.5,0 L.5,1 M0,${0.5 - yp} L1,${0.5 - yp} M0,${0.5 + yp} L1,${0.5 + yp}'}, // ╪
  0x256b: {1: (xp, yp) => 'M0,.5 L1,.5 M${0.5 - xp},0 L${0.5 - xp},1 M${0.5 + xp},0 L${0.5 + xp},1'}, // ╫
  0x256c: {
    1: (xp, yp) =>
        'M0,${0.5 + yp} L${0.5 - xp},${0.5 + yp} L${0.5 - xp},1 M1,${0.5 + yp} L${0.5 + xp},${0.5 + yp} L${0.5 + xp},1 M0,${0.5 - yp} L${0.5 - xp},${0.5 - yp} L${0.5 - xp},0 M1,${0.5 - yp} L${0.5 + xp},${0.5 - yp} L${0.5 + xp},0',
  }, // ╬
  // 斜線
  0x2571: {1: 'M1,0 L0,1'}, // ╱
  0x2572: {1: 'M0,0 L1,1'}, // ╲
  0x2573: {1: 'M1,0 L0,1 M0,0 L1,1'}, // ╳
  // 粗細混合
  0x257c: {1: 'M.5,.5 L0,.5', 3: 'M.5,.5 L1,.5'}, // ╼
  0x257d: {1: 'M.5,.5 L.5,0', 3: 'M.5,.5 L.5,1'}, // ╽
  0x257e: {1: 'M.5,.5 L1,.5', 3: 'M.5,.5 L0,.5'}, // ╾
  0x257f: {1: 'M.5,.5 L.5,1', 3: 'M.5,.5 L.5,0'}, // ╿
  0x250d: {1: 'M.5,.5 L.5,1', 3: 'M.5,.5 L1,.5'}, // ┍
  0x250e: {1: 'M.5,.5 L1,.5', 3: 'M.5,.5 L.5,1'}, // ┎
  0x2511: {1: 'M.5,.5 L.5,1', 3: 'M.5,.5 L0,.5'}, // ┑
  0x2512: {1: 'M.5,.5 L0,.5', 3: 'M.5,.5 L.5,1'}, // ┒
  0x2515: {1: 'M.5,.5 L.5,0', 3: 'M.5,.5 L1,.5'}, // ┕
  0x2516: {1: 'M.5,.5 L1,.5', 3: 'M.5,.5 L.5,0'}, // ┖
  0x2519: {1: 'M.5,.5 L.5,0', 3: 'M.5,.5 L0,.5'}, // ┙
  0x251a: {1: 'M.5,.5 L0,.5', 3: 'M.5,.5 L.5,0'}, // ┚
  0x251d: {1: 'M.5,0 L.5,1', 3: 'M.5,.5 L1,.5'}, // ┝
  0x251e: {1: 'M0.5,1 L.5,.5 L1,.5', 3: 'M.5,.5 L.5,0'}, // ┞
  0x251f: {1: 'M.5,0 L.5,.5 L1,.5', 3: 'M.5,.5 L.5,1'}, // ┟
  0x2520: {1: 'M.5,.5 L1,.5', 3: 'M.5,0 L.5,1'}, // ┠
  0x2521: {1: 'M.5,.5 L.5,1', 3: 'M.5,0 L.5,.5 L1,.5'}, // ┡
  0x2522: {1: 'M.5,.5 L.5,0', 3: 'M0.5,1 L.5,.5 L1,.5'}, // ┢
  0x2525: {1: 'M.5,0 L.5,1', 3: 'M.5,.5 L0,.5'}, // ┥
  0x2526: {1: 'M0,.5 L.5,.5 L.5,1', 3: 'M.5,.5 L.5,0'}, // ┦
  0x2527: {1: 'M.5,0 L.5,.5 L0,.5', 3: 'M.5,.5 L.5,1'}, // ┧
  0x2528: {1: 'M.5,.5 L0,.5', 3: 'M.5,0 L.5,1'}, // ┨
  0x2529: {1: 'M.5,.5 L.5,1', 3: 'M.5,0 L.5,.5 L0,.5'}, // ┩
  0x252a: {1: 'M.5,.5 L.5,0', 3: 'M0,.5 L.5,.5 L.5,1'}, // ┪
  0x252d: {1: 'M0.5,1 L.5,.5 L1,.5', 3: 'M.5,.5 L0,.5'}, // ┭
  0x252e: {1: 'M0,.5 L.5,.5 L.5,1', 3: 'M.5,.5 L1,.5'}, // ┮
  0x252f: {1: 'M.5,.5 L.5,1', 3: 'M0,.5 L1,.5'}, // ┯
  0x2530: {1: 'M0,.5 L1,.5', 3: 'M.5,.5 L.5,1'}, // ┰
  0x2531: {1: 'M.5,.5 L1,.5', 3: 'M0,.5 L.5,.5 L.5,1'}, // ┱
  0x2532: {1: 'M.5,.5 L0,.5', 3: 'M0.5,1 L.5,.5 L1,.5'}, // ┲
  0x2535: {1: 'M.5,0 L.5,.5 L1,.5', 3: 'M.5,.5 L0,.5'}, // ┵
  0x2536: {1: 'M.5,0 L.5,.5 L0,.5', 3: 'M.5,.5 L1,.5'}, // ┶
  0x2537: {1: 'M.5,.5 L.5,0', 3: 'M0,.5 L1,.5'}, // ┷
  0x2538: {1: 'M0,.5 L1,.5', 3: 'M.5,.5 L.5,0'}, // ┸
  0x2539: {1: 'M.5,.5 L1,.5', 3: 'M.5,0 L.5,.5 L0,.5'}, // ┹
  0x253a: {1: 'M.5,.5 L0,.5', 3: 'M.5,0 L.5,.5 L1,.5'}, // ┺
  0x253d: {1: 'M.5,0 L.5,1 M.5,.5 L1,.5', 3: 'M.5,.5 L0,.5'}, // ┽
  0x253e: {1: 'M.5,0 L.5,1 M.5,.5 L0,.5', 3: 'M.5,.5 L1,.5'}, // ┾
  0x253f: {1: 'M.5,0 L.5,1', 3: 'M0,.5 L1,.5'}, // ┿
  0x2540: {1: 'M0,.5 L1,.5 M.5,.5 L.5,1', 3: 'M.5,.5 L.5,0'}, // ╀
  0x2541: {1: 'M.5,.5 L.5,0 M0,.5 L1,.5', 3: 'M.5,.5 L.5,1'}, // ╁
  0x2542: {1: 'M0,.5 L1,.5', 3: 'M.5,0 L.5,1'}, // ╂
  0x2543: {1: 'M0.5,1 L.5,.5 L1,.5', 3: 'M.5,0 L.5,.5 L0,.5'}, // ╃
  0x2544: {1: 'M0,.5 L.5,.5 L.5,1', 3: 'M.5,0 L.5,.5 L1,.5'}, // ╄
  0x2545: {1: 'M.5,0 L.5,.5 L1,.5', 3: 'M0,.5 L.5,.5 L.5,1'}, // ╅
  0x2546: {1: 'M.5,0 L.5,.5 L0,.5', 3: 'M0.5,1 L.5,.5 L1,.5'}, // ╆
  0x2547: {1: 'M.5,.5 L.5,1', 3: 'M.5,.5 L.5,0 M0,.5 L1,.5'}, // ╇
  0x2548: {1: 'M.5,.5 L.5,0', 3: 'M0,.5 L1,.5 M.5,.5 L.5,1'}, // ╈
  0x2549: {1: 'M.5,.5 L1,.5', 3: 'M.5,0 L.5,1 M.5,.5 L0,.5'}, // ╉
  0x254a: {1: 'M.5,.5 L0,.5', 3: 'M.5,0 L.5,1 M.5,.5 L1,.5'}, // ╊
  // 虛線
  0x254c: {1: 'M.1,.5 L.4,.5 M.6,.5 L.9,.5'}, // ╌
  0x254d: {3: 'M.1,.5 L.4,.5 M.6,.5 L.9,.5'}, // ╍
  0x2504: {1: 'M.0667,.5 L.2667,.5 M.4,.5 L.6,.5 M.7333,.5 L.9333,.5'}, // ┄
  0x2505: {3: 'M.0667,.5 L.2667,.5 M.4,.5 L.6,.5 M.7333,.5 L.9333,.5'}, // ┅
  0x2508: {1: 'M.05,.5 L.2,.5 M.3,.5 L.45,.5 M.55,.5 L.7,.5 M.8,.5 L.95,.5'}, // ┈
  0x2509: {3: 'M.05,.5 L.2,.5 M.3,.5 L.45,.5 M.55,.5 L.7,.5 M.8,.5 L.95,.5'}, // ┉
  0x254e: {1: 'M.5,.1 L.5,.4 M.5,.6 L.5,.9'}, // ╎
  0x254f: {3: 'M.5,.1 L.5,.4 M.5,.6 L.5,.9'}, // ╏
  0x2506: {1: 'M.5,.0667 L.5,.2667 M.5,.4 L.5,.6 M.5,.7333 L.5,.9333'}, // ┆
  0x2507: {3: 'M.5,.0667 L.5,.2667 M.5,.4 L.5,.6 M.5,.7333 L.5,.9333'}, // ┇
  0x250a: {1: 'M.5,.05 L.5,.2 M.5,.3 L.5,.45 L.5,.55 M.5,.7 L.5,.95'}, // ┊
  0x250b: {3: 'M.5,.05 L.5,.2 M.5,.3 L.5,.45 L.5,.55 M.5,.7 L.5,.95'}, // ┋
  // 圓角
  0x256d: {1: (xp, yp) => 'M.5,1 L.5,${0.5 + (yp / 0.15 * 0.5)} C.5,${0.5 + (yp / 0.15 * 0.5)},.5,.5,1,.5'}, // ╭
  0x256e: {1: (xp, yp) => 'M.5,1 L.5,${0.5 + (yp / 0.15 * 0.5)} C.5,${0.5 + (yp / 0.15 * 0.5)},.5,.5,0,.5'}, // ╮
  0x256f: {1: (xp, yp) => 'M.5,0 L.5,${0.5 - (yp / 0.15 * 0.5)} C.5,${0.5 - (yp / 0.15 * 0.5)},.5,.5,0,.5'}, // ╯
  0x2570: {1: (xp, yp) => 'M.5,0 L.5,${0.5 - (yp / 0.15 * 0.5)} C.5,${0.5 - (yp / 0.15 * 0.5)},.5,.5,1,.5'}, // ╰
};
