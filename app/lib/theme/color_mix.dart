// CSS 的 color-mix()：網頁端的樣式大多用 `color-mix(in oklch, a p%, b)`（少數用 oklab），照 CSS Color 4 的算法
// 在同一個色彩空間裡混，結果才跟網頁端量到的一樣。例如審批卡片的框是 warning 45% 混 border：在 oklch 裡色相走
// 較短的那一段弧，橘色到帶一點藍的灰之間經過紅紫，量到的是淡粉紅（#f0b3ce），在 sRGB 裡混會是灰橘色。
// - 不透明度先乘進各分量（premultiplied），混完再除回來；完全透明的顏色（transparent）不影響色相與明度。
// - oklch 的色相照 Chromium 行為：照 oklch 寫的（[OklchColor]：設計變數與
//   主題包照 oklch 寫的）照寫的色相算，彩度是 0 也算（`oklch(1 0 0)` 的色相是 0）；其他的換到 oklch 時彩度太低的色相不算數，
//   用另一個顏色的（主題包的 [ThemeColor] 照 0.02，程式裡的一般 Color 幾乎是 0）。兩個都有時走較短的那一段弧（shorter）。
// - 混出來超出 sRGB 的照各分量截斷。
import 'dart:math' as math;

import 'package:flutter/painting.dart';

/// 混色的空間。
enum MixSpace { oklch, oklab, srgb }

/// 主題包解出來、不是照 oklch 寫的顏色（#rrggbb、rgb()、在 sRGB 裡混出來的…；lib/theme/theme_look.dart 產生）：在 oklch 裡
/// 混色時，Chromium 把它換到 oklch，彩度不到 0.02 的色相不算數（照另一個顏色的色相）；照 oklch 寫的是 [OklchColor]。
class ThemeColor extends Color {
  ThemeColor(Color color) : super.from(alpha: color.a, red: color.r, green: color.g, blue: color.b);

  // 跟同樣數值的一般 Color 算相等（主題的顏色會拿來跟官方的比）。
  @override
  bool operator ==(Object other) =>
      other is Color && other.a == a && other.r == r && other.g == g && other.b == b && other.colorSpace == colorSpace;

  @override
  int get hashCode => Object.hash(a, r, g, b, colorSpace);
}

/// 照 oklch() 寫的顏色（Chromium 算出來的值是 oklch 的）：官方的設計變數（lib/theme/tokens.dart，由 app/tool/spec/tokens.mjs
/// 照 Chromium 的計算值產生，`color-mix(in oklch, …)` 混出來的也是）、主題包照 oklch 寫的（lib/theme/theme_look.dart）。
/// 畫的時候照 sRGB 的值（量到的、換算的）；在 oklch 裡混色時照寫的 L、C、H 算，色相照寫的，彩度是 0 也算數：Chromium 這樣做
/// （淺色 `color-mix(in oklch, var(--brand) 12%, var(--bg))` 的 --bg 是 `oklch(1 0 0)`，色相 0 一樣參與，
/// 混出偏粉紅的 #fae7ef；從 sRGB 換回去的白色沒有色相，照 --brand 的色相會混成淡紫 #e9ebfd）。彩度很低的（--border 的 0.003）
/// 從 8 位元的 sRGB 換回去色相也不準，照寫的才跟 Chromium 一樣。
class OklchColor extends Color {
  const OklchColor(super.value, this.lightness, this.chroma, this.hue);

  OklchColor.from(Color color, this.lightness, this.chroma, this.hue)
    : super.from(alpha: color.a, red: color.r, green: color.g, blue: color.b);

  /// L（0–1）。
  final double lightness;

  /// C（彩度，不會是負的）。
  final double chroma;

  /// H（度）；null 是 `none`（兩個都沒有色相的混出來的）。
  final double? hue;

  // 跟同樣數值的一般 Color 算相等（跟 [ThemeColor] 一樣：一般的 Color 在左邊時不相等，測試比顏色用 toARGB32()）。
  @override
  bool operator ==(Object other) =>
      other is Color && other.a == a && other.r == r && other.g == g && other.b == b && other.colorSpace == colorSpace;

  @override
  int get hashCode => Object.hash(a, r, g, b, colorSpace);
}

/// 換到 oklch 時，彩度低於這個值的色相不算數：主題包不是照 oklch 寫的顏色照 Chromium 的 0.02，其他的照原本的（幾乎是 0）。
double _achromaticOf(Color color) => color is ThemeColor ? 0.02 : _achromatic;

/// 一個顏色在 oklch 裡的 L、C、H（H 是 null 時不算數）：照 oklch 寫的照寫的；其他的從 sRGB 換過去，彩度太低、完全透明的色相
/// 不算數。
({double l, double c, double? h}) _oklchOf(Color color) {
  if (color is OklchColor) return (l: color.lightness, c: color.chroma, h: color.hue);
  final lab = _oklab(color);
  final chroma = math.sqrt(lab.a * lab.a + lab.b * lab.b);
  final powerless = chroma < _achromaticOf(color) || color.a == 0;
  return (l: lab.l, c: chroma, h: powerless ? null : math.atan2(lab.b, lab.a) * 180 / math.pi);
}

/// `color-mix(in <space>, a share, b)`：a 佔 `share`（0–1），b 佔其餘。
Color colorMix(Color a, double share, Color b, {MixSpace space = MixSpace.oklch}) {
  final wa = share.clamp(0.0, 1.0);
  final wb = 1 - wa;
  final alpha = a.a * wa + b.a * wb;
  if (alpha <= 0) return const Color(0x00000000);
  if (space == MixSpace.srgb) {
    double channel(double x, double y) => (x * a.a * wa + y * b.a * wb) / alpha;
    return Color.from(alpha: alpha, red: channel(a.r, b.r), green: channel(a.g, b.g), blue: channel(a.b, b.b));
  }
  double premix(double x, double y) => (x * a.a * wa + y * b.a * wb) / alpha;
  if (space == MixSpace.oklab) {
    final la = _oklab(a);
    final lb = _oklab(b);
    return _fromOklab(premix(la.l, lb.l), premix(la.a, lb.a), premix(la.b, lb.b), alpha);
  }
  // oklch：明度、彩度先乘進不透明度再混；色相不乘（CSS Color 4：色相不做 premultiply）。不算數的色相照另一個顏色的。
  final pa = _oklchOf(a);
  final pb = _oklchOf(b);
  var ha = (pa.h ?? pb.h ?? 0) % 360;
  var hb = (pb.h ?? pa.h ?? 0) % 360;
  if (ha < 0) ha += 360;
  if (hb < 0) hb += 360;
  // 較短的那一段弧。
  if (hb - ha > 180) {
    ha += 360;
  } else if (hb - ha < -180) {
    hb += 360;
  }
  final h = (ha * wa + hb * wb) * math.pi / 180;
  final c = premix(pa.c, pb.c);
  return _fromOklab(premix(pa.l, pb.l), c * math.cos(h), c * math.sin(h), alpha);
}

/// 彩度小於這個值算無彩色（色相不算數）。
const _achromatic = 1e-6;

double _linear(double c) => c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

double _gamma(double c) => c <= 0.0031308 ? 12.92 * c : 1.055 * math.pow(c, 1 / 2.4) - 0.055;

double _cbrt(double x) => x < 0 ? -math.pow(-x, 1 / 3).toDouble() : math.pow(x, 1 / 3).toDouble();

({double l, double a, double b}) _oklab(Color color) {
  final r = _linear(color.r);
  final g = _linear(color.g);
  final b = _linear(color.b);
  final l = _cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  final m = _cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  final s = _cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  return (
    l: 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
    a: 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
    b: 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
  );
}

/// CSS 的 `oklch(L C H / alpha)`：L 是 0–1、C 是彩度、H 是色相（度）；超出 sRGB 的照各分量截斷（主題預覽讀主題變數用）。
Color oklchColor(double lightness, double chroma, double hue, [double alpha = 1]) {
  final h = hue * math.pi / 180;
  return _fromOklab(lightness, chroma * math.cos(h), chroma * math.sin(h), alpha);
}

Color _fromOklab(double lightness, double a, double b, double alpha) {
  final l = math.pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3).toDouble();
  final m = math.pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3).toDouble();
  final s = math.pow(lightness - 0.0894841775 * a - 1.2914855480 * b, 3).toDouble();
  double channel(double x) => _gamma(x).clamp(0.0, 1.0);
  return Color.from(
    alpha: alpha.clamp(0.0, 1.0),
    red: channel(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
    green: channel(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
    blue: channel(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s),
  );
}
