// 按住時的底色（對應網頁端 `:active`，觸控與滑鼠都有、放開就退）：共用的圖示按鈕按著時 --muted 的底、--fg 的
// 圖示，按下的開關鍵照舊是選中的品牌色；文字按鈕按著時品牌色薄染的底（字換了顏色也一樣，「中止…」這類另外給）。
// 網頁端量的（DevTools 強制 :active，手機 390×844 觸控與電腦 1280×860，淺色、深色）：
//   淺色 .icon-button 底 oklch(0.965 0.003 285.82)、圖示 oklch(0.52 …) → oklch(0.145 0.014 285.82)；.text-button 底
//   oklch(0.54 0.2 280 / 0.09)；深色 .icon-button 底 oklch(0.24 0.014 285.82)、圖示 → oklch(0.985 0 0)。
// 這些就是 tokens 的 muted、fg、brandSoft。
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/inspector_parts.dart';
import 'package:tap_code/pages/session/topbar.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/press_fill.dart';
import 'package:tap_code/ui/sheet.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;

/// 手機（402×874、觸控）或電腦（1280×860、滑鼠）上放一個元件。
Future<void> _host(
  WidgetTester tester,
  Widget child, {
  required bool touch,
  Brightness brightness = Brightness.light,
}) async {
  tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, app) => UiScale(
        touch: touch,
        child: TapThemeScope(brightness: brightness, child: app!),
      ),
      home: Center(child: child),
    ),
  );
  await tester.pump();
}

/// 按鈕裡最外層有顏色的底（Container、AnimatedContainer、PressFill 都是 DecoratedBox）；沒有底時 null。
Color? fillOf(WidgetTester tester, Finder button) {
  for (final box in tester.widgetList<DecoratedBox>(find.descendant(of: button, matching: find.byType(DecoratedBox)))) {
    final color = (box.decoration as BoxDecoration).color;
    if (color != null) return color;
  }
  return null;
}

Color glyphOf(WidgetTester tester, Finder button) =>
    tester.widget<TapIconView>(find.descendant(of: button, matching: find.byType(TapIconView)).first).color;

Color? textOf(WidgetTester tester, Finder button, String text) =>
    tester.widget<Text>(find.descendant(of: button, matching: find.text(text))).style?.color;

/// 按住（不放）：觸控或滑鼠。有別的手勢在搶時 onTapDown 要等 kPressTimeout（100 毫秒）；底色有過場的（AnimatedContainer）
/// 從下一格才開始走，再推一段。
Future<TestGesture> pressOn(WidgetTester tester, Finder button, {required bool touch}) async {
  final gesture = await tester.startGesture(
    tester.getCenter(button),
    kind: touch ? PointerDeviceKind.touch : PointerDeviceKind.mouse,
  );
  await tester.pump(const Duration(milliseconds: 150));
  await tester.pump(const Duration(milliseconds: 200));
  return gesture;
}

/// 放開；滑鼠再移走（不然照樣是滑過的樣子），收掉滑鼠。
Future<void> release(WidgetTester tester, TestGesture gesture, {required bool touch}) async {
  await gesture.up();
  if (!touch) await gesture.moveTo(Offset.zero);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
  if (!touch) await gesture.removePointer();
}

Finder _icon(String label) => find.byWidgetPredicate((widget) => widget is InspIconButton && widget.label == label);

Finder _text(String label) => find.byWidgetPredicate((widget) => widget is TapTextButton && widget.label == label);

void main() {
  for (final touch in [true, false]) {
    final where = touch ? '手機' : '電腦';
    for (final brightness in Brightness.values) {
      final c = brightness == Brightness.light ? TapColors.light : TapColors.dark;
      testWidgets('頂欄的圖示按鈕：按著時 --muted 的底、--fg 的圖示，放開就退（$where，${brightness.name}）', (tester) async {
        await _host(
          tester,
          TopbarButton(icon: TapIcon.panelRight, label: '打开右侧栏', onTap: () {}),
          touch: touch,
          brightness: brightness,
        );
        final button = find.byType(TopbarButton);
        expect(fillOf(tester, button), isNull);
        expect(glyphOf(tester, button), c.mutedFg);
        final gesture = await pressOn(tester, button, touch: touch);
        expect(fillOf(tester, button), c.muted);
        // 以前觸控按著時圖示照舊是說明灰。
        expect(glyphOf(tester, button), c.fg);
        await release(tester, gesture, touch: touch);
        expect(fillOf(tester, button), isNull);
        expect(glyphOf(tester, button), c.mutedFg);
      });
    }

    testWidgets('頂欄按下的開關鍵（「下面的终端」開著）：觸控按著照舊是品牌色薄染、品牌色的圖示（$where）', (tester) async {
      const c = TapColors.light;
      await _host(
        tester,
        TopbarButton(icon: TapIcon.panelBottom, label: '下面的终端', pressed: true, onTap: () {}),
        touch: touch,
      );
      final button = find.byType(TopbarButton);
      expect(fillOf(tester, button), c.brandSoft);
      expect(glyphOf(tester, button), c.brand);
      final gesture = await pressOn(tester, button, touch: touch);
      expect(fillOf(tester, button), c.brandSoft);
      expect(glyphOf(tester, button), c.brand);
      await release(tester, gesture, touch: touch);
      expect(fillOf(tester, button), c.brandSoft);
      expect(glyphOf(tester, button), c.brand);
    });

    testWidgets('右側欄的圖示按鈕：按著時 --muted 的底、--fg 的圖示；開著的「左右对照」照舊；按不下的不變（$where）', (tester) async {
      const c = TapColors.light;
      await _host(
        tester,
        Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 20,
          children: [
            InspIconButton(icon: TapIcon.rotateCw, label: '重新读取', small: true, onTap: () {}),
            InspIconButton(icon: TapIcon.columns2, label: '左右对照', small: true, on: true, onTap: () {}),
            const InspIconButton(icon: TapIcon.x, label: '按不下', small: true, onTap: null),
          ],
        ),
        touch: touch,
      );
      final reload = _icon('重新读取');
      var gesture = await pressOn(tester, reload, touch: touch);
      expect(fillOf(tester, reload), c.muted);
      expect(glyphOf(tester, reload), c.fg);
      await release(tester, gesture, touch: touch);
      expect(fillOf(tester, reload), isNull);
      expect(glyphOf(tester, reload), c.mutedFg);
      // 開著的開關鍵：觸控按著照舊是選中的樣子（滑鼠是滑過的樣子另外照網頁端，不在這次）。
      if (touch) {
        final split = _icon('左右对照');
        gesture = await pressOn(tester, split, touch: touch);
        expect(fillOf(tester, split), c.brandSoft);
        expect(glyphOf(tester, split), c.brand);
        await release(tester, gesture, touch: touch);
      }
      final off = _icon('按不下');
      gesture = await pressOn(tester, off, touch: touch);
      expect(fillOf(tester, off), isNull);
      expect(glyphOf(tester, off), c.mutedFg);
      await release(tester, gesture, touch: touch);
    });

    testWidgets('文字按鈕：按著時品牌色薄染，換了字色的也一樣；「中止…」這類另給底色與字色；停用的不變（$where）', (tester) async {
      const c = TapColors.light;
      await _host(
        tester,
        Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 20,
          children: [
            TapTextButton(label: '交叉审查', onPressed: () {}),
            // 比较方案的「删除…」（`.cmp-remove`）：說明灰的字，按著照樣是共用的品牌色薄染（以前是 7% 的說明灰）。
            TapTextButton(label: '删除…', color: c.mutedFg, onPressed: () {}),
            TapTextButton(label: '中止…', color: c.mutedFg, downFill: c.muted, downColor: c.fg2, onPressed: () {}),
            const TapTextButton(label: '停用', onPressed: null),
          ],
        ),
        touch: touch,
      );
      Future<void> check(String label, {required Color? fill, required Color idle, required Color down}) async {
        final button = _text(label);
        expect(fillOf(tester, button), isNull, reason: label);
        expect(textOf(tester, button, label), idle, reason: label);
        final gesture = await pressOn(tester, button, touch: touch);
        expect(fillOf(tester, button), fill, reason: label);
        expect(textOf(tester, button, label), down, reason: label);
        await release(tester, gesture, touch: touch);
        expect(fillOf(tester, button), isNull, reason: label);
        expect(textOf(tester, button, label), idle, reason: label);
      }

      await check('交叉审查', fill: c.brandSoft, idle: c.brand, down: c.brand);
      await check('删除…', fill: c.brandSoft, idle: c.mutedFg, down: c.mutedFg);
      await check('中止…', fill: c.muted, idle: c.mutedFg, down: c.fg2);
      await check('停用', fill: null, idle: c.brand, down: c.brand);
    });

    testWidgets('PressFill：按著時品牌色薄染、圓角 7 個 CSS 像素；給了 builder 的換字色；按不下的不變（$where）', (tester) async {
      const c = TapColors.light;
      var taps = 0;
      const undoKey = ValueKey('undo');
      const backKey = ValueKey('back');
      const offKey = ValueKey('off');
      await _host(
        tester,
        Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 20,
          children: [
            PressFill(key: undoKey, onTap: () => taps++, child: const SizedBox(width: 60, height: 20)),
            PressFill(
              key: backKey,
              onTap: () {},
              builder: (context, down) => Text(
                '全部子代理',
                style: TextStyle(color: down ? TapTheme.colorsOf(context).fg : TapTheme.colorsOf(context).fg2),
              ),
            ),
            const PressFill(key: offKey, onTap: null, child: SizedBox(width: 60, height: 20)),
          ],
        ),
        touch: touch,
      );
      final undo = find.byKey(undoKey);
      var gesture = await pressOn(tester, undo, touch: touch);
      expect(fillOf(tester, undo), c.brandSoft);
      final decoration =
          tester.widget<DecoratedBox>(find.descendant(of: undo, matching: find.byType(DecoratedBox))).decoration
              as BoxDecoration;
      expect((decoration.borderRadius! as BorderRadius).topLeft.x, moreOrLessEquals(7 * (touch ? 1 : desktopPx)));
      await release(tester, gesture, touch: touch);
      expect(fillOf(tester, undo), isNull);
      expect(taps, 1);
      final back = find.byKey(backKey);
      expect(textOf(tester, back, '全部子代理'), c.fg2);
      gesture = await pressOn(tester, back, touch: touch);
      expect(fillOf(tester, back), c.brandSoft);
      expect(textOf(tester, back, '全部子代理'), c.fg);
      await release(tester, gesture, touch: touch);
      expect(fillOf(tester, back), isNull);
      expect(textOf(tester, back, '全部子代理'), c.fg2);
      final off = find.byKey(offKey);
      gesture = await pressOn(tester, off, touch: touch);
      expect(fillOf(tester, off), isNull);
      await release(tester, gesture, touch: touch);
    });
  }

  // 寬的觸控螢幕（平板）上 showSheet 也是置中的對話框：右上角的「关闭」按著時 --muted 的底、--fg 的叉（以前只有滑鼠滑過）。
  testWidgets('對話框的「关闭」：觸控按著時 --muted 的底、--fg 的叉', (tester) async {
    const c = TapColors.light;
    tester.view.physicalSize = const Size(1024, 768);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, app) => UiScale(
          touch: true,
          child: TapThemeScope(brightness: Brightness.light, child: app!),
        ),
        home: Builder(
          builder: (context) => Center(
            child: TapButton(
              label: '打开',
              onPressed: () => showSheet<void>(context, title: '用量统计', builder: (_) => const SizedBox(height: 200)),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(TapButton));
    await tester.pumpAndSettle();
    final close = find
        .ancestor(
          of: find.byWidgetPredicate((widget) => widget is TapIconView && widget.icon == TapIcon.x),
          matching: find.byType(GestureDetector),
        )
        .first;
    expect(fillOf(tester, close), isNull);
    expect(glyphOf(tester, close), c.mutedFg);
    final gesture = await pressOn(tester, close, touch: true);
    expect(fillOf(tester, close), c.muted);
    expect(glyphOf(tester, close), c.fg);
    // 取消（手指滑走）：不關掉對話框，底色退回。
    await gesture.cancel();
    await tester.pumpAndSettle();
    expect(fillOf(tester, close), isNull);
    expect(glyphOf(tester, close), c.mutedFg);
  });
}
