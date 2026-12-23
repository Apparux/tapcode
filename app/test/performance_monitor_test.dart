import 'dart:ui' show FrameTiming;

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/performance_monitor.dart';
import 'package:tap_code/ui/ui_scale.dart';

void main() {
  testWidgets('精簡模式只在安全區右上角顯示綠色數字，點擊穿透，閒置時隱藏', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(size: Size(800, 600), viewPadding: EdgeInsets.only(top: 30, right: 10)),
          child: TapThemeScope(
            brightness: Brightness.dark,
            child: PerformanceMonitor(
              enabled: true,
              compact: true,
              child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => taps++),
            ),
          ),
        ),
      ),
    );
    final report = tester.binding.platformDispatcher.onReportTimings!;
    report([
      for (var index = 0; index < 31; index++)
        FrameTiming(
          vsyncStart: index * 16667,
          buildStart: index * 16667,
          buildFinish: index * 16667 + 1000,
          rasterStart: index * 16667 + 1000,
          rasterFinish: index * 16667 + 3000,
          rasterFinishWallTime: index * 16667 + 3000,
        ),
    ]);
    await tester.pump(const Duration(seconds: 1));
    final fps = find.text('60');
    expect(fps, findsOneWidget);
    expect(tester.widget<Text>(fps).style?.color, TapTheme.colorsOf(tester.element(fps)).success);
    expect(tester.getRect(fps).topRight, const Offset(784, 34));
    expect(find.byType(PerformanceOverlay), findsNothing);
    expect(find.text('拖动'), findsNothing);
    expect(find.textContaining('构建'), findsNothing);
    await tester.tapAt(tester.getCenter(fps));
    expect(taps, 1);
    await tester.pump(const Duration(seconds: 2));
    expect(fps, findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('高更新率的畫格回報顯示 120 FPS，不限制成 60', (tester) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(size: Size(800, 600)),
          child: TapThemeScope(
            brightness: Brightness.light,
            child: const PerformanceMonitor(enabled: true, compact: true, child: SizedBox()),
          ),
        ),
      ),
    );
    tester.binding.platformDispatcher.onReportTimings!([
      for (var index = 0; index <= 90; index++)
        FrameTiming(
          vsyncStart: index * 8333,
          buildStart: index * 8333,
          buildFinish: index * 8333 + 1000,
          rasterStart: index * 8333 + 1000,
          rasterFinish: index * 8333 + 2000,
          rasterFinishWallTime: index * 8333 + 2000,
        ),
    ]);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('120'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('依畫格間隔顯示幀率：相同耗時可有 60 或 30 FPS，閒置後清空', (tester) async {
    Widget app(bool enabled) => Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: const MediaQueryData(size: Size(800, 600)),
        child: TapThemeScope(
          brightness: Brightness.light,
          child: PerformanceMonitor(enabled: enabled, child: const SizedBox()),
        ),
      ),
    );

    await tester.pumpWidget(app(false));
    expect(find.byType(PerformanceOverlay), findsNothing);
    await tester.pumpWidget(app(true));
    expect(find.text('渲染 FPS —'), findsOneWidget);
    FrameTiming frame(int at) => FrameTiming(
      vsyncStart: at,
      buildStart: at,
      buildFinish: at + 1000,
      rasterStart: at + 1000,
      rasterFinish: at + 3000,
      rasterFinishWallTime: at + 3000,
    );
    final report = tester.binding.platformDispatcher.onReportTimings!;
    // 同一時刻的多畫面回報與拆成兩批，都不會提高幀率。
    report([for (var number = 0; number < 16; number++) frame(number * 16667)]);
    report([frame(15 * 16667), for (var number = 16; number < 31; number++) frame(number * 16667)]);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('渲染 60 FPS'), findsOneWidget);
    expect(find.text('构建 1.0 ms · 绘制 2.0 ms'), findsOneWidget);

    report([for (var number = 0; number < 30; number++) frame(2000000 + number * 33333)]);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('渲染 30 FPS'), findsOneWidget);
    expect(find.text('构建 1.0 ms · 绘制 2.0 ms'), findsOneWidget);

    // 一格新的畫面不足以表示持續更新，也不應延長上一個讀數。
    report([frame(4000000)]);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('渲染 FPS —'), findsOneWidget);
    expect(find.text('等待画面更新'), findsOneWidget);
    await tester.pumpWidget(app(false));
    expect(find.text('渲染 FPS —'), findsNothing);
    expect(find.byType(PerformanceOverlay), findsNothing);
    await tester.pump(const Duration(seconds: 2));
  });

  for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
    testWidgets('$kind：縮放時面板跟著指標移動且不越界', (tester) async {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: const MediaQueryData(size: Size(800, 600)),
            child: UiScale(
              touch: false,
              size: 16,
              child: const TapThemeScope(
                brightness: Brightness.light,
                child: PerformanceMonitor(enabled: true, child: SizedBox()),
              ),
            ),
          ),
        ),
      );
      final handle = find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == '拖动性能监看');
      final initial = tester.getTopLeft(handle);
      final start = tester.getCenter(handle);
      final drag = await tester.startGesture(start, kind: kind);
      await drag.moveBy(const Offset(-30, -30));
      await tester.pump();
      final accepted = tester.getTopLeft(handle);
      await drag.moveBy(const Offset(-100, -40));
      await tester.pump();
      final moved = tester.getTopLeft(handle);
      expect(moved.dx, closeTo(accepted.dx - 100, 0.5));
      expect(moved.dy, closeTo(accepted.dy - 40, 0.5));
      expect(moved.dx, lessThan(initial.dx));
      await drag.moveBy(const Offset(-1200, -1200));
      await tester.pump();
      expect(tester.getTopLeft(handle).dx, closeTo(8 * 16 / 13, 0.5));
      expect(tester.getTopLeft(handle).dy, closeTo(8 * 16 / 13, 0.5));
      await drag.up();
      await tester.pumpWidget(const SizedBox());
    });
  }
}
