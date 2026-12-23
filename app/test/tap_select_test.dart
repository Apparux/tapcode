// 共用的下拉選單與輸入框外框（ui/tap_select.dart）：電腦 34、觸控 40 高；寬照最長的那一項（180 到 260）或照給的寬；
// 點了或鍵盤 Enter 打開選單，現在選的那一項前面一個勾、可以有一行說明，選了別項才通知；停用時點了不打開。輸入框的外框
// 聚焦時是品牌色框，有錯時是危險紅框。
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/form.dart' show cssPx;
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/tap_select.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'pages_fakes.dart' show named, pagesApp;

const _efforts = [('', '不设'), ('low', 'Low'), ('high', 'High')];

Future<void> _pump(WidgetTester tester, Widget Function(BuildContext context) child, {bool touch = false}) async {
  tester.view.physicalSize = const Size(800, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    pagesApp(
      UiScale(
        touch: touch,
        child: Align(
          alignment: Alignment.topLeft,
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Builder(builder: child),
          ),
        ),
      ),
      Brightness.light,
    ),
  );
  await tester.pump();
}

Finder get _checks => find.byWidgetPredicate((widget) => widget is TapIconView && widget.icon == TapIcon.check);

void main() {
  testWidgets('電腦 34、觸控 40 高；寬照最長的那一項，至少 180、最多 260；給了寬就照給的', (tester) async {
    await _pump(
      tester,
      (context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TapSelect<String>(label: '短', value: '', options: _efforts, onChanged: (_) {}),
          TapSelect<String>(label: '长', value: 'a', options: [('a', '很长的选项' * 12)], onChanged: (_) {}),
          TapSelect<String>(label: '定宽', value: '', options: _efforts, width: 96 * cssPx(context), onChanged: (_) {}),
        ],
      ),
    );
    // 電腦上的尺寸是 CSS 像素（×desktopPx，整個畫面再放大 14/13 後是 34、180…）。
    const k = desktopPx;
    expect(tester.getSize(named('短')).height, moreOrLessEquals(34 * k, epsilon: 0.1));
    expect(tester.getSize(named('短')).width, moreOrLessEquals(180 * k, epsilon: 0.5));
    expect(tester.getSize(named('长')).width, moreOrLessEquals(260 * k, epsilon: 0.5));
    expect(tester.getSize(named('定宽')).width, moreOrLessEquals(96 * k, epsilon: 0.5));

    await _pump(
      tester,
      (_) => TapSelect<String>(label: '触控', value: '', options: _efforts, onChanged: (_) {}),
      touch: true,
    );
    expect(tester.getSize(named('触控')).height, moreOrLessEquals(40, epsilon: 0.1));
  });

  testWidgets('點了打開選單：現在選的那一項前面一個勾、說明寫在名稱下面；選了別項才通知', (tester) async {
    final picked = <String>[];
    await _pump(
      tester,
      (_) => TapSelect<String>(
        label: '思考强度',
        value: 'max',
        options: [('max', 'max'), ..._efforts],
        notes: const {'max': '当前文件值'},
        onChanged: picked.add,
      ),
    );
    expect(tester.getSemantics(named('思考强度')).value, 'max');
    await tester.tap(named('思考强度'));
    await tester.pumpAndSettle();
    expect(find.text('当前文件值'), findsOneWidget);
    expect(find.text('Low'), findsOneWidget);
    expect(_checks, findsOneWidget);
    // 勾在現在選的那一項（max）那一列。
    expect(
      tester.getRect(_checks).center.dy,
      moreOrLessEquals(tester.getRect(find.text('max').last).center.dy, epsilon: 12),
    );
    await tester.tap(find.text('max').last);
    await tester.pumpAndSettle();
    expect(picked, isEmpty);
    await tester.tap(named('思考强度'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Low'));
    await tester.pumpAndSettle();
    expect(picked, ['low']);
  });

  testWidgets('鍵盤：Tab 移到選單、Enter 打開；停用時點了不打開', (tester) async {
    await _pump(
      tester,
      (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TapSelect<String>(label: '可选', value: '', options: _efforts, onChanged: (_) {}),
          TapSelect<String>(label: '停用', value: '', options: _efforts, onChanged: null),
        ],
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Low'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Low'), findsNothing);

    await tester.tap(named('停用'));
    await tester.pumpAndSettle();
    expect(find.text('Low'), findsNothing);
    expect(tester.getSemantics(named('停用')).flagsCollection.isEnabled.toString(), endsWith('isFalse'));
  });

  testWidgets('輸入框外框：平常是一般的框，聚焦時品牌色框，有錯時危險紅框', (tester) async {
    late TapColors c;
    Widget frame(String label, {bool focused = false, bool error = false}) => Semantics(
      label: label,
      container: true,
      child: SizedBox(
        width: 200,
        child: TapFieldFrame(focused: focused, error: error, height: 34, child: const Text('值')),
      ),
    );
    await _pump(tester, (context) {
      c = TapTheme.colorsOf(context);
      return Column(children: [frame('平常'), frame('聚焦', focused: true), frame('有错', error: true)]);
    });
    Color border(String label) {
      final box = tester.widget<AnimatedContainer>(
        find.descendant(of: named(label), matching: find.byType(AnimatedContainer)),
      );
      return ((box.decoration! as BoxDecoration).border! as Border).top.color;
    }

    expect(border('聚焦'), c.brand);
    expect(border('有错'), c.destructive);
    expect(border('平常'), isNot(anyOf(c.brand, c.destructive)));
  });
}
