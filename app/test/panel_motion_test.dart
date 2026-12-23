// 放手速度保留最後移動方向；不要讓沒有位移的 up 樣本產生假反向。
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/panel_motion.dart';

void main() {
  testWidgets('單調向右拖動後停 40ms 放手仍向右，停超過100ms則不甩動', (tester) async {
    final tracker = VelocityTracker.withKind(PointerDeviceKind.touch);
    for (var step = 0; step <= 10; step++) {
      tracker.addPosition(Duration(milliseconds: step * 16), Offset(step * 25.0, 0));
    }
    expect(
      panelReleaseVelocity(
        tracker,
        releasedAt: const Duration(milliseconds: 200),
        lastMoveAt: const Duration(milliseconds: 160),
      ),
      greaterThan(1000),
    );
    expect(
      panelReleaseVelocity(
        tracker,
        releasedAt: const Duration(milliseconds: 261),
        lastMoveAt: const Duration(milliseconds: 160),
      ),
      0,
    );
  });

  testWidgets('最後幾個樣本明確反向時保留反向速度', (tester) async {
    final tracker = VelocityTracker.withKind(PointerDeviceKind.touch);
    for (var step = 0; step <= 4; step++) {
      tracker.addPosition(Duration(milliseconds: step * 16), Offset(250 - step * 25.0, 0));
    }
    expect(
      panelReleaseVelocity(
        tracker,
        releasedAt: const Duration(milliseconds: 80),
        lastMoveAt: const Duration(milliseconds: 64),
      ),
      lessThan(-1000),
    );
  });
}
