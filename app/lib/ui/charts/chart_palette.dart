// 圖表的資料色：類別色 3 色照「主題 ID＋深淺」查表，
// 單一色相色階 4 階在頁面上照同一條規則推導（第三方主題也照它算），「其他」與進度條軌道照
// 主題的中性色。狀態色（成功、琥珀、危險）與品牌色不在這裡：照主題現有的 token，只表示狀態與可操作的元素。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../theme/theme.dart';
import '../controls.dart' show mix;

/// 一個主題變體的圖表色：[categorical] 3 色（依序給實體，顏色跟著實體走）、[ramp] 4 階（越多越強）、[other]（取消、合計、
/// 灰線）、[track]（進度條軌道）。
@immutable
class ChartPalette {
  const ChartPalette({required this.categorical, required this.ramp, required this.other, required this.track});

  final List<Color> categorical;
  final List<Color> ramp;
  final Color other;
  final Color track;

  /// 第 [index] 個實體的類別色（超過 3 個時不另生色相：呼叫的一方改並排小圖或「其他」）。
  Color category(int index) => categorical[index.clamp(0, categorical.length - 1)];
}

/// 一個變體的查表資料：類別色 3 色與類別色第 1 色的 OKLCH 色相、彩度（色階照它推導）。
typedef PaletteSeed = ({List<int> categorical, double hue, double chroma});

/// 第 5.3 節的表（主題 ID → 深淺 → 色值）。主題 ID 照 `ThemeLook.id`；官方的「经典」沒有主題包，是 `default`。
const Map<String, Map<bool, PaletteSeed>> chartPaletteTable = {
  'default': {
    false: (categorical: [0xff074aa5, 0xffd364db, 0xff309d8b], hue: 259, chroma: 0.16),
    true: (categorical: [0xff0260d9, 0xff964267, 0xff309d8b], hue: 259, chroma: 0.20),
  },
  'apple-style': {
    false: (categorical: [0xff234e90, 0xffd061d7, 0xff309d8b], hue: 259, chroma: 0.12),
    true: (categorical: [0xff0260d9, 0xffa4406d, 0xff3ca694], hue: 259, chroma: 0.20),
  },
  'claude': {
    false: (categorical: [0xffb25435, 0xff406f9e, 0xff607a4e], hue: 38, chroma: 0.13),
    true: (categorical: [0xffd97757, 0xff6a9bcc, 0xff718c5f], hue: 38, chroma: 0.13),
  },
  'harness': {
    false: (categorical: [0xff074aa5, 0xffd364db, 0xff309d8b], hue: 259, chroma: 0.16),
    true: (categorical: [0xff0260d9, 0xff964267, 0xff309d8b], hue: 259, chroma: 0.20),
  },
  'kinetic-constructivism': {
    false: (categorical: [0xff0353bd, 0xff802e53, 0xff018d87], hue: 259, chroma: 0.18),
    true: (categorical: [0xff0863dc, 0xffa342aa, 0xff1b9690], hue: 259, chroma: 0.20),
  },
  'liquid-glass': {
    false: (categorical: [0xff074aa5, 0xffc95ad1, 0xff289785], hue: 259, chroma: 0.16),
    true: (categorical: [0xff0260d9, 0xff9d486c, 0xff38a391], hue: 259, chroma: 0.20),
  },
  'notion-style': {
    false: (categorical: [0xff0b4da8, 0xff910080, 0xff2a9cae], hue: 259, chroma: 0.16),
    true: (categorical: [0xff0f67e0, 0xff9b5472, 0xff3fa3c0], hue: 259, chroma: 0.20),
  },
  'stripe-style': {
    false: (categorical: [0xff0e5492, 0xffd364db, 0xff34a08e], hue: 251, chroma: 0.12),
    true: (categorical: [0xff146ae3, 0xffc26cc7, 0xff289785], hue: 259, chroma: 0.20),
  },
};

/// 這個主題變體的查表資料；第三方主題（表裡沒有）照經典同一深淺的那一組（5.3「執行時」）。
PaletteSeed chartPaletteSeed(String? themeId, {required bool dark}) =>
    chartPaletteTable[themeId ?? 'default']?[dark] ?? chartPaletteTable['default']![dark]!;

/// 現在主題的圖表色（`TapTheme.look` 沒有時是官方的「经典」）。圖表畫在 BentoCard 上，色階照 `c.surface` 推導。
ChartPalette chartPalette(BuildContext context) {
  final theme = TapTheme.of(context);
  final c = theme.colors;
  final seed = chartPaletteSeed(theme.look?.id, dark: theme.dark);
  final ramp = chartRamp(hue: seed.hue, chroma: seed.chroma, surface: c.surface, dark: theme.dark);
  return ChartPalette(
    categorical: [for (final value in seed.categorical) Color(value)],
    ramp: ramp,
    other: c.mutedFg,
    // 進度條軌道：第 3 階與底色混合（淺色 14%、深色 24%），跟著主題的底色走。
    track: mix(ramp[2], theme.dark ? 0.24 : 0.14, c.surface),
  );
}

/// 5.4 的色階推導（與附錄 B `derive.mjs` 同一條規則）：色相照類別色第 1 色；淺色第 1 階取對底色 ≥ 2.05:1 的最亮一階
/// （L 從 0.90 往下、C ≤ 0.10），深色取最暗一階（L 從 0.25 往上、C ≤ 0.12）；之後每階 L 差 0.11（深色越多越亮）；
/// 超出色域時 C 往下降。整組找不到時改用較低的起始彩度再找一次。
List<Color> chartRamp({required double hue, required double chroma, required Color surface, required bool dark}) {
  for (final start in [chroma, 0.14, 0.12, 0.10, 0.08]) {
    double? first;
    if (!dark) {
      for (var step = 0; 0.90 - step * 0.005 >= 0.5 - 1e-9; step++) {
        final l = 0.90 - step * 0.005;
        final color = oklchColor(l, math.min(start, 0.10), hue);
        if (color != null && contrastRatio(color, surface) >= 2.05) {
          first = l;
          break;
        }
      }
    } else {
      for (var step = 0; 0.25 + step * 0.005 <= 0.7 + 1e-9; step++) {
        final l = 0.25 + step * 0.005;
        final color = oklchColor(l, math.min(start, 0.12), hue);
        if (color != null && contrastRatio(color, surface) >= 2.05) {
          first = l;
          break;
        }
      }
    }
    if (first == null) continue;
    final out = <Color>[];
    for (var k = 0; k < 4; k++) {
      final l = dark ? first + 0.11 * k : first - 0.11 * k;
      Color? found;
      for (var step = 0; start - step * 0.01 >= 0.04 - 1e-9; step++) {
        final c = start - step * 0.01;
        found = oklchColor(l, k == 0 ? math.min(c, dark ? 0.12 : 0.10) : c, hue);
        if (found != null) break;
      }
      if (found == null) break;
      out.add(found);
    }
    if (out.length == 4) return out;
  }
  // 不會走到這裡（每個主題底色都找得到）；保底給經典淺色的那一組。
  return const [Color(0xff8ab3f1), Color(0xff4f8def), Color(0xff2e6bca), Color(0xff074aa5)];
}

/// OKLCH 轉 sRGB（與附錄 B 的 `toHex` 相同，含色域檢查與四捨五入到 8 位元）；超出色域時是 null。
Color? oklchColor(double l, double c, double hue) {
  final a = c * math.cos(hue * math.pi / 180);
  final b = c * math.sin(hue * math.pi / 180);
  final l1 = l + 0.3963377774 * a + 0.2158037573 * b;
  final m1 = l - 0.1055613458 * a - 0.0638541728 * b;
  final s1 = l - 0.0894841775 * a - 1.2914855480 * b;
  final lc = l1 * l1 * l1;
  final mc = m1 * m1 * m1;
  final sc = s1 * s1 * s1;
  final lin = [
    4.0767416621 * lc - 3.3077115913 * mc + 0.2309699292 * sc,
    -1.2684380046 * lc + 2.6097574011 * mc - 0.3413193965 * sc,
    -0.0041960863 * lc - 0.7034186147 * mc + 1.7076147010 * sc,
  ];
  if (lin.any((v) => v < -0.0005 || v > 1.0005)) return null;
  int channel(double v) {
    final x = v.clamp(0.0, 1.0);
    final g = x <= 0.0031308 ? 12.92 * x : 1.055 * math.pow(x, 1 / 2.4) - 0.055;
    // 跟 JS 的 Math.round 一樣（.5 往上）。
    return (g * 255 + 0.5).floor();
  }

  return Color.fromARGB(255, channel(lin[0]), channel(lin[1]), channel(lin[2]));
}

/// WCAG 對比（相對亮度，照 8 位元的 sRGB 值）。
double contrastRatio(Color x, Color y) {
  double lum(Color c) {
    double ch(double v) => v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
    return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
  }

  final a = lum(x);
  final b = lum(y);
  return (math.max(a, b) + 0.05) / (math.min(a, b) + 0.05);
}
