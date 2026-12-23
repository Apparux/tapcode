// 鍵盤上方的「完成」那一列（ui/keyboard_bar.dart）：鍵盤開著才有，點了收起鍵盤；底下的頁面看到的鍵盤高度加上它的高；
// 焦點在網頁框裡時鍵盤是網頁的，不加這一列。
// 與推入的頁面往右滑退出時多一根手指碰到畫面（ui/page_sheet.dart）：導覽器的「手勢進行中」要結束，之後照樣點得到。
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/keyboard_bar.dart';
import 'package:tap_code/ui/page_sheet.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;

void main() {
  testWidgets('鍵盤開著才有「收起键盘」，點了輸入框失去焦點；頁面看到的鍵盤高度多一列的高', (tester) async {
    await phone(tester);
    final focus = FocusNode();
    addTearDown(focus.dispose);
    double? seen;
    Widget app(double keyboard) => wrap(
      MediaQuery(
        data: MediaQueryData(
          size: const Size(402, 874),
          viewInsets: EdgeInsets.only(bottom: keyboard),
        ),
        child: KeyboardBar(
          enabled: true,
          child: Builder(
            builder: (context) {
              seen = MediaQuery.viewInsetsOf(context).bottom;
              return Align(
                alignment: Alignment.topCenter,
                child: CupertinoTextField(focusNode: focus),
              );
            },
          ),
        ),
      ),
      Brightness.light,
    );
    await tester.pumpWidget(app(0));
    expect(find.bySemanticsLabel('收起键盘'), findsNothing);
    expect(seen, 0);
    await tester.tap(find.byType(CupertinoTextField));
    await tester.pumpWidget(app(300));
    expect(focus.hasFocus, isTrue);
    expect(seen, 300 + keyboardBarHeight);
    // 這一列貼在鍵盤上面、靠右。
    final rect = tester.getRect(find.bySemanticsLabel('收起键盘'));
    expect(rect.bottom, 874 - 300);
    expect(rect.right, 402);
    await tester.tap(find.bySemanticsLabel('收起键盘'));
    await tester.pump();
    expect(focus.hasFocus, isFalse);
  });

  testWidgets('焦點在網頁框裡（ForeignKeyboard）時鍵盤是網頁的：不加「收起键盘」，頁面看到的就是鍵盤的高', (tester) async {
    await phone(tester);
    final field = FocusNode();
    final frame = FocusNode();
    addTearDown(field.dispose);
    addTearDown(frame.dispose);
    double? seen;
    Widget app(double keyboard) => wrap(
      MediaQuery(
        data: MediaQueryData(
          size: const Size(402, 874),
          viewInsets: EdgeInsets.only(bottom: keyboard),
        ),
        child: KeyboardBar(
          enabled: true,
          child: Builder(
            builder: (context) {
              seen = MediaQuery.viewInsetsOf(context).bottom;
              return Column(
                children: [
                  CupertinoTextField(focusNode: field),
                  // 平台視圖在 iOS 上拿到焦點時，焦點落在它自己的 FocusNode（UiKitView 裡的 Focus）。
                  ForeignKeyboard(
                    child: Focus(focusNode: frame, child: const SizedBox(width: 200, height: 200)),
                  ),
                ],
              );
            },
          ),
        ),
      ),
      Brightness.light,
    );
    // 直接點網頁裡的輸入框：iOS 不通知 Flutter，焦點不動，鍵盤升起時焦點不在 App 的輸入元件上。
    await tester.pumpWidget(app(0));
    await tester.pumpWidget(app(150));
    await tester.pumpWidget(app(300));
    expect(find.bySemanticsLabel('收起键盘'), findsNothing);
    expect(seen, 300);
    await tester.pumpWidget(app(0));
    // 先點 App 的輸入框、再點網頁裡的：引擎通知 viewFocused，焦點移到平台視圖自己的節點（在 ForeignKeyboard 裡面）。
    frame.requestFocus();
    await tester.pumpWidget(app(300));
    expect(frame.hasFocus, isTrue);
    expect(find.bySemanticsLabel('收起键盘'), findsNothing);
    expect(seen, 300);
    // 換到 App 自己的輸入框：照常有這一列。
    await tester.tap(find.byType(CupertinoTextField));
    await tester.pump();
    expect(field.hasFocus, isTrue);
    expect(find.bySemanticsLabel('收起键盘'), findsOneWidget);
    expect(seen, 300 + keyboardBarHeight);
    // 再點回網頁框：這一列拿掉。
    frame.requestFocus();
    await tester.pump();
    expect(find.bySemanticsLabel('收起键盘'), findsNothing);
    expect(seen, 300);
    // 鍵盤收到零之後再點 App 的輸入框：照常有這一列。
    await tester.pumpWidget(app(0));
    await tester.tap(find.byType(CupertinoTextField));
    await tester.pumpWidget(app(300));
    expect(find.bySemanticsLabel('收起键盘'), findsOneWidget);
    expect(seen, 300 + keyboardBarHeight);
  });

  testWidgets('往右滑退出一頁時又有手指碰到畫面：放手後手勢結束，底下的按鈕照樣點得到', (tester) async {
    await phone(tester);
    var opened = 0;
    late NavigatorState navigator;
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) {
            navigator = Navigator.of(context);
            return GestureDetector(
              onTap: () {
                opened++;
                showPageSheet<void>(context, title: '测试', builder: (_) => const SizedBox(height: 600));
              },
              child: const Text('打开'),
            );
          },
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    // 第一根手指往右拖到一半，第二根手指碰到畫面又放開，再放開第一根。
    final first = await tester.startGesture(const Offset(40, 400), pointer: 1);
    await first.moveBy(const Offset(60, 0));
    await first.moveBy(const Offset(200, 0));
    expect(navigator.userGestureInProgress, isTrue);
    final second = await tester.startGesture(const Offset(300, 700), pointer: 2);
    await second.up();
    await first.up();
    await tester.pumpAndSettle();
    expect(navigator.userGestureInProgress, isFalse);
    expect(find.text('测试'), findsNothing);
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(opened, 2);
  });
}
