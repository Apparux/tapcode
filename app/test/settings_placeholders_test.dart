// 設定裡讀取中與空清單的寫法（ui/agent_pages.dart 的 SettingsLoading、SettingsEmptyState）：讀取超過 100 毫秒才畫出等高的
// 灰條，出現前後一樣高；空清單是柔和的內框、弱化的圖示、書面的主說明與操作指引。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/agent_pages.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'pages_fakes.dart' show pagesApp;

Future<void> _pump(WidgetTester tester, Widget child) async {
  await tester.pumpWidget(
    pagesApp(
      UiScale(
        touch: true,
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: 360, child: child),
        ),
      ),
      Brightness.light,
    ),
  );
}

/// 空清單的那個內框。
final _frame = find.descendant(of: find.byType(SettingsEmptyState), matching: find.byType(Container)).first;

void main() {
  testWidgets('讀取中：100 毫秒內不畫灰條但先佔好高度，之後畫出等高的灰條；讀屏念「正在读取…」', (tester) async {
    final semantics = tester.ensureSemantics();
    await _pump(tester, const SettingsLoading());
    final visibility = find.byType(Visibility);
    expect(tester.widget<Visibility>(visibility).visible, isFalse);
    final before = tester.getSize(find.byType(SettingsLoading));
    // 三列各 52 高，加上卡片的框。
    expect(before.height, greaterThanOrEqualTo(3 * 52));
    expect(find.bySemanticsLabel('正在读取…'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 99));
    expect(tester.widget<Visibility>(visibility).visible, isFalse);
    await tester.pump(const Duration(milliseconds: 2));
    expect(tester.widget<Visibility>(visibility).visible, isTrue);
    expect(tester.getSize(find.byType(SettingsLoading)), before);
    semantics.dispose();
  });

  testWidgets('讀取中放在別人的卡片裡：只畫列（兩列 104 高），不另帶卡片', (tester) async {
    await _pump(tester, const SettingsLoading(rows: 2, inCard: true));
    await tester.pump(SettingsLoading.delay);
    expect(find.byType(SettingsCard), findsNothing);
    expect(tester.getSize(find.byType(SettingsLoading)).height, 104);
  });

  testWidgets('讀好前就換掉的讀取中不留計時', (tester) async {
    await _pump(tester, const SettingsLoading());
    await _pump(tester, const SizedBox());
    // 計時若還在，測試結束時會報「Timer is still pending」。
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets('空清單：圖示、主說明與操作指引合成一個讀屏節點；放在卡片裡時四周留 10', (tester) async {
    final semantics = tester.ensureSemantics();
    await _pump(tester, const SettingsEmptyState('尚未添加自定义供应者', hint: '点击下方的「新增供应者」添加。', icon: TapIcon.server));
    expect(find.text('尚未添加自定义供应者'), findsOneWidget);
    expect(find.text('点击下方的「新增供应者」添加。'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^尚未添加自定义供应者\n点击下方的「新增供应者」添加。')), findsOneWidget);
    final frame = tester.getRect(_frame);
    final whole = tester.getRect(find.byType(SettingsEmptyState));
    expect(frame.left - whole.left, 10);
    expect(frame.top - whole.top, 10);

    await _pump(tester, const SettingsEmptyState('尚无规则', inCard: false));
    expect(tester.getRect(_frame).topLeft, tester.getRect(find.byType(SettingsEmptyState)).topLeft);
    semantics.dispose();
  });
}
