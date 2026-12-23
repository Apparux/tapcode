// 手機的會話欄抽屜（ui/drawer.dart）：從左緣往右拉出來、跟著手指走；拉過三分之一或甩得快就打開，不然彈回；
// 打開時往左推回去；不是從左緣開始的左右滑動不接；左緣的按鈕照樣點得到。斜著拉時底下的清單不上下捲見 swipe_lock_test.dart。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/drawer.dart';

import 'login_test.dart' show phone, wrap;

class _Harness {
  var open = false;
  var taps = 0;
  final log = <String>[];

  Widget build({Widget? content}) => wrap(
    StatefulBuilder(
      builder: (context, setState) => TapDrawer(
        open: open,
        onOpen: () => setState(() {
          open = true;
          log.add('open');
        }),
        onClose: () => setState(() {
          open = false;
          log.add('close');
        }),
        panel: const SizedBox.expand(key: ValueKey('panel')),
        child:
            content ??
            Align(
              alignment: Alignment.topLeft,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => taps++,
                child: const SizedBox(key: ValueKey('menu'), width: 34, height: 34),
              ),
            ),
      ),
    ),
    Brightness.light,
  );
}

double panelLeft(WidgetTester tester) => tester.getTopLeft(find.byKey(const ValueKey('panel'))).dx;

void main() {
  // 手機 402 寬：抽屜 min(86vw, 340) = 340。
  const width = 340.0;

  testWidgets('從左緣往右拉：跟著手指走，拉過三分之一放開就打開', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(h.build());
    final gesture = await tester.startGesture(const Offset(6, 400));
    for (var i = 0; i < 10; i++) {
      await gesture.moveBy(const Offset(15, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    // 跟著手指：拉了 150（扣掉判斷方向的那一小段），抽屜露出差不多那麼多。
    expect(panelLeft(tester) + width * 1.02, inInclusiveRange(110, 160));
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(h.log, ['open']);
    expect(panelLeft(tester), 0);
  });

  testWidgets('拉一點點、慢慢放開：彈回去，不打開', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(h.build());
    final gesture = await tester.startGesture(const Offset(6, 400));
    for (var i = 0; i < 4; i++) {
      await gesture.moveBy(const Offset(15, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(h.log, isEmpty);
    expect(panelLeft(tester), lessThan(-width));
  });

  testWidgets('從左緣快速一甩：拉得不多也打開', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(h.build());
    await tester.flingFrom(const Offset(6, 400), const Offset(80, 0), 1500);
    await tester.pumpAndSettle();
    expect(h.log, ['open']);
  });

  testWidgets('不是從左緣開始的左右滑動不接；左緣的按鈕照樣點得到', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(h.build());
    await tester.dragFrom(const Offset(120, 400), const Offset(200, 0));
    await tester.pumpAndSettle();
    expect(h.log, isEmpty);
    await tester.tapAt(const Offset(17, 17));
    expect(h.taps, 1);
  });

  testWidgets('子頁有水平拖曳時，左緣仍可完整拉出抽屜；判定為拉出之後子頁不跟著拖', (tester) async {
    await phone(tester);
    final h = _Harness();
    var childDrags = 0;
    await tester.pumpWidget(
      h.build(
        content: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragUpdate: (_) => childDrags++,
          child: const SizedBox.expand(),
        ),
      ),
    );
    final gesture = await tester.startGesture(const Offset(12, 400));
    for (var i = 1; i <= 12; i++) {
      await gesture.moveTo(Offset(12 + 24.0 * i, 400));
      await tester.pump(const Duration(milliseconds: 16));
    }
    // 移出 10 就判定為拉出（比子頁的 touch slop 早）：子頁的水平拖曳退出，一次手勢只有抽屜在動（ui/swipe_lock.dart）。
    expect(childDrags, 0);
    expect(panelLeft(tester), greaterThan(-80));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(h.log, ['open']);
    expect(panelLeft(tester), 0);
  });

  testWidgets('拖過開啟門檻後反向甩回，以放手前的速度收回', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(h.build());
    final gesture = await tester.createGesture();
    await gesture.down(const Offset(12, 400), timeStamp: Duration.zero);
    for (var i = 1; i <= 8; i++) {
      await gesture.moveTo(Offset(12 + 34.0 * i, 400), timeStamp: Duration(milliseconds: i * 50));
      await tester.pump(const Duration(milliseconds: 50));
    }
    // 仍超過三分之一，但最近 40ms 的移動已經反向。
    for (var i = 1; i <= 4; i++) {
      await gesture.moveTo(Offset(284 - 21.0 * i, 400), timeStamp: Duration(milliseconds: 400 + i * 10));
      await tester.pump(const Duration(milliseconds: 10));
    }
    await gesture.up(timeStamp: const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(h.log, isEmpty);
    expect(panelLeft(tester), lessThan(-width));
  });

  testWidgets('左緣先垂直捲動後再向右不開啟，內部清單照常捲動', (tester) async {
    await phone(tester);
    final h = _Harness();
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      h.build(
        content: SingleChildScrollView(
          controller: scroll,
          child: const SizedBox(height: 2400, width: double.infinity),
        ),
      ),
    );
    final gesture = await tester.startGesture(const Offset(12, 400));
    // 判定為上下捲之後清單照 touch slop 接手（移過的那一段不算，從接手的位置跟著手指）。
    for (var i = 0; i < 3; i++) {
      await gesture.moveBy(const Offset(1, -30));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pump(const Duration(milliseconds: 100));
    await gesture.moveBy(const Offset(240, -20));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(50));
    expect(h.log, isEmpty);
    expect(panelLeft(tester), lessThan(-width));
  });

  testWidgets('拉過門檻後取消不會強制打開，下一次仍可從左緣拉出', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(h.build());
    final canceled = await tester.startGesture(const Offset(12, 400));
    await canceled.moveBy(const Offset(260, 0));
    await tester.pump();
    await canceled.cancel();
    await tester.pumpAndSettle();
    expect(h.log, isEmpty);
    expect(panelLeft(tester), lessThan(-width));
    await tester.dragFrom(const Offset(12, 400), const Offset(260, 0));
    await tester.pumpAndSettle();
    expect(h.log, ['open']);
  });

  testWidgets('第二指介入時取消開啟，放開不會把抽屜打開', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(h.build());
    final first = await tester.startGesture(const Offset(12, 400), pointer: 1);
    await first.moveBy(const Offset(200, 0));
    await tester.pump();
    final second = await tester.startGesture(const Offset(220, 450), pointer: 2);
    await second.moveBy(const Offset(40, 0));
    await first.moveBy(const Offset(80, 0));
    await first.up();
    await second.up();
    await tester.pumpAndSettle();
    expect(h.log, isEmpty);
    expect(panelLeft(tester), lessThan(-width));
  });

  testWidgets('打開時往左推回去；推一點點彈回', (tester) async {
    await phone(tester);
    final h = _Harness()..open = true;
    await tester.pumpWidget(h.build());
    await tester.pumpAndSettle();
    expect(panelLeft(tester), 0);
    await tester.timedDragFrom(const Offset(200, 400), const Offset(-40, 0), const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(h.log, isEmpty);
    expect(panelLeft(tester), 0);
    await tester.timedDragFrom(const Offset(200, 400), const Offset(-160, 0), const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(h.log, ['close']);
    expect(panelLeft(tester), lessThan(-width));
  });

  testWidgets('點遮罩收起；按鈕開關照舊是過場', (tester) async {
    await phone(tester);
    final h = _Harness()..open = true;
    await tester.pumpWidget(h.build());
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(380, 400));
    await tester.pumpAndSettle();
    expect(h.log, ['close']);
  });
}
