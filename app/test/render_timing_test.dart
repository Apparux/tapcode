// 這台裝置「收到 → 处理完、画完」（state/render_timing.dart，對應 web/src/renderTiming.ts 與 MetricsSection.tsx 的
// localSummary）：中位、95% 的取法照網頁端；收到新內容、交給對話視圖之後，帶著它的那一格畫好才記；攢夠 20 筆才從事件連線
// 送一次，沒連上時留著下次再送。
import 'dart:ui' show FrameTiming;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/state/render_timing.dart';

void main() {
  final timing = RenderTiming.instance;
  setUp(timing.reset);
  tearDown(() => timing.sender = null);

  test('中位與 95%：排好後取 (筆數 - 1) × 比例四捨五入的那一筆，留一位小數（網頁端的 localSummary）', () {
    expect(renderSummary(const []), {'count': 0});
    expect(renderSummary(const [30, 12.04, 18]), {'count': 3, 'p50': 18.0, 'p95': 30.0, 'max': 30.0});
    final many = [for (var value = 1; value <= 100; value++) value.toDouble()];
    // 99 × 0.5 = 49.5 進位成 50（第 51 筆），99 × 0.95 = 94.05 取 94（第 95 筆）。
    expect(renderSummary(many)['p50'], 51.0);
    expect(renderSummary(many)['p95'], 95.0);
    expect(renderSummary(many)['max'], 100.0);
  });

  testWidgets('那一格畫好記下處理完，引擎回報那一格點陣化完成時記下畫完（加上從建好到點陣化完成的時間）', (tester) async {
    timing.frameNumber = () => 41;
    await tester.pumpWidget(const SizedBox());
    timing.noteReceived('s1');
    timing.noteCommitted('s1');
    await tester.pumpWidget(const SizedBox(width: 1));
    // 處理完了，還在等引擎回報。
    expect(timing.commits, isEmpty);
    // 別的格的回報不算；那一格建好在 1000、點陣化完成在 7500（微秒）：畫完比處理完晚 6.5 毫秒。
    tester.binding.platformDispatcher.onReportTimings!([
      FrameTiming(
        vsyncStart: 0,
        buildStart: 0,
        buildFinish: 1000,
        rasterStart: 2000,
        rasterFinish: 3000,
        rasterFinishWallTime: 3000,
        frameNumber: 40,
      ),
      FrameTiming(
        vsyncStart: 0,
        buildStart: 0,
        buildFinish: 1000,
        rasterStart: 2000,
        rasterFinish: 7500,
        rasterFinishWallTime: 7500,
        frameNumber: 41,
      ),
    ]);
    expect(timing.commits, hasLength(1));
    expect(timing.paints.single - timing.commits.single, moreOrLessEquals(6.5, epsilon: 0.11));
  });

  testWidgets('收到新內容、交給對話視圖之後，那一格畫好才記下處理完與畫完；沒收到新內容的不記', (tester) async {
    // 拿不到那一格的編號（-1）：處理完之後的下一個工作記下畫完。
    timing.frameNumber = () => -1;
    await tester.pumpWidget(const SizedBox());
    // 只是清單變了（沒有新的事件）：不記。
    timing.noteCommitted('s1');
    await tester.pumpWidget(const SizedBox(width: 1));
    await tester.pump(const Duration(milliseconds: 1));
    expect(timing.commits, isEmpty);
    timing.noteReceived('s1');
    // 第二次收到不重設時刻（照第一次收到的算）。
    timing.noteReceived('s1');
    timing.noteCommitted('s1');
    expect(timing.commits, isEmpty);
    await tester.pumpWidget(const SizedBox(width: 2));
    await tester.pump(const Duration(milliseconds: 1));
    expect(timing.commits, hasLength(1));
    expect(timing.paints, hasLength(1));
    expect(timing.paints.single, greaterThanOrEqualTo(timing.commits.single));
    // 記過的不再記第二次。
    timing.noteCommitted('s1');
    await tester.pumpWidget(const SizedBox(width: 3));
    await tester.pump(const Duration(milliseconds: 1));
    expect(timing.commits, hasLength(1));
  });

  test('攢夠 20 筆才交給伺服器（render，一位小數）；沒連上時留著，連上後下一次一起送', () {
    final sent = <Map<String, Object?>>[];
    var online = false;
    timing.sender = (message) {
      if (!online) return false;
      sent.add(message);
      return true;
    };
    for (var index = 0; index < RenderTiming.batch - 1; index++) {
      timing.debugRecord(10.04 + index, 20.06 + index);
    }
    expect(sent, isEmpty);
    expect(timing.debugUnsent, 19);
    // 第 20 筆：要送，但沒連上，留著。
    timing.debugRecord(40, 50);
    expect(sent, isEmpty);
    expect(timing.debugUnsent, 20);
    online = true;
    timing.flush();
    expect(sent, hasLength(1));
    expect(sent.single['type'], 'render');
    expect((sent.single['samples']! as List).first, 10.0);
    expect((sent.single['paints']! as List).first, 20.1);
    expect((sent.single['samples']! as List), hasLength(20));
    expect(timing.debugUnsent, 0);
    // 最近的留給設定頁看（各 20 筆）。
    expect(timing.commits, hasLength(20));
  });
}
