// 對話裡的「复制为图片」與「这一轮的用量」小框遇到捲動（lib/ui/anchor_follow.dart；對應網頁端
// web/src/anchorFollow.ts）：程式調整捲動位置時不收，小框同一格跟著按鈕；按鈕捲出可視範圍、滾輪（使用者自己捲）、按了會
// 捲動的鍵之後的捲動才收起。以前一有捲動就收起：剛打開會話時清單還在校正位置，點下去一秒左右就自己收起。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart' show TurnItem, TurnTokens;
import 'package:tap_code/pages/session/share_image_menu.dart';
import 'package:tap_code/pages/session/turn_stats.dart';

import 'login_test.dart' show phone, wrap;
import 'share_image_test.dart' show FakeShare, blank;

/// 一段可以捲的對話：按鈕在內容的 600（一開始在畫面上 600–640），上下都還有東西；按鈕旁邊一個拿得到焦點的元件
/// （[focus]，按 PageDown 時捲的是這個清單）。
Widget _list(ScrollController controller, Widget anchor, {FocusNode? focus}) => ListView(
  controller: controller,
  children: [
    const SizedBox(height: 600),
    SizedBox(
      height: 40,
      child: Row(
        children: [
          SizedBox(width: 40, height: 40, child: anchor),
          if (focus != null) Focus(focusNode: focus, child: const SizedBox(width: 40, height: 40)),
        ],
      ),
    ),
    const SizedBox(height: 1200),
  ],
);

/// 「复制为图片」掛在清單裡的按鈕上，打開著（桌面寬度以錨點浮層呈現；手機端改為底部 Sheet，無需跟隨捲動）。
Future<(ValueNotifier<bool>, ScrollController)> _share(WidgetTester tester, {FocusNode? focus}) async {
  final fake = FakeShare(await blank(tester));
  final open = ValueNotifier(true);
  final controller = ScrollController();
  addTearDown(controller.dispose);
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    wrap(
      ValueListenableBuilder(
        valueListenable: open,
        builder: (context, on, _) => _list(
          controller,
          ShareImageMenu(
            open: on,
            share: fake.share,
            turn: 'turn',
            onDone: (_) {},
            onClose: () => open.value = false,
            child: const SizedBox.expand(),
          ),
          focus: focus,
        ),
      ),
      Brightness.light,
    ),
  );
  // 下一格才打開（_sync），再下一格開始畫（計時器），畫好了再一格。
  await tester.pump();
  await tester.pump();
  await tester.pump();
  await tester.pumpAndSettle();
  expect(find.text('复制为图片'), findsOneWidget);
  return (open, controller);
}

/// 小框（「复制为图片」那一塊）在畫面上的位置。
Rect _menu(WidgetTester tester) => tester.getRect(find.bySemanticsLabel('复制为图片').first);

/// 滑鼠滾輪在畫面上那一點往下捲（小框外面、清單上面）。
Future<void> _wheel(WidgetTester tester, Offset at) async {
  final pointer = TestPointer(1, PointerDeviceKind.mouse);
  await tester.sendEventToBinding(pointer.hover(at));
  await tester.sendEventToBinding(pointer.scroll(const Offset(0, 60)));
  await tester.pump();
}

void main() {
  testWidgets('「复制为图片」：程式捲動、按鈕還看得到時不收，小框同一格跟著按鈕', (tester) async {
    final (open, controller) = await _share(tester);
    final before = _menu(tester);
    controller.jumpTo(30);
    await tester.pump();
    expect(open.value, isTrue);
    expect(_menu(tester).top, moreOrLessEquals(before.top - 30, epsilon: 0.01));
    // 程式動畫捲過去（回到最新、跳到某一輪那種）：一樣不收（捲到 40：小框還放得下在按鈕上方）。
    controller.animateTo(40, duration: const Duration(milliseconds: 200), curve: Curves.linear);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(open.value, isTrue);
    expect(_menu(tester).top, moreOrLessEquals(before.top - 40, epsilon: 0.01));
  });

  testWidgets('「复制为图片」：程式把按鈕捲出可視範圍就收起（那一項還留在清單的快取裡）', (tester) async {
    final (open, controller) = await _share(tester);
    controller.jumpTo(700);
    // 捲動的通知在排版之前：這一格排好了才量得到按鈕已經在上面。
    await tester.pump();
    expect(open.value, isFalse);
  });

  testWidgets('「复制为图片」：滾輪捲動對話（使用者自己捲）就收起', (tester) async {
    final (open, _) = await _share(tester);
    await _wheel(tester, const Offset(200, 780));
    expect(open.value, isFalse);
  });

  testWidgets('「复制为图片」：焦點在對話裡按 PageDown（鍵盤捲動）就收起；在小框外面按別的鍵不收', (tester) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final (open, controller) = await _share(tester, focus: focus);
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.pump();
    expect(open.value, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(controller.offset, greaterThan(0));
    expect(open.value, isFalse);
  });

  testWidgets('「这一轮的用量」：程式捲動不收、跟著按鈕；滾輪收起', (tester) async {
    final open = ValueNotifier(true);
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final item = TurnItem(
      key: 't',
      ms: 83000,
      cost: 0.07,
      tokens: TurnTokens(input: 1200, output: 800, cacheRead: 40000, cacheWrite: 3000, replies: 3),
    );
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        ValueListenableBuilder(
          valueListenable: open,
          builder: (context, on, _) => _list(
            controller,
            TurnStatsMenu(open: on, item: item, onClose: () => open.value = false, child: const SizedBox.expand()),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();
    final box = find.bySemanticsLabel('这一轮的用量').first;
    final before = tester.getRect(box);
    controller.jumpTo(30);
    await tester.pump();
    expect(open.value, isTrue);
    expect(tester.getRect(box).top, moreOrLessEquals(before.top - 30, epsilon: 0.01));
    await _wheel(tester, const Offset(200, 780));
    expect(open.value, isFalse);
  });
}
