// 手機上的「一頁」（ui/page_sheet.dart）：點頁面的空白處收起鍵盤（網頁端點了輸入框以外的地方，輸入框就失去焦點），
// 點輸入框本身、按鈕不受影響。
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/page_sheet.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;

const _surface = ValueKey('gesture-sheet-surface');

Future<NavigatorState> _openGestureSheet(WidgetTester tester, {bool blocked = false, ValueChanged<bool>? onPop}) async {
  await phone(tester);
  await tester.pumpWidget(
    wrap(
      Builder(
        builder: (context) => GestureDetector(
          onTap: () => showPageSheet<void>(
            context,
            title: '阻尼测试',
            builder: (_) => PopScope<void>(
              canPop: !blocked,
              onPopInvokedWithResult: (didPop, _) => onPop?.call(didPop),
              child: const SizedBox.expand(key: _surface),
            ),
          ),
          child: const Text('打开'),
        ),
      ),
      Brightness.light,
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
  return tester.state<NavigatorState>(find.byType(Navigator).first);
}

void main() {
  testWidgets('進場途中重新抓住頁面，線性接手不跳動位置', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => GestureDetector(
            onTap: () => showPageSheet<void>(
              context,
              title: '阻尼测试',
              builder: (_) => const SizedBox.expand(key: _surface),
            ),
            child: const Text('打开'),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 65));
    final before = tester.getTopLeft(find.byKey(_surface)).dx;
    expect(before, greaterThan(5));
    final gesture = await tester.startGesture(Offset(before + 20, 400));
    await gesture.moveBy(const Offset(80, 0), timeStamp: const Duration(milliseconds: 100));
    await tester.pump();
    expect(tester.getTopLeft(find.byKey(_surface)).dx - before, closeTo(80, 0.5));
    await gesture.cancel();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.byKey(_surface)).dx, closeTo(0, 0.1));
  });

  testWidgets('返回頁面拖動一比一，取消後回彈並結束導覽手勢', (tester) async {
    final navigator = await _openGestureSheet(tester);
    final start = tester.getTopLeft(find.byKey(_surface)).dx;
    final gesture = await tester.startGesture(const Offset(20, 400));
    await gesture.moveBy(const Offset(120, 0), timeStamp: const Duration(milliseconds: 120));
    await tester.pump();
    expect(tester.getTopLeft(find.byKey(_surface)).dx - start, closeTo(120, 0.5));
    expect(navigator.userGestureInProgress, isTrue);
    await gesture.cancel();
    await tester.pump();
    expect(navigator.userGestureInProgress, isTrue);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.byKey(_surface)).dx, closeTo(start, 0.1));
    expect(navigator.userGestureInProgress, isFalse);
    expect(navigator.canPop(), isTrue);
  });

  testWidgets('放手前反向甩動會回彈，不再以整段平均速度關閉', (tester) async {
    final navigator = await _openGestureSheet(tester);
    final gesture = await tester.startGesture(const Offset(20, 400));
    for (var index = 1; index <= 8; index++) {
      await gesture.moveTo(Offset(20 + 32.0 * index, 400), timeStamp: Duration(milliseconds: index * 80));
      await tester.pump(const Duration(milliseconds: 80));
    }
    for (var index = 1; index <= 4; index++) {
      await gesture.moveBy(const Offset(-20, 0), timeStamp: Duration(milliseconds: 640 + index * 10));
      await tester.pump(const Duration(milliseconds: 10));
    }
    await gesture.up(timeStamp: const Duration(milliseconds: 685));
    await tester.pumpAndSettle();
    expect(find.byKey(_surface), findsOneWidget);
    expect(tester.getTopLeft(find.byKey(_surface)).dx, closeTo(0, 0.1));
    expect(navigator.userGestureInProgress, isFalse);
  });

  testWidgets('禁止返回的頁面先回彈，回報未關閉且不留下手勢鎖', (tester) async {
    final attempts = <bool>[];
    final navigator = await _openGestureSheet(tester, blocked: true, onPop: attempts.add);
    await tester.dragFrom(const Offset(20, 400), const Offset(270, 0));
    await tester.pumpAndSettle();
    expect(attempts, [false]);
    expect(find.byKey(_surface), findsOneWidget);
    expect(tester.getTopLeft(find.byKey(_surface)).dx, closeTo(0, 0.1));
    expect(navigator.userGestureInProgress, isFalse);
  });

  testWidgets('點頁面的空白處收起鍵盤，點輸入框與按鈕不收', (tester) async {
    await phone(tester);
    final focus = FocusNode();
    addTearDown(focus.dispose);
    var pressed = 0;
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => GestureDetector(
            onTap: () => showPageSheet<void>(
              context,
              title: '测试',
              builder: (_) => Column(
                children: [
                  CupertinoTextField(focusNode: focus),
                  GestureDetector(
                    onTap: () => pressed++,
                    child: const SizedBox(width: 120, height: 40, child: Text('按钮')),
                  ),
                  const SizedBox(height: 400),
                ],
              ),
            ),
            child: const Text('打开'),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CupertinoTextField));
    await tester.pump();
    expect(focus.hasFocus, isTrue);
    // 按鈕自己的點按優先：照樣按得到，焦點不動。
    await tester.tap(find.text('按钮'));
    await tester.pump();
    expect(pressed, 1);
    expect(focus.hasFocus, isTrue);
    await tester.tapAt(const Offset(200, 600));
    await tester.pump();
    expect(focus.hasFocus, isFalse);
  });
}
