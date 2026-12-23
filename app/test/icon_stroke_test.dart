// 圖示線寬照大小（ui/icon.dart 的 TapIconView.strokeFor、strokeOf）：各尺寸的線寬、電腦與手機一致、個別寫的線寬怎麼併入。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';

void main() {
  test('線寬照圖示大小：小的加粗、大的放細，中間照比例，取到 0.05', () {
    expect(TapIconView.strokeFor(10), 2.2);
    expect(TapIconView.strokeFor(12), 2.2);
    expect(TapIconView.strokeFor(13), 2.1);
    expect(TapIconView.strokeFor(14), 2.0);
    expect(TapIconView.strokeFor(15), 1.95);
    expect(TapIconView.strokeFor(16), 1.85);
    expect(TapIconView.strokeFor(18), 1.75);
    expect(TapIconView.strokeFor(19), 1.7);
    expect(TapIconView.strokeFor(20), 1.65);
    expect(TapIconView.strokeFor(24), 1.5);
    expect(TapIconView.strokeFor(30), 1.5);
    // 畫在畫面上的線（邏輯像素）隨大小變粗，不會因為圖示變小而變細。
    final drawn = [
      for (final size in const <double>[11, 12, 13, 14, 16, 18, 20, 24]) TapIconView.strokeFor(size) * size / 24,
    ];
    for (var i = 1; i < drawn.length; i++) {
      expect(drawn[i], greaterThanOrEqualTo(drawn[i - 1]));
    }
  });

  Future<double> strokeIn(WidgetTester tester, {required bool touch, required double size, double? stroke}) async {
    late double value;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: UiScale(
          touch: touch,
          child: Builder(
            builder: (context) {
              value = TapIconView.strokeOf(context, size, stroke);
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    return value;
  }

  testWidgets('電腦版的大小乘過 desktopPx：同一顆圖示在電腦與手機上的線寬一樣', (tester) async {
    expect(await strokeIn(tester, touch: true, size: 14), 2.0);
    expect(await strokeIn(tester, touch: false, size: 14 * desktopPx), 2.0);
    expect(await strokeIn(tester, touch: false, size: 12 * desktopPx), 2.2);
  });

  testWidgets('個別寫的線寬：比 1.75 粗的取較粗的那一個，比 1.75 細的照寫的', (tester) async {
    // 小圖示原本手動加粗的 2：併入規則。
    expect(await strokeIn(tester, touch: true, size: 12, stroke: 2), 2.2);
    // 刻意加粗（勾選、發送箭頭）：照舊比規則粗。
    expect(await strokeIn(tester, touch: true, size: 18, stroke: 2), 2.0);
    expect(await strokeIn(tester, touch: true, size: 12, stroke: 3), 3.0);
    // 大圖示刻意畫細：照寫的。
    expect(await strokeIn(tester, touch: true, size: 28, stroke: 1.5), 1.5);
    expect(await strokeIn(tester, touch: true, size: 20, stroke: 1.5), 1.5);
  });
}
