// 電腦版頂欄的「对话｜终端」切換條（pages/session/topbar.dart 的 _ViewSwitch）：選中的格與讀屏、切換時版面不動只有底塊滑、
// 減少動態效果、鍵盤操作、自訂主題的顏色，以及沒有外框時照舊是圖示。
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/pages/session/topbar.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/glyph.dart';
import 'package:tap_code/ui/notch_frame.dart';
import 'package:tap_code/ui/ui_scale.dart';

const _tone = (chrome: Color(0xfff0eee6), page: Color(0xfffaf9f5), line: Color(0xffd0d0d0));

/// 頂欄（1280 寬、滑鼠操作）；[tone] 是 null 時是沒有外框的主題。傳回換過的分頁。
Future<List<StageView>> _show(
  WidgetTester tester, {
  NotchTone? tone = _tone,
  Brightness brightness = Brightness.light,
  bool still = false,
}) async {
  tester.view.physicalSize = const Size(1280, 200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final picked = <StageView>[];
  var view = StageView.chat;
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: still),
        child: UiScale(
          touch: false,
          child: TapThemeScope(brightness: brightness, child: child!),
        ),
      ),
      home: NotchFrame(
        tone: tone,
        side: 0,
        active: 'a',
        child: NotchPage(
          bar: 46 * desktopPx,
          color: _tone.page,
          child: Align(
            alignment: Alignment.topCenter,
            child: StatefulBuilder(
              builder: (context, setState) => Topbar(
                title: '',
                state: GlyphState.running,
                link: Link.online,
                subtitle: '',
                waiting: 0,
                onMenu: null,
                onInspector: () {},
                onMore: () {},
                inspectorOpen: false,
                view: view,
                onView: (next) {
                  picked.add(next);
                  setState(() => view = next);
                },
                tabs: const SizedBox(),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return picked;
}

final _switch = find.bySemanticsLabel('显示方式');
final _thumb = find.descendant(
  of: find.descendant(of: _switch, matching: find.byType(AnimatedSlide)),
  matching: find.byType(DecoratedBox),
);

BoxDecoration _paint(WidgetTester tester) => tester.widget<DecoratedBox>(_thumb).decoration as BoxDecoration;

BoxDecoration _track(WidgetTester tester) =>
    tester.widget<Container>(find.descendant(of: _switch, matching: find.byType(Container)).first).decoration!
        as BoxDecoration;

/// 底塊外面那一圈細邊（不模糊的那一層）。
Iterable<BoxShadow> _ring(WidgetTester tester) => _paint(tester).boxShadow!.where((each) => each.blurRadius == 0);

Rect _cell(WidgetTester tester, String label) => tester.getRect(find.bySemanticsLabel(label));

void _expectSelected(WidgetTester tester, String on, String off) {
  expect(
    tester.getSemantics(find.bySemanticsLabel(on)),
    isSemantics(isButton: true, isSelected: true, hasSelectedState: true, hasTapAction: true, label: on),
  );
  expect(
    tester.getSemantics(find.bySemanticsLabel(off)),
    isSemantics(isButton: true, isSelected: false, hasSelectedState: true, hasTapAction: true, label: off),
  );
  final c = TapTheme.colorsOf(tester.element(_switch));
  TextStyle style(String label) => tester.widget<Text>(find.text(label).last).style!;
  expect(style(on).color, c.fg);
  expect(style(on).fontWeight, tapWeight(FontWeight.w600));
  expect(style(off).color, c.mutedFg);
  expect(style(off).fontWeight, tapWeight(FontWeight.w400));
}

void main() {
  testWidgets('点击后选中另一格，读屏状态跟着变；尺寸为 28 与 24', (tester) async {
    final picked = await _show(tester);
    _expectSelected(tester, '对话', '终端');
    expect(tester.getSize(_switch).height, closeTo(28 * desktopPx, 0.01));
    expect(tester.getSize(_thumb).height, closeTo(24 * desktopPx, 0.01));

    await tester.tap(find.bySemanticsLabel('终端'));
    await tester.pumpAndSettle();
    expect(picked, [StageView.terminal]);
    _expectSelected(tester, '终端', '对话');
  });

  testWidgets('切换时两格与右侧按钮都不移动，只有底块滑到另一格', (tester) async {
    await _show(tester);
    List<Rect> still() => [
      tester.getRect(_switch),
      _cell(tester, '对话'),
      _cell(tester, '终端'),
      tester.getRect(find.bySemanticsLabel('更多操作')),
    ];
    final before = still();
    expect(before[1].width, closeTo(before[2].width, 0.01));
    expect(tester.getRect(_thumb), rectMoreOrLessEquals(before[1], epsilon: 0.01));

    await tester.tap(find.bySemanticsLabel('终端'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    final moving = tester.getRect(_thumb);
    expect(moving.left, greaterThan(before[1].left));
    expect(moving.left, lessThan(before[2].left));
    expect(still(), before);

    await tester.pump(const Duration(milliseconds: 150));
    expect(tester.getRect(_thumb), rectMoreOrLessEquals(before[2], epsilon: 0.01));
    expect(still(), before);
  });

  testWidgets('减少动态效果时直接切换，没有动画', (tester) async {
    await _show(tester, still: true);
    await tester.tap(find.bySemanticsLabel('终端'));
    await tester.pump();
    expect(tester.getRect(_thumb), rectMoreOrLessEquals(_cell(tester, '终端'), epsilon: 0.01));
    await tester.pump();
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('键盘：Tab 依次停在两格，Enter 切换', (tester) async {
    final picked = await _show(tester);
    var at = '';
    for (var i = 0; i < 12 && at != '终端'; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final focused = FocusManager.instance.primaryFocus!.context!;
      final text = find.descendant(of: find.byElementPredicate((each) => each == focused), matching: find.byType(Text));
      at = text.evaluate().isEmpty ? '' : (text.evaluate().first.widget as Text).data!;
    }
    expect(at, '终端');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(picked, [StageView.terminal]);
  });

  testWidgets('滑过未选中的一格时变为主文字色', (tester) async {
    await _show(tester);
    final c = TapTheme.colorsOf(tester.element(_switch));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: _cell(tester, '终端').center);
    addTearDown(mouse.removePointer);
    await tester.pump();
    expect(tester.widget<Text>(find.text('终端').last).style!.color, c.fg);
  });

  testWidgets('底块用页面的底色、没有外框线；深色加一圈细边', (tester) async {
    await _show(tester);
    expect(_paint(tester).color, _tone.page);
    expect(_ring(tester), isEmpty);
    expect(_track(tester).border, isNull);
    const dark = (chrome: Color(0xff1f1e1d), page: Color(0xff141413), line: Color(0xff3a3a38));
    await _show(tester, tone: dark, brightness: Brightness.dark);
    expect(_paint(tester).color, dark.page);
    expect(_ring(tester).single.spreadRadius, closeTo(desktopPx, 0.01));
  });

  testWidgets('自定义主题的页面与切换条底色接近时，底块仍看得出来', (tester) async {
    double level(Color color) => (color.r + color.g + color.b) / 3;
    for (final (brightness, tone) in const [
      // 页面比会话栏暗的浅色主题、页面比会话栏亮的深色主题：页面正好落在淡底附近。
      (Brightness.light, (chrome: Color(0xfffafafa), page: Color(0xffebebeb), line: Color(0xffd0d0d0))),
      (Brightness.dark, (chrome: Color(0xff1c1c1c), page: Color(0xff2a2a2a), line: Color(0xff444444))),
    ]) {
      await _show(tester, tone: tone, brightness: brightness);
      final gap = (level(_paint(tester).color!) - level(_track(tester).color!)).abs();
      expect(gap, greaterThan(0.045), reason: '$brightness');
    }
  });

  testWidgets('没有外框的主题照旧是图标', (tester) async {
    await _show(tester, tone: null);
    expect(_switch, findsOneWidget);
    expect(find.descendant(of: _switch, matching: find.byType(Text)), findsNothing);
    expect(find.byType(AnimatedSlide), findsNothing);
  });
}
