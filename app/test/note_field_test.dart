// 卡片裡寫幾句話的框（lib/pages/session/approval.dart 的 NoteField：拒绝并说明、提問的「其他」、改动的行內評論、PR 對話框）。
// 網頁端 `.note-field` 規格：內距 8 10、框 1、圓角 9、聚焦時外面一圈 3 的光暈、最高 160、
// 最矮 60，都是固定的 CSS 像素；字是 `--field-font`（14×縮放）、行高 1.5。拒绝并说明與評論 60 高（手機、電腦一樣），PR 標題
// （`.pull-input`，最矮 0）手機 37.5、電腦 39，PR 說明（rows=3）手機 76.5、電腦 81。電腦上整個畫面放大 14/13，畫面上的位置就是
// 網頁端的 CSS 像素。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/approval.dart' show NoteField;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;

Future<TextEditingController> _pump(
  WidgetTester tester, {
  required bool touch,
  double? minHeight,
  int rows = 1,
  bool autofocus = false,
}) async {
  tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final controller = TextEditingController();
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      builder: (context, child) => UiScale(
        touch: touch,
        child: TapThemeScope(brightness: Brightness.light, child: child!),
      ),
      home: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 300,
          child: NoteField(
            controller: controller,
            label: '评论这一行',
            placeholder: '这一行要怎么改，或者想问什么',
            minHeight: minHeight,
            rows: rows,
            autofocus: autofocus,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
  return controller;
}

/// 外框（NoteField 最外面那一層 AnimatedContainer）。
final _frame = find.descendant(of: find.byType(NoteField), matching: find.byType(AnimatedContainer)).first;

Rect _box(WidgetTester tester) => tester.getRect(_frame);

BoxDecoration _decoration(WidgetTester tester) => tester.widget<AnimatedContainer>(_frame).decoration! as BoxDecoration;

void main() {
  for (final touch in [true, false]) {
    final name = touch ? '手機' : '電腦';
    final k = touch ? 1.0 : 13 / 14;

    testWidgets('$name：沒給最矮時 60 高（拒绝并说明、評論），字離框 11、9', (tester) async {
      await _pump(tester, touch: touch);
      final box = _box(tester);
      expect(box.height, moreOrLessEquals(60, epsilon: 0.01));
      // 提示字的左上角：框 1 加內距 10、8（畫面上的 CSS 像素）。
      final hint = tester.getRect(find.text('这一行要怎么改，或者想问什么'));
      expect(hint.left - box.left, moreOrLessEquals(11, epsilon: 0.1));
      expect(hint.top - box.top, moreOrLessEquals(9, epsilon: 0.1));
      // 框 1、圓角 9（這裡的數乘過 desktopPx，放大後剛好）。
      final decoration = _decoration(tester);
      expect((decoration.border! as Border).top.width, moreOrLessEquals(k, epsilon: 0.001));
      expect((decoration.borderRadius! as BorderRadius).topLeft.x, moreOrLessEquals(9 * k, epsilon: 0.001));
    });

    testWidgets('$name：PR 說明（rows=3）${touch ? 76.5 : 81} 高，PR 標題（最矮 0）一行', (tester) async {
      await _pump(tester, touch: touch, rows: 3);
      expect(_box(tester).height, moreOrLessEquals(touch ? 76.5 : 81, epsilon: 0.01));
      await tester.pumpWidget(const SizedBox());
      await _pump(tester, touch: touch, minHeight: 0);
      // 一行字的行高 19.5 排字時取成 20，比網頁端（37.5、39）多 0.5。
      expect(_box(tester).height, moreOrLessEquals(touch ? 37.5 : 39, epsilon: 0.6));
    });

    testWidgets('$name：聚焦時外面一圈 3 的光暈；字多了最高 160', (tester) async {
      final controller = await _pump(tester, touch: touch, autofocus: true);
      expect(_decoration(tester).boxShadow!.single.spreadRadius, moreOrLessEquals(3 * k, epsilon: 0.001));
      controller.text = List.filled(20, '一行').join('\n');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(_box(tester).height, moreOrLessEquals(160, epsilon: 0.01));
    });
  }
}
