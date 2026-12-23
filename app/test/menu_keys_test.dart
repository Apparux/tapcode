// 選單的鍵盤（ui/menu_focus.dart 接在 context_menu.dart、drop_menu.dart，對應 web/src/ContextMenu.tsx 的 focus、move、
// onKeyDown 與 DropMenu 換層時的焦點）：電腦上右鍵選單一打開焦點就在第一項，上下鍵在項目間移動（到底繞回另一端），Enter
// 執行、Tab 收起，用鍵盤移到的那一項是淡灰底（滑鼠打開時沒有）；確認時焦點在「取消」；收起後焦點回到打開前的輸入框；視窗
// 大小變了收起；觸控不搬焦點。從按鈕拉出的選單打開時焦點留在原處，換到下一層時移進去（Tab 在項目間移動、畫出外框）；照
// 右鍵選單畫的（contextMenu）一打開就在第一項、上下鍵移動、位置照網頁端。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/git_menus.dart' show GitMenuItem;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/context_menu.dart';
import 'package:tap_code/ui/drop_menu.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/menu_focus.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;

/// 一頁：中間一個輸入框（打開選單前焦點在這裡），[child] 放在左上角。
Widget _app(Widget child, {required FocusNode input, bool touch = false}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: touch,
    child: TapThemeScope(brightness: Brightness.light, child: child!),
  ),
  home: Material(
    child: Stack(
      children: [
        Positioned(left: 40, top: 40, child: child),
        Positioned(left: 400, top: 400, width: 300, child: TextField(focusNode: input)),
      ],
    ),
  ),
);

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 有焦點的那一項寫的字（不是選單裡的項目時 null）。
String? _focused(WidgetTester tester) {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null || FocusManager.instance.primaryFocus is! MenuItemNode) return null;
  final texts = find.descendant(
    of: find.byElementPredicate((element) => element == context),
    matching: find.byType(Text),
  );
  return texts.evaluate().isEmpty ? null : tester.widget<Text>(texts.first).data;
}

/// 右鍵選單裡那一項的底色（淡灰底是滑過或用鍵盤移到）。
Color? _rowColor(WidgetTester tester, String label) {
  final box = tester.widget<Container>(find.ancestor(of: find.text(label), matching: find.byType(Container)).first);
  return (box.decoration as BoxDecoration?)?.color;
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

List<MenuEntry> _entries(List<String> ran) => [
  MenuEntry(id: 'a', label: '第一项', icon: TapIcon.copy, run: () => ran.add('a')),
  MenuEntry(id: 'b', label: '第二项', icon: TapIcon.eye, run: () => ran.add('b')),
  MenuEntry(id: 'c', label: '第三项', icon: TapIcon.pencil, run: () => ran.add('c')),
];

void main() {
  testWidgets('右鍵選單：打開時焦點在第一項（沒有底色）；上下鍵移動、到底繞回，移到的淡灰底；Enter 執行；收起後焦點回到輸入框', (tester) async {
    await _desktop(tester);
    final input = FocusNode();
    final ran = <String>[];
    late BuildContext page;
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) {
            page = context;
            return const SizedBox(width: 10, height: 10);
          },
        ),
        input: input,
      ),
    );
    input.requestFocus();
    await tester.pump();
    showContextMenu(page, x: 100, y: 100, items: _entries(ran));
    await _settle(tester);
    expect(_focused(tester), '第一项');
    expect(input.hasFocus, isFalse);
    expect(_rowColor(tester, '第一项'), isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(_focused(tester), '第二项');
    final muted = TapTheme.colorsOf(tester.element(find.text('第二项'))).muted;
    expect(_rowColor(tester, '第二项'), muted);
    expect(_rowColor(tester, '第一项'), isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(_focused(tester), '第三项');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(_focused(tester), '第一项');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(ran, ['c']);
    expect(find.text('第三项'), findsNothing);
    expect(input.hasFocus, isTrue);
  });

  testWidgets('右鍵選單：Tab、Esc 收起；視窗大小變了收起', (tester) async {
    await _desktop(tester);
    final input = FocusNode();
    late BuildContext page;
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) {
            page = context;
            return const SizedBox(width: 10, height: 10);
          },
        ),
        input: input,
      ),
    );
    showContextMenu(page, x: 100, y: 100, items: _entries([]));
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await _settle(tester);
    expect(find.text('第一项'), findsNothing);
    showContextMenu(page, x: 100, y: 100, items: _entries([]));
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _settle(tester);
    expect(find.text('第一项'), findsNothing);
    showContextMenu(page, x: 100, y: 100, items: _entries([]));
    await _settle(tester);
    expect(find.text('第一项'), findsOneWidget);
    tester.view.physicalSize = const Size(1200, 800);
    await _settle(tester);
    await _settle(tester);
    expect(find.text('第一项'), findsNothing);
  });

  testWidgets('右鍵選單的確認：焦點在「取消」，Enter 回到清單、焦點放回第一項；Tab 收起（網頁端 Tab 一律收起）', (tester) async {
    await _desktop(tester);
    final input = FocusNode();
    final ran = <String>[];
    late BuildContext page;
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) {
            page = context;
            return const SizedBox(width: 10, height: 10);
          },
        ),
        input: input,
      ),
    );
    void open() => showContextMenu(
      page,
      x: 100,
      y: 100,
      items: [
        ..._entries(ran),
        MenuEntry(
          id: 'end',
          label: '结束…',
          icon: TapIcon.power,
          danger: const MenuDanger(confirm: '结束这个进程？', action: '结束进程'),
          run: () => ran.add('end'),
        ),
      ],
    );
    open();
    await _settle(tester);
    // 危險的排在最後：上鍵從第一項繞到它。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(find.text('结束这个进程？'), findsOneWidget);
    expect(_focused(tester), '取消');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(find.text('结束这个进程？'), findsNothing);
    expect(_focused(tester), '第一项');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await _settle(tester);
    expect(find.text('结束这个进程？'), findsNothing);
    expect(ran, isEmpty);
    // 確認鍵 0.6 秒後按得下（滑鼠）。
    open();
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.text('结束进程'), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(ran, ['end']);
  });

  testWidgets('觸控時打開右鍵選單不搬焦點（螢幕鍵盤不收起）', (tester) async {
    tester.view.physicalSize = const Size(402 * 3, 874 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final input = FocusNode();
    late BuildContext page;
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) {
            page = context;
            return const SizedBox(width: 10, height: 10);
          },
        ),
        input: input,
        touch: true,
      ),
    );
    input.requestFocus();
    await tester.pump();
    showContextMenu(page, x: 100, y: 100, items: _entries([]));
    await _settle(tester);
    expect(input.hasFocus, isTrue);
    expect(_focused(tester), isNull);
  });

  testWidgets('從按鈕拉出的選單：打開時焦點留在原處；換到下一層時移到第一項，焦點在選單裡；Tab 移到下一項畫外框；Esc 收起後回到輸入框', (tester) async {
    await _desktop(tester);
    final input = FocusNode();
    await tester.pumpWidget(
      _app(
        DropMenu(
          anchor: (open, toggle) => GestureDetector(onTap: toggle, child: const Text('打开')),
          builder: (context, levels) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DropItem(
                icon: TapIcon.appWindow,
                label: '下一层',
                chevron: true,
                onTap: () => levels.push(
                  DropLevel(
                    title: '一层',
                    builder: (context, levels) => Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        DropItem(icon: TapIcon.copy, label: '甲', onTap: () {}),
                        DropItem(icon: TapIcon.eye, label: '乙', onTap: () {}),
                      ],
                    ),
                  ),
                ),
              ),
              DropItem(icon: TapIcon.settings, label: '设置', onTap: () {}),
            ],
          ),
        ),
        input: input,
      ),
    );
    input.requestFocus();
    await tester.pump();
    await tester.tap(find.text('打开'), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(find.text('下一层'), findsOneWidget);
    expect(input.hasFocus, isTrue);
    expect(MenuFocus.holds(FocusManager.instance.primaryFocus?.context), isFalse);
    await tester.tap(find.text('下一层'), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(_focused(tester), '甲');
    expect(MenuFocus.holds(FocusManager.instance.primaryFocus?.context), isTrue);
    // 用滑鼠換的層：焦點在第一項，看不出來（沒有外框）。
    Finder ring(String label) => find.ancestor(of: find.text(label), matching: find.byType(FocusRing));
    expect(tester.widget<FocusRing>(ring('甲')).on, isFalse);
    // 從按鈕拉出的選單照網頁端不接方向鍵；Tab 移到下一項，畫出外框。
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_focused(tester), '乙');
    expect(tester.widget<FocusRing>(ring('乙')).on, isTrue);
    // Esc 回上一層（焦點本來在選單裡：放回第一項），再按一次收起，焦點回到輸入框。
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _settle(tester);
    expect(_focused(tester), '下一层');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _settle(tester);
    expect(find.text('下一层'), findsNothing);
    expect(input.hasFocus, isTrue);
  });

  testWidgets('照右鍵選單畫的選單：從按鈕打開時在按鈕右下角往左 4、往下 4，放不下翻到左邊；一打開焦點就在第一項，上下鍵移動', (tester) async {
    await _desktop(tester);
    final input = FocusNode();
    final picked = <String>[];
    await tester.pumpWidget(
      _app(
        DropMenu(
          contextMenu: true,
          anchor: (open, toggle) => GestureDetector(
            onTap: toggle,
            child: const SizedBox(width: 26, height: 26, child: Text('⋯')),
          ),
          builder: (context, levels) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              GitMenuItem(icon: TapIcon.copy, label: '复制哈希', onTap: () => levels.choose(() => picked.add('copy'))),
              GitMenuItem(icon: TapIcon.tag, label: '新建标签…', onTap: () => levels.choose(() => picked.add('tag'))),
            ],
          ),
        ),
        input: input,
      ),
    );
    final anchor = tester.getRect(find.text('⋯'));
    await tester.tap(find.text('⋯'), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    // 選單的框：有陰影的那一個 Container。
    final menu = tester.getRect(
      find
          .ancestor(
            of: find.text('复制哈希'),
            matching: find.byWidgetPredicate(
              (widget) => widget is Container && (widget.decoration as BoxDecoration?)?.boxShadow != null,
            ),
          )
          .first,
    );
    // 電腦版右鍵選單最窄 192。
    expect(menu.left, closeTo(anchor.right - 4, 0.6));
    expect(menu.top, closeTo(anchor.bottom + 4, 0.6));
    expect(menu.width, greaterThanOrEqualTo(192 - 0.01));
    expect(_focused(tester), '复制哈希');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(_focused(tester), '新建标签…');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(picked, ['tag']);
    expect(find.text('复制哈希'), findsNothing);
  });

  testWidgets('照右鍵選單畫、自己畫的一層（網頁端 render）：Tab 在項目之間往下、Shift+Tab 往上，移出兩端收起；只列項目的一層 Tab 收起', (tester) async {
    await _desktop(tester);
    final input = FocusNode();
    await tester.pumpWidget(
      _app(
        DropMenu(
          contextMenu: true,
          rootForm: true,
          anchor: (open, toggle) => GestureDetector(
            onTap: toggle,
            child: const SizedBox(width: 26, height: 26, child: Text('推')),
          ),
          builder: (context, levels) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              GitMenuItem(icon: TapIcon.arrowUpFromLine, label: '推送 1 个提交', onTap: () {}),
              GitMenuItem(
                label: '其他推送方式…',
                separated: true,
                chevron: true,
                onTap: () => levels.push(
                  DropLevel(
                    title: '其他推送方式',
                    builder: (context, levels) => GitMenuItem(label: '强制推送…', danger: true, onTap: () {}),
                  ),
                ),
              ),
            ],
          ),
        ),
        input: input,
      ),
    );
    input.requestFocus();
    await tester.pump();
    Future<void> open() async {
      await tester.tap(find.text('推'), kind: PointerDeviceKind.mouse);
      await _settle(tester);
    }

    // 網頁端（git-keys.mjs）：推送那一層 Tab 從「推送 1 个提交」移到「其他推送方式…」，選單還開著；再按 Tab 焦點移出頁面、
    // 選單收起。
    await open();
    expect(_focused(tester), '推送 1 个提交');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_focused(tester), '其他推送方式…');
    expect(find.text('推送 1 个提交'), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(_focused(tester), '推送 1 个提交');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await _settle(tester);
    expect(find.text('推送 1 个提交'), findsNothing);
    expect(input.hasFocus, isTrue, reason: '收起後焦點回到打開前的地方');
    // Shift+Tab 移出第一項也收起。
    await open();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await _settle(tester);
    expect(find.text('推送 1 个提交'), findsNothing);
    // 推進去的「其他推送方式」只列項目（網頁端的 items）：Tab 一按就收起。
    await open();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(_focused(tester), '其他推送方式…');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(find.text('强制推送…'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await _settle(tester);
    expect(find.text('强制推送…'), findsNothing);
  });
}
