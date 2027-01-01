// 狀態記號與在忙游標短條（lib/ui/state_mark.dart）：
// - 有動態時共用計時器推進明暗呼吸，只變亮度不位移；
// - 每秒重畫不超過 4 次，且峰值／谷值明暗未變化的節拍不重畫；
// - 系統減少動態效果、分頁不在畫面上（TickerMode 停用）或 staticOnly 時停在靜止亮度且不訂閱計時器；
// - 元件卸載或切換為其他狀態後計時器自動停止；
// - 1、1.25、1.5、2 倍螢幕（含電腦版 14/13 縮放與非整數位移）下四條直邊對齊實體像素格線。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/state_mark.dart';
import 'package:tap_code/ui/ui_scale.dart';

Widget _harness({
  required Widget child,
  bool disableAnimations = false,
  bool tickerEnabled = true,
  Brightness brightness = Brightness.light,
}) => Directionality(
  textDirection: TextDirection.ltr,
  child: MediaQuery(
    data: MediaQueryData(size: const Size(800, 600), disableAnimations: disableAnimations),
    child: TapThemeScope(
      brightness: brightness,
      child: TickerMode(
        enabled: tickerEnabled,
        child: Center(child: child),
      ),
    ),
  ),
);

({double left, double top, double right, double bottom}) _deviceEdges(RRect rrect, Matrix4 transform, double ratio) {
  final m = transform.storage;
  return (
    left: (m[0] * rrect.left + m[12]) * ratio,
    top: (m[5] * rrect.top + m[13]) * ratio,
    right: (m[0] * rrect.right + m[12]) * ratio,
    bottom: (m[5] * rrect.bottom + m[13]) * ratio,
  );
}

void main() {
  testWidgets('有動態時推進節拍：多枚記號共用單一計時器同步明暗，位置與尺寸完全不位移', (tester) async {
    expect(BusyCaret.debugTimerActive, isFalse);

    await tester.pumpWidget(
      _harness(
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            StateMark(MarkKind.busy, key: ValueKey('a'), size: 10),
            SizedBox(width: 8),
            StateMark(MarkKind.busy, key: ValueKey('b'), size: 10),
          ],
        ),
      ),
    );

    expect(BusyCaret.debugTimerActive, isTrue);
    expect(BusyCaret.debugStep, 0);
    expect(BusyCaret.debugOpacity, closeTo(0.94, 1e-6));

    final renderA = tester.renderObject<RenderBusyCaret>(
      find.descendant(of: find.byKey(const ValueKey('a')), matching: find.byType(BusyCaret)),
    );
    final renderB = tester.renderObject<RenderBusyCaret>(
      find.descendant(of: find.byKey(const ValueKey('b')), matching: find.byType(BusyCaret)),
    );
    final initialRectA = renderA.paintBounds;
    final initialGlobalA = renderA.localToGlobal(Offset.zero);
    expect(renderA.debugPaintCount, 1);
    expect(renderB.debugPaintCount, 1);

    // 第 1 拍（350ms）：峰值停留（0.94 -> 0.94），節拍推進但明暗不變，不重畫。
    await tester.pump(BusyCaret.beatInterval);
    expect(BusyCaret.debugStep, 1);
    expect(BusyCaret.debugOpacity, closeTo(0.94, 1e-6));
    expect(renderA.debugPaintCount, 1);
    expect(renderB.debugPaintCount, 1);

    // 第 2..5 拍依次變暗至 0.28，兩枚記號同步重畫且幾何位置不變。
    final seenOpacities = <double>[BusyCaret.debugOpacity];
    for (var i = 2; i <= 5; i++) {
      await tester.pump(BusyCaret.beatInterval);
      expect(BusyCaret.debugStep, i);
      seenOpacities.add(BusyCaret.debugOpacity);
      expect(renderA.paintBounds, initialRectA);
      expect(renderA.localToGlobal(Offset.zero), initialGlobalA);
    }
    expect(seenOpacities, [0.94, 0.78, 0.56, 0.36, 0.28]);
    expect(renderA.debugPaintCount, 5);
    expect(renderB.debugPaintCount, 5);

    // 第 6 拍：谷值停留（0.28 -> 0.28），明暗未變，略過重畫。
    await tester.pump(BusyCaret.beatInterval);
    expect(BusyCaret.debugStep, 6);
    expect(BusyCaret.debugOpacity, closeTo(0.28, 1e-6));
    expect(renderA.debugPaintCount, 5);
  });

  testWidgets('每秒重畫次數上限：任一 1 秒視窗內最多重畫 3 次（嚴格 <= 4 次），明暗未變拍零重畫', (tester) async {
    await tester.pumpWidget(_harness(child: const StateMark(MarkKind.busy, size: 10)));
    final render = tester.renderObject<RenderBusyCaret>(find.byType(BusyCaret));
    expect(render.debugPaintCount, 1);

    // 以 50ms 粒度連續推進 7 秒（兩個完整 3.5 秒週期），記錄每個時刻的累計重畫次數。
    final history = <({int ms, int paints})>[(ms: 0, paints: render.debugPaintCount)];
    for (var ms = 50; ms <= 7000; ms += 50) {
      await tester.pump(const Duration(milliseconds: 50));
      history.add((ms: ms, paints: render.debugPaintCount));
    }

    // 兩個完整 3.5 秒週期共僅增加 16 次重畫（每週期 8 次 = 平均 2.29 次／秒）。
    expect(render.debugPaintCount - 1, 16);

    // 檢查所有長度為 1000ms 的滑動視窗：任一秒內的新增重畫次數均 <= 3（嚴格不超過 4 次）。
    for (var startIdx = 0; startIdx < history.length; startIdx++) {
      final start = history[startIdx];
      final end = history.lastWhere((entry) => entry.ms - start.ms <= 1000);
      final repaintsInOneSecond = end.paints - start.paints;
      expect(
        repaintsInOneSecond,
        lessThanOrEqualTo(3),
        reason: '視窗 [${start.ms}ms, ${end.ms}ms] 內重畫了 $repaintsInOneSecond 次，超過上限',
      );
    }
  });

  testWidgets('減少動態效果、TickerMode 停用與 staticOnly 時停在靜止亮度且不訂閱計時器', (tester) async {
    // 1. 系統開啟「減少動態效果」
    await tester.pumpWidget(_harness(disableAnimations: true, child: const StateMark(MarkKind.busy, size: 10)));
    expect(BusyCaret.debugTimerActive, isFalse);
    var render = tester.renderObject<RenderBusyCaret>(find.byType(BusyCaret));
    expect(render.debugPaintCount, 1);
    await tester.pump(const Duration(seconds: 4));
    expect(BusyCaret.debugTimerActive, isFalse);
    expect(render.debugPaintCount, 1);

    // 2. 分頁不在畫面上（TickerMode 停用）
    await tester.pumpWidget(_harness(tickerEnabled: false, child: const StateMark(MarkKind.busy, size: 10)));
    expect(BusyCaret.debugTimerActive, isFalse);
    render = tester.renderObject<RenderBusyCaret>(find.byType(BusyCaret));
    await tester.pump(const Duration(seconds: 4));
    expect(BusyCaret.debugTimerActive, isFalse);
    expect(render.debugPaintCount, 1);

    // 3. 顯式 staticOnly（標籤頁總覽減少動態效果）
    await tester.pumpWidget(_harness(child: const BusyCaret(size: 12, staticOnly: true)));
    expect(BusyCaret.debugTimerActive, isFalse);
    render = tester.renderObject<RenderBusyCaret>(find.byType(BusyCaret));
    await tester.pump(const Duration(seconds: 4));
    expect(BusyCaret.debugTimerActive, isFalse);
    expect(render.debugPaintCount, 1);

    // 4. 動態切換：原本在畫面上（訂閱中）→ 分頁退到背景（TickerMode 停用）立即退訂並停表
    await tester.pumpWidget(_harness(tickerEnabled: true, child: const StateMark(MarkKind.busy, size: 10)));
    expect(BusyCaret.debugTimerActive, isTrue);
    await tester.pumpWidget(_harness(tickerEnabled: false, child: const StateMark(MarkKind.busy, size: 10)));
    expect(BusyCaret.debugTimerActive, isFalse);
  });

  testWidgets('卸載或狀態變更後計時器自動停止，且佔位格尺寸維持不變', (tester) async {
    const titleKey = ValueKey('neighbor-title');
    Widget rowWith(MarkKind kind) => _harness(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          StateMark(kind, size: 10),
          const SizedBox(width: 8),
          const SizedBox(key: titleKey, width: 80, height: 16),
        ],
      ),
    );

    await tester.pumpWidget(rowWith(MarkKind.busy));
    expect(BusyCaret.debugTimerActive, isTrue);
    final busyTitlePos = tester.getTopLeft(find.byKey(titleKey));

    for (final next in [MarkKind.waiting, MarkKind.unread, MarkKind.blocked, MarkKind.none]) {
      await tester.pumpWidget(rowWith(next));
      expect(BusyCaret.debugTimerActive, isFalse, reason: '切換為 $next 後計時器應停止');
      expect(tester.getTopLeft(find.byKey(titleKey)), busyTitlePos, reason: '切換為 $next 時標題位置不可移動');
    }

    // 再次掛載後卸載整棵樹，計時器同樣停止並歸零。
    await tester.pumpWidget(rowWith(MarkKind.busy));
    await tester.pump(BusyCaret.beatInterval * 3);
    expect(BusyCaret.debugTimerActive, isTrue);
    expect(BusyCaret.debugStep, 3);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(BusyCaret.debugTimerActive, isFalse);
    expect(BusyCaret.debugStep, 0);
  });

  test('像素對齊：1、1.25、1.5、2 倍螢幕（含電腦版 14/13 縮放與小數座標）下四邊落於整數實體像素', () {
    final desktopTransform = Matrix4.identity()
      ..translateByDouble(23.37, 11.63, 0, 1)
      ..scaleByDouble(14 / 13, 14 / 13, 1, 1);
    final mobileTransform = Matrix4.identity()..translateByDouble(15.5, 9.25, 0, 1);

    for (final ratio in [1.0, 1.25, 1.5, 2.0]) {
      for (final (label, size, transform) in [
        ('標籤／會話欄 10px', const Size.square(10 * desktopPx), desktopTransform),
        ('收起窄欄 9px', const Size.square(9 * desktopPx), desktopTransform),
        ('總覽卡片 12px', const Size.square(12 * desktopPx), desktopTransform),
        ('手機總覽 12px', const Size.square(12), mobileTransform),
      ]) {
        final rrect = BusyCaret.caretRRect(size, transform, ratio);
        final edges = _deviceEdges(rrect, transform, ratio);
        expect(edges.left, closeTo(edges.left.roundToDouble(), 1e-6), reason: '$label @ ${ratio}x 左緣需對齊實體像素');
        expect(edges.right, closeTo(edges.right.roundToDouble(), 1e-6), reason: '$label @ ${ratio}x 右緣需對齊實體像素');
        expect(edges.top, closeTo(edges.top.roundToDouble(), 1e-6), reason: '$label @ ${ratio}x 上緣需對齊實體像素');
        expect(edges.bottom, closeTo(edges.bottom.roundToDouble(), 1e-6), reason: '$label @ ${ratio}x 下緣需對齊實體像素');
        expect(edges.right - edges.left, greaterThanOrEqualTo(2.0), reason: '$label @ ${ratio}x 寬度至少 2 實體像素');
        expect(edges.bottom - edges.top, greaterThan(edges.right - edges.left), reason: '$label @ ${ratio}x 維持直立短條比例');
      }
    }
  });
}
