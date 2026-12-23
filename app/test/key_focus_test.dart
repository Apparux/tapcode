// 一般按鈕的鍵盤焦點（lib/ui/key_focus.dart）：Tab 的順序、Enter／空白鍵按下、滑鼠與手指點了不畫外框、鍵盤移到才畫，
// 按到別處時失焦；選單那一項包著的按鈕不另外拿焦點；輸入卡裡的按鈕點了，輸入框不失焦。
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart';
import 'package:tap_code/ui/menu_focus.dart';
import 'package:tap_code/ui/ui_scale.dart';

Widget _app(Widget child, {bool touch = false}) => MaterialApp(
  home: TapThemeScope(
    brightness: Brightness.light,
    child: UiScale(
      size: 14,
      touch: touch,
      child: Scaffold(body: Center(child: child)),
    ),
  ),
);

/// 現在拿著焦點的按鈕的名稱（焦點在 TapButton、TapTextButton 裡面）。
String? _focusedLabel() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return null;
  return context.findAncestorWidgetOfExactType<TapButton>()?.label ??
      context.findAncestorWidgetOfExactType<TapTextButton>()?.label;
}

/// 畫面上畫著焦點外框的按鈕有幾顆。
int _rings(WidgetTester tester) => tester
    .widgetList<CustomPaint>(find.byType(CustomPaint))
    .where((paint) => paint.foregroundPainter is FocusRingPainter)
    .length;

void main() {
  testWidgets('Tab 照畫面上的順序走過按鈕，停用的跳過，Shift+Tab 倒著走', (tester) async {
    final taps = <String>[];
    await tester.pumpWidget(
      _app(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TapButton(label: '甲', onPressed: () => taps.add('甲')),
                TapButton(label: '乙', onPressed: () => taps.add('乙')),
              ],
            ),
            const TapButton(label: '停用', onPressed: null),
            TapTextButton(label: '丙', onPressed: () => taps.add('丙')),
          ],
        ),
      ),
    );
    final order = <String?>[];
    for (var i = 0; i < 3; i += 1) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      order.add(_focusedLabel());
    }
    expect(order, ['甲', '乙', '丙']);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
    await tester.pump();
    expect(_focusedLabel(), '乙');
    expect(taps, isEmpty);
  });

  testWidgets('Enter 按下就點一下、按住重複；空白鍵按著是按下的樣子，放開才點', (tester) async {
    var count = 0;
    await tester.pumpWidget(_app(TapButton(label: '执行', onPressed: () => count += 1)));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_focusedLabel(), '执行');

    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    expect(count, 1);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    expect(count, 2);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    expect(count, 2);

    Decoration? face() => tester
        .widget<Container>(find.descendant(of: find.byType(TapButton), matching: find.byType(Container)).first)
        .decoration;
    final idle = face();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(count, 2, reason: '空白鍵按著時還沒點');
    // 按著的樣子：一般按鈕換成 --button-hover-bg 的底（跟滑鼠按著一樣）。
    expect(face(), isNot(idle));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(count, 3);
    // 帶 ⌘ 的 Enter 是快捷鍵，不按按鈕。
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    expect(count, 3);
  });

  testWidgets('滑鼠點了不拿焦點、不畫外框；鍵盤移到才畫，按下滑鼠就收起，按到別處失焦', (tester) async {
    var count = 0;
    await tester.pumpWidget(
      _app(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TapButton(label: '甲', onPressed: () => count += 1),
            const SizedBox(height: 80, width: 200),
            TapButton(label: '乙', onPressed: () {}),
          ],
        ),
      ),
    );
    // 元件測試的滑鼠是同一個裝置：一路用同一個手勢。
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: tester.getCenter(find.text('甲')));
    await gesture.down(tester.getCenter(find.text('甲')));
    await gesture.up();
    await tester.pump();
    expect(count, 1);
    expect(_focusedLabel(), isNull, reason: '滑鼠點按鈕不把焦點移過去');
    expect(_rings(tester), 0);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_focusedLabel(), '甲');
    expect(_rings(tester), 1, reason: '鍵盤移到才畫外框');

    // 在同一顆上按下滑鼠：焦點留著，外框收起（:focus-visible 不再成立）。
    await gesture.down(tester.getCenter(find.text('甲')));
    await tester.pump();
    expect(_focusedLabel(), '甲');
    expect(_rings(tester), 0);
    await gesture.up();
    await tester.pump();

    // 再按 Tab：鍵盤操作，外框回來。
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_focusedLabel(), '乙');
    expect(_rings(tester), 1);

    // 按在空白處：失焦，之後按 Enter 不會按到它。
    await gesture.down(tester.getTopLeft(find.byType(Scaffold)) + const Offset(5, 5));
    await gesture.up();
    await tester.pump();
    expect(_focusedLabel(), isNull);
    expect(_rings(tester), 0);
    await gesture.removePointer();
  });

  testWidgets('觸控點了不畫外框', (tester) async {
    await tester.pumpWidget(_app(TapButton(label: '甲', onPressed: () {}), touch: true));
    await tester.tap(find.text('甲'));
    await tester.pump();
    expect(_rings(tester), 0);
    expect(_focusedLabel(), isNull);
  });

  testWidgets('輸入框裡的按鈕（TextFieldTapRegion）點了輸入框不失焦；Tab 從輸入框移到按鈕', (tester) async {
    final field = FocusNode();
    addTearDown(field.dispose);
    var count = 0;
    await tester.pumpWidget(
      _app(
        SizedBox(
          width: 300,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(focusNode: field),
              TextFieldTapRegion(
                child: TapButton(label: '附加', onPressed: () => count += 1),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(field.hasPrimaryFocus, isTrue);
    await tester.tap(find.text('附加'), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(count, 1);
    expect(field.hasPrimaryFocus, isTrue, reason: '點輸入卡裡的按鈕，輸入框照舊拿著焦點');
    expect(_rings(tester), 0);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_focusedLabel(), '附加');
    expect(_rings(tester), 1);
  });

  testWidgets('選單那一項包著的按鈕不另外拿焦點（Tab 只停一次）', (tester) async {
    await tester.pumpWidget(
      _app(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            MenuItemFocus(
              role: MenuRole.action,
              onTap: () {},
              builder: (focused) => FocusRing(
                on: focused,
                child: TapButton(label: '确认', onPressed: () {}),
              ),
            ),
            TapButton(label: '之后', onPressed: () {}),
          ],
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus, isA<MenuItemNode>());
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_focusedLabel(), '之后');
  });

  testWidgets('外框的樣子：品牌色 55%、2 寬、離邊 2，圓角跟著按鈕；設定的列畫在裡面', (tester) async {
    final unit = 13 / 14;
    final outside = FocusRingPainter(const Color(0xff000000), radius: 8 * unit, unit: unit);
    expect(outside.width, 2);
    expect(outside.offset, 2);
    final inside = FocusRingPainter(const Color(0xff000000), radius: 0, unit: unit, offset: -2);
    expect(inside.offset, -2);
    expect(TapColors.light.focusRing.toARGB32(), 0x8c5f56de);
    expect(TapColors.dark.focusRing.toARGB32(), 0x8c9499fa);
  });
}
