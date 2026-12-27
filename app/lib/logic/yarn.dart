// 紗與染色（純邏輯，不碰畫面）：團隊的布與對話裡的織帶都用這一份。
//
// 一塊布只是一格一格的交點，每一格記三件事：誰在上（緯線或經線）、兩條紗各是什麼顏色、那條紗往前往後還浮幾格。
// 紗的圓度、捻度與光影由 `shaders/yarn.frag` 逐點計算。
import 'dart:math' as math;
import 'dart:typed_data';

import 'member_color.dart';

/// 織好的格子。
class YarnCells {
  YarnCells(this.width, this.height, this.dyes)
    : _up = Uint8List(width * height),
      _weft = Uint32List(width * height),
      _warp = Uint32List(width * height),
      _band = Uint8List(height);

  final int width;
  final int height;
  final WeaveDyes dyes;
  final Uint8List _up;
  final Uint32List _weft;
  final Uint32List _warp;
  final Uint8List _band;

  /// 原處展開時插進來的一段：在第幾條緯線結束、共幾條。之後的雜訊照插入前的位置取，展開時布不會閃動。
  ({int end, int rows})? insert;

  bool weftUpAt(int x, int y) => _up[y * width + x] == 1;
  int colorAt(int x, int y) => weftUpAt(x, y) ? _weft[y * width + x] : _warp[y * width + x];

  /// 織一個交點；[weft]、[warp] 沒給的保留原來的顏色。超出範圍的忽略。
  void set(int x, int y, bool up, {int? weft, int? warp}) {
    if (x < 0 || y < 0 || x >= width || y >= height) return;
    final k = y * width + x;
    _up[k] = up ? 1 : 0;
    if (weft != null) _weft[k] = weft;
    if (warp != null) _warp[k] = warp;
  }

  /// 第 [y] 條起共 [rows] 條是橫貫整塊布的花邊：只看某一束或某一項時整條一起褪色，不會中間留下一截。
  void band(int y, int rows) {
    for (var r = math.max(0, y); r < math.min(height, y + rows); r++) {
      _band[r] = 1;
    }
  }

  bool bandAt(int y) => _band[y] == 1;

  /// 把第 [from] 到 [to] 條緯線（不含）排成著色器讀的格子圖：左中右三欄分別是緯色、經色、浮沉。全部不透明，免得預乘改掉顏色。
  Uint8List cells(int from, int to) {
    final out = Uint8List(width * 3 * (to - from) * 4);
    final stride = width * 3 * 4;
    for (var y = from; y < to; y++) {
      for (var x = 0; x < width; x++) {
        final k = y * width + x, i = (y - from) * stride + x * 4;
        _rgba(out, i, _weft[k]);
        _rgba(out, i + width * 4, _warp[k]);
        final j = i + width * 8;
        // 誰在上面；花邊往中間靠一點，著色器照它認出來
        out[j] = _up[k] == 1 ? (_band[y] == 1 ? 200 : 255) : (_band[y] == 1 ? 55 : 0);
        out[j + 1] = _run(x, y, -1) * 60;
        out[j + 2] = _run(x, y, 1) * 60;
        out[j + 3] = 255;
      }
    }
    return out;
  }

  static void _rgba(Uint8List out, int i, int rgb) {
    out[i] = rgb >> 16;
    out[i + 1] = (rgb >> 8) & 0xFF;
    out[i + 2] = rgb & 0xFF;
    out[i + 3] = 255;
  }

  /// 同一條紗從這一格往 [step] 的方向還浮在上面幾格（最多 4）。
  int _run(int x, int y, int step) {
    final k = y * width + x, up = _up[k];
    final color = up == 1 ? _weft[k] : _warp[k];
    var n = 0;
    while (n < 4) {
      final px = up == 1 ? x + step * (n + 1) : x, py = up == 1 ? y : y + step * (n + 1);
      if (px < 0 || py < 0 || px >= width || py >= height) break;
      final j = py * width + px;
      if (_up[j] != up || !_near(up == 1 ? _weft[j] : _warp[j], color)) break;
      n++;
    }
    return n;
  }

  static bool _near(int a, int b) =>
      a == b ||
      (((a >> 16) & 0xFF) - ((b >> 16) & 0xFF)).abs() +
              (((a >> 8) & 0xFF) - ((b >> 8) & 0xFF)).abs() +
              ((a & 0xFF) - (b & 0xFF)).abs() <
          10;
}

/// 一塊布的染色：底布與布邊跟著主題，成員色固定。
class WeaveDyes {
  /// [small] 是只有幾條緯線的小塊（織帶）：深色時底布要亮一些，才看得出是一塊布。
  WeaveDyes({required this.dark, required this.brand, this.small = false}) {
    linenA = weaveRgb(dark ? (small ? 0x3A415E : 0x2B3148) : 0xEBE4D6);
    linenB = weaveRgb(dark ? (small ? 0x485072 : 0x333A54) : 0xF6F1E7);
    white = weaveRgb(dark ? 0xF4EFE2 : 0xFFFDF8);
    red = weaveRgb(dark ? 0xF0525F : 0xC8202F);
    final b = thread = dye(weaveRgb(brand));
    selvage = dark ? mixWeaveRgb(b, weaveRgb(0x343668), 0.62) : mixWeaveRgb(b, weaveRgb(0x1C1A3C), 0.42);
    member = [for (final c in dark ? memberPaletteDark : memberPaletteLight) dye(weaveRgb(c.toARGB32() & 0xFFFFFF))];
  }

  final bool dark;
  final int brand;
  final bool small;
  late final WeaveRgb linenA;
  late final WeaveRgb linenB;
  late final WeaveRgb white;
  late final WeaveRgb red;

  /// 布邊與派工線：主題的品牌色染深。
  late final WeaveRgb selvage;

  /// 品牌色的紗：織帶的邊。
  late final WeaveRgb thread;

  /// 八位成員的紗。
  late final List<WeaveRgb> member;

  /// 成員的紗；已離開的成員（null）是沒有染過的羊毛色。
  WeaveRgb memberYarn(int? index) =>
      index == null ? weaveRgb(dark ? 0x8E8A84 : 0xA79F92) : member[normalizeMemberColorIndex(index)];

  /// 染：螢幕色壓低彩度、往紗的本色靠一點，看起來是染上去的，不是發光的。
  WeaveRgb dye(WeaveRgb c) {
    final l = 0.3 * c.r + 0.59 * c.g + 0.11 * c.b, grey = WeaveRgb(l, l, l);
    return dark
        ? mixWeaveRgb(mixWeaveRgb(c, grey, 0.24), const WeaveRgb(255, 232, 200), 0.12)
        : mixWeaveRgb(mixWeaveRgb(c, grey, 0.30), const WeaveRgb(74, 58, 44), 0.12);
  }

  @override
  bool operator ==(Object other) =>
      other is WeaveDyes && other.dark == dark && other.brand == brand && other.small == small;

  @override
  int get hashCode => Object.hash(dark, brand, small);
}

/// 0–255 的顏色（混色過程保留小數）。
class WeaveRgb {
  const WeaveRgb(this.r, this.g, this.b);

  final double r;
  final double g;
  final double b;

  int get packed => (_byte(r) << 16) | (_byte(g) << 8) | _byte(b);

  static int _byte(double v) => v.round().clamp(0, 255);
}

/// 0xRRGGBB 轉成 [WeaveRgb]。
WeaveRgb weaveRgb(int rgb) =>
    WeaveRgb(((rgb >> 16) & 0xFF).toDouble(), ((rgb >> 8) & 0xFF).toDouble(), (rgb & 0xFF).toDouble());

/// 兩色相混：[t] 是 [b] 佔的比例。
WeaveRgb mixWeaveRgb(WeaveRgb a, WeaveRgb b, double t) =>
    WeaveRgb(a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t);

/// 可重現的雜訊（0–1）。
double weaveNoise(num x, [num y = 0, num z = 0]) {
  final n = math.sin(x * 127.1 + y * 311.7 + z * 74.7) * 43758.5453;
  return n - n.floorToDouble();
}

/// 八種織法，跟八個成員色一一對應：分不清顏色時，從紋理也認得出是誰。傳回 true 表示緯線（染色的那條）在上。
bool weftUp(int pattern, int x, int y) {
  switch (pattern) {
    case 0: // 右斜紋
      return (x + y) % 4 < 3;
    case 1: // 人字紋
      final p = x % 12;
      return ((p < 6 ? p : 11 - p) - y) % 4 < 3;
    case 2: // 菱紋
      final a = (x % 8 - 4).abs() + (y % 8 - 4).abs();
      return a != 3 && a != 7;
    case 3: // 方平紋
      return (x % 4 < 2) == (y % 4 < 2) || (x + y).isEven;
    case 4: // 左斜紋
      return (x - y) % 4 < 3;
    case 5: // 山形紋
      final p = y % 12;
      return ((p < 6 ? p : 11 - p) + x) % 4 < 3;
    case 6: // 緞紋
      return (x + 2 * y) % 5 != 0;
    default: // 千鳥
      final p = (x + (y % 8 < 4 ? 0 : 4)) % 8;
      return p < 4 ? (x + y).isEven || p != 1 : (x + y) % 4 < 3;
  }
}
