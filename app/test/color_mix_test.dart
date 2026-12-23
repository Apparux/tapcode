// 混色：照網頁端在 Chromium 裡量到的 color-mix() 結果。tokens.dart 裡計算值是 oklch 的顏色是 OklchColor（帶著 Chromium 算的
// L、C、H），在 oklch 裡混色時照它算，彩度是 0 的（淺色的 --bg、深色的 --fg）也照寫的色相，跟 Chromium 一樣。
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/color_mix.dart';
import 'package:tap_code/theme/tokens.dart';

/// 兩個顏色的各分量差多少（0–255）。
int distance(Color a, Color b) => [
  (a.r - b.r).abs(),
  (a.g - b.g).abs(),
  (a.b - b.b).abs(),
].map((value) => (value * 255).round()).reduce((x, y) => x > y ? x : y);

void main() {
  const light = TapColors.light;
  test('oklch：色相走較短的那一段弧（審批卡片的框是淡粉紅，不是灰橘）', () {
    // .chat-approval：color-mix(in oklch, var(--warning) 45%, var(--border))，淺色量到 #f0b3ce。
    expect(distance(colorMix(light.warning, 0.45, light.border), const Color(0xfff0b3ce)), lessThanOrEqualTo(1));
    // .chat-approval.is-question：color-mix(in oklch, var(--brand) 35%, var(--border))，量到 #b4b4e7。
    expect(distance(colorMix(light.brand, 0.35, light.border), const Color(0xffb4b4e7)), lessThanOrEqualTo(1));
    // 在 sRGB 裡混會差很多（灰橘色）：確認不是照 sRGB 混的。
    expect(
      distance(colorMix(light.warning, 0.45, light.border, space: MixSpace.srgb), const Color(0xfff0b3ce)),
      greaterThan(20),
    );
  });

  test('主題包不是照 oklch 寫的顏色：換到 oklch 時彩度不到 0.02 的色相不算數（Chromium 量的）', () {
    // Chromium：color-mix(in oklch, #d97757 45%, #e8e6dc) 是 [232,179,162]（#e8e6dc 的彩度 0.0135，色相照橘色）。
    final orange = ThemeColor(const Color(0xffd97757));
    final paper = ThemeColor(const Color(0xffe8e6dc));
    expect(distance(colorMix(orange, 0.45, paper), const Color(0xffe8b3a2)), lessThanOrEqualTo(2));
    // 彩度 0.0214 的（#e8e6d6）照樣算色相：[221,186,142]。
    expect(
      distance(colorMix(orange, 0.45, ThemeColor(const Color(0xffe8e6d6))), const Color(0xffddba8e)),
      lessThanOrEqualTo(2),
    );
    // 官方的（OklchColor）照寫的：低彩度的灰保留寫的色相。
    expect(distance(colorMix(light.warning, 0.45, light.border), const Color(0xfff0b3ce)), lessThanOrEqualTo(1));
    // 跟同樣數值的一般 Color 算相等。
    expect(paper == const Color(0xffe8e6dc), isTrue);
  });

  test('官方照 oklch 寫的變數照寫的 L、C、H 混，彩度是 0 的色相也算數（淺色、深色都跟 Chromium 一樣）', () {
    // Chromium 量測值：網頁端 styles.css 的官方變數 `color-mix(in oklch, var(--a) p%, var(--b))`，[r, g, b]。
    // 淺色的 --bg、--brand-fg，深色的 --fg、--brand-fg 是 `oklch(L 0 0)`：色相 0 一樣參與（以前當成不算數，照另一個的色相）。
    const dark = TapColors.dark;
    final cases = <(String, Color, double, Color, List<int>)>[
      // 「复制为图片」標籤開著（shareImageMenu.css 的 .share-chip.is-on）：偏粉紅的 #fae7ef，不是淡紫 #e9ebfd。
      ('淺色 brand 12% bg', light.brand, 0.12, light.bg, [250, 231, 239]),
      ('淺色 brand 8% bg', light.brand, 0.08, light.bg, [252, 239, 244]),
      ('淺色 destructive-fill 86% bg', light.destructiveFill, 0.86, light.bg, [226, 65, 70]),
      ('淺色 destructive 6% bg', light.destructive, 0.06, light.bg, [255, 242, 245]),
      ('淺色 warning 6% bg', light.warning, 0.06, light.bg, [255, 247, 249]),
      ('淺色 primary 86% bg', light.primary, 0.86, light.bg, [133, 105, 223]),
      ('淺色 fg 8% bg', light.fg, 0.08, light.bg, [233, 232, 232]),
      ('淺色 warning 75% fg', light.warning, 0.75, light.fg, [185, 88, 66]),
      ('淺色 warning 45% fg', light.warning, 0.45, light.fg, [106, 52, 78]),
      ('淺色 brand 70% fg', light.brand, 0.7, light.fg, [68, 61, 152]),
      ('淺色 destructive 75% fg', light.destructive, 0.75, light.fg, [155, 9, 77]),
      ('淺色 fg 22% border', light.fg, 0.22, light.border, [174, 174, 178]),
      ('淺色 brand 28% border', light.brand, 0.28, light.border, [189, 190, 232]),
      ('淺色 brand 45% border', light.brand, 0.45, light.border, [166, 167, 231]),
      ('淺色 warning 45% border', light.warning, 0.45, light.border, [240, 179, 206]),
      ('淺色 brand 20% brand-fg', light.brand, 0.2, light.brandFg, [241, 211, 227]),
      ('深色 brand 12% bg', dark.brand, 0.12, dark.bg, [28, 27, 42]),
      ('深色 brand 8% bg', dark.brand, 0.08, dark.bg, [23, 23, 34]),
      ('深色 destructive-fill 86% bg', dark.destructiveFill, 0.86, dark.bg, [186, 39, 79]),
      ('深色 destructive 6% bg', dark.destructive, 0.06, dark.bg, [21, 20, 31]),
      ('深色 warning 6% bg', dark.warning, 0.06, dark.bg, [23, 21, 31]),
      ('深色 primary 86% bg', dark.primary, 0.86, dark.bg, [87, 82, 191]),
      ('深色 fg 8% bg', dark.fg, 0.08, dark.bg, [29, 28, 34]),
      ('深色 warning 75% fg', dark.warning, 0.75, dark.fg, [255, 185, 131]),
      ('深色 warning 45% fg', dark.warning, 0.45, dark.fg, [255, 207, 194]),
      ('深色 brand 70% fg', dark.brand, 0.7, dark.fg, [203, 174, 241]),
      ('深色 destructive 75% fg', dark.destructive, 0.75, dark.fg, [255, 140, 149]),
      ('深色 fg 22% border', dark.fg, 0.22, dark.border, [80, 77, 84]),
      ('深色 brand 28% border', dark.brand, 0.28, dark.border, [67, 67, 96]),
      ('深色 brand 45% border', dark.brand, 0.45, dark.border, [86, 86, 130]),
      ('深色 warning 45% border', dark.warning, 0.45, dark.border, [135, 83, 105]),
      ('深色 brand 20% brand-fg', dark.brand, 0.2, dark.brandFg, [247, 226, 237]),
      // 不是照 oklch 寫的（black、#ffffff）照舊：彩度是 0 的色相不算數，照另一個的色相。
      ('淺色 destructive 88% black', light.destructive, 0.88, const Color(0xff000000), [182, 0, 10]),
      ('淺色 brand 14% #ffffff', light.brand, 0.14, const Color(0xffffffff), [229, 232, 253]),
      ('深色 destructive 88% black', dark.destructive, 0.88, const Color(0xff000000), [215, 82, 85]),
      ('深色 brand 14% #ffffff', dark.brand, 0.14, const Color(0xffffffff), [239, 241, 255]),
    ];
    for (final (name, a, share, b, rgb) in cases) {
      final expected = Color.fromARGB(255, rgb[0], rgb[1], rgb[2]);
      expect(distance(colorMix(a, share, b), expected), lessThanOrEqualTo(1), reason: '$name：${colorMix(a, share, b)}');
    }
    // 半透明的（--brand-soft 是 color-mix(in oklch, var(--brand) 9%, transparent)，計算值也是 oklch）：淺色量到 [233,222,247]，
    // 不透明度 0.363；讀回半透明的畫布有進位，差 2 以內。
    final soft = colorMix(light.brandSoft, 0.7, light.bg);
    expect(distance(soft, const Color.fromARGB(255, 233, 222, 247)), lessThanOrEqualTo(2), reason: '$soft');
    expect(soft.a, closeTo(0.363, 0.002));
    final darkSoft = colorMix(dark.brandSoft, 0.7, dark.bg);
    expect(distance(darkSoft, const Color.fromARGB(255, 43, 43, 68)), lessThanOrEqualTo(2), reason: '$darkSoft');
  });

  test('OklchColor：畫的時候照 sRGB 的值；跟同樣數值的一般 Color 算相等（一般的 Color 在左邊時不相等）', () {
    expect(light.bg, isA<OklchColor>());
    expect((light.bg as OklchColor).hue, 0);
    expect((light.bg as OklchColor).chroma, 0);
    expect(light.bg.toARGB32(), 0xffffffff);
    expect(light.bg == const Color(0xffffffff), isTrue);
    expect(const Color(0xffffffff) == light.bg, isFalse);
    expect(light.bg.hashCode, const Color(0xffffffff).hashCode);
    // 量到的值是 sRGB（hex）的不帶 L、C、H：終端的配色照舊是一般的 Color。
    expect(light.termFg.runtimeType, Color);
  });

  test('混透明：顏色不變，只是變淡', () {
    final half = colorMix(light.brand, 0.45, const Color(0x00000000));
    expect(half.a, closeTo(0.45, 0.001));
    expect(distance(half, light.brand), lessThanOrEqualTo(1));
  });

  test('混同一個顏色、比例是 0 或 1 時照原樣', () {
    expect(distance(colorMix(light.brand, 1, light.bg), light.brand), lessThanOrEqualTo(1));
    expect(distance(colorMix(light.brand, 0, light.bg), light.bg), lessThanOrEqualTo(1));
    expect(distance(colorMix(light.fg, 0.3, light.fg), light.fg), lessThanOrEqualTo(1));
  });
}
