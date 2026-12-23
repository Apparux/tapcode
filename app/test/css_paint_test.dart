// 主題預覽讀主題變數的顏色與漸層（ui/css_paint.dart）：認得 paintOf 收的那幾種寫法，認不得的是 null；漸層照 CSS 的方向畫，
// 淡到 transparent 時顏色不變灰（預乘混色）。
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/css_paint.dart';

/// 把一個底畫成 [width]×[height] 的圖，讀 (x, y) 那一點（RGBA）。
Future<List<int>> _pixel(WidgetTester tester, String paint, int width, int height, int x, int y) async {
  final bytes = await tester.runAsync(() async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    CssPaint.parse(paint)!
        .paint(canvas, Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()), const Size(402, 874));
    final image = await recorder.endRecording().toImage(width, height);
    final data = await image.toByteData();
    image.dispose();
    return data!;
  });
  final at = (y * width + x) * 4;
  return [for (var i = 0; i < 4; i++) bytes!.getUint8(at + i)];
}

void main() {
  test('顏色：十六進位、rgb()／rgba()（逗號或空白）、hsl()、oklch()、transparent；其他寫法不收', () {
    expect(cssColor('#e9e5fb'), const Color(0xffe9e5fb));
    expect(cssColor('#ABC'), const Color(0xffaabbcc));
    expect(cssColor('#11223344'), const Color(0x44112233));
    expect(cssColor('rgb(255 255 255 / 0.07)')!.a, closeTo(0.07, 0.001));
    expect(cssColor('rgba(0, 128, 255, 50%)'), Color.from(alpha: 0.5, red: 0, green: 128 / 255, blue: 1));
    expect(cssColor('rgb(30 58 95 / 0.12)')!.g, closeTo(58 / 255, 0.001));
    final green = cssColor('hsl(120deg 100% 25%)')!;
    expect([green.r, green.g, green.b, green.a], [closeTo(0, 0.001), closeTo(0.5, 0.001), closeTo(0, 0.001), 1]);
    // oklch 的紅（#ff0000 換算過去的值）：換回來各分量差不到 1/255。
    final red = cssColor('oklch(0.627955 0.257683 29.2339)')!;
    expect(red.r, closeTo(1, 0.004));
    expect(red.g, closeTo(0, 0.004));
    expect(red.b, closeTo(0, 0.004));
    expect(cssColor('transparent'), const Color(0x00000000));
    expect(cssColor('red'), isNull);
    expect(cssColor('var(--bg)'), isNull);
    expect(cssColor('#12'), isNull);
  });

  test('底：一個顏色、好幾層漸層；寫錯的整個不收', () {
    expect(CssPaint.parse('#1e3a5f')!.color, const Color(0xff1e3a5f));
    final glass = CssPaint.parse(
      'radial-gradient(42vmax 42vmax at 10% 14%, rgb(168 85 247 / 0.3), transparent 62%), '
      'radial-gradient(38vmax 38vmax at 92% 8%, rgb(78 205 196 / 0.18), transparent 62%), '
      'linear-gradient(135deg, #1a1a2e 0%, #16213e 50%, #0f0f23 100%)',
    );
    expect(glass, isNotNull);
    expect(glass!.color, isNull);
    expect(CssPaint.parse('conic-gradient(from 90deg at 50% 50%, #fff, #000)'), isNotNull);
    expect(
      CssPaint.parse('radial-gradient(circle at 20% 10%, rgb(168 85 247 / 0.4), transparent 60%), #191a31'),
      isNotNull,
    );
    expect(CssPaint.parse('linear-gradient(135deg, nope 0%, #000 100%)'), isNull);
    expect(CssPaint.parse('url(x.png)'), isNull);
  });

  testWidgets('線性漸層照 CSS 的方向：90deg 左到右、to bottom 上到下；淡到 transparent 時不變灰', (tester) async {
    final left = await _pixel(tester, 'linear-gradient(90deg, #ff0000, #0000ff)', 100, 10, 1, 5);
    final right = await _pixel(tester, 'linear-gradient(90deg, #ff0000, #0000ff)', 100, 10, 98, 5);
    expect(left[0], greaterThan(240));
    expect(left[2], lessThan(15));
    expect(right[2], greaterThan(240));
    expect(right[0], lessThan(15));
    final top = await _pixel(tester, 'linear-gradient(to bottom, #000000, #ffffff)', 10, 100, 5, 1);
    final bottom = await _pixel(tester, 'linear-gradient(to bottom, #000000, #ffffff)', 10, 100, 5, 98);
    expect(top[0], lessThan(15));
    expect(bottom[0], greaterThan(240));
    // 紅色淡到透明的中間：還是紅的，只是半透明（toByteData 是預乘的：紅色分量約等於透明度）。
    final middle = await _pixel(tester, 'linear-gradient(90deg, #ff0000, transparent)', 100, 10, 50, 5);
    expect(middle[3], inInclusiveRange(110, 145));
    expect(middle[0], closeTo(middle[3], 3));
    expect(middle[1], lessThan(5));
    expect(middle[2], lessThan(5));
  });

  testWidgets('徑向漸層照 at 的位置與大小：中心是第一個顏色，大小外面是最後一個', (tester) async {
    const paint = 'radial-gradient(circle 20px at 25% 50%, #ffffff, #000000)';
    final center = await _pixel(tester, paint, 100, 40, 25, 20);
    final outside = await _pixel(tester, paint, 100, 40, 80, 20);
    expect(center[0], greaterThan(230));
    expect(outside[0], lessThan(15));
  });
}
