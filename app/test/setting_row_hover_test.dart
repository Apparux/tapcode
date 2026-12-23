// 設定卡片裡能點的整列（lib/ui/agent_pages.dart 的 SettingRow、DocPressable）：網頁端只有 `button.setting-row`（字體、分類
// 這類點了換頁的列）滑過、按著時鋪 --muted 的底；開關列是 `<label class="setting-row">`，整列點得到、不變底色
// （例如通知渠道頁的「启用」開關列在電腦上滑過時不應鋪灰底）。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/agent_pages.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;

Widget _page({required ValueChanged<bool> onSwitch, required VoidCallback onRow}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: false,
    child: TapThemeScope(brightness: Brightness.light, child: child!),
  ),
  home: Builder(
    builder: (context) => ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            SettingsCard(
              children: [
                SettingSwitch(title: '启用', note: '满足条件时发送通知', value: true, onChanged: onSwitch),
                SettingRow(title: '字体', onTap: onRow),
              ],
            ),
          ],
        ),
      ),
    ),
  ),
);

/// 那一列鋪的底色（DocPressable 裡最外層的 AnimatedContainer；開關本身也有一個）。
Color _fill(WidgetTester tester, String title) {
  final box = tester.widget<AnimatedContainer>(
    find
        .descendant(
          of: find.ancestor(of: find.text(title), matching: find.byType(DocPressable)),
          matching: find.byType(AnimatedContainer),
        )
        .first,
  );
  return (box.decoration! as BoxDecoration).color!;
}

void main() {
  testWidgets('開關列滑過、按著都不鋪底，點了照樣切換；點了換頁的列滑過時鋪 --muted', (tester) async {
    tester.view.physicalSize = const Size(600, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final switched = <bool>[];
    var opened = 0;
    await tester.pumpWidget(_page(onSwitch: switched.add, onRow: () => opened++));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);

    await mouse.moveTo(tester.getCenter(find.text('启用')));
    await tester.pumpAndSettle();
    expect(_fill(tester, '启用').a, 0);
    await mouse.down(tester.getCenter(find.text('启用')));
    await tester.pumpAndSettle();
    expect(_fill(tester, '启用').a, 0);
    await mouse.up();
    await tester.pumpAndSettle();
    expect(switched, [false]);

    await mouse.moveTo(tester.getCenter(find.text('字体')));
    await tester.pumpAndSettle();
    final muted = TapTheme.colorsOf(tester.element(find.text('字体'))).muted;
    expect(_fill(tester, '字体'), muted);
    await mouse.down(tester.getCenter(find.text('字体')));
    await mouse.up();
    await tester.pumpAndSettle();
    expect(opened, 1);
  });
}
