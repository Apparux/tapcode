// 網頁版會話欄底部的兩行（lib/pages/sidebar_notices.dart）：部署了新版時「网页客户端可更新 · 重新载入」（照 web/src/Sidebar.tsx 的
// UpdateReady，點了重新載入），與在 iPhone、iPad 的 Safari 裡建議添加到主屏幕（照 HomeScreenNotice.tsx：點了展開怎麼添加，
// 「知道了」以後不再提示）。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/home_screen.dart';
import 'package:tap_code/pages/sidebar_notices.dart';
import 'package:tap_code/state/client_update.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;

Future<void> _open(WidgetTester tester, Widget child) async {
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      builder: (context, child) => UiScale(
        touch: true,
        child: TapThemeScope(brightness: Brightness.light, child: child!),
      ),
      home: ColoredBox(
        color: Colors.white,
        child: Align(
          alignment: Alignment.bottomCenter,
          child: SizedBox(width: 300, child: child),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('部署了新版才出現；點了重新載入', (tester) async {
    var reloads = 0;
    String? deployed = '240';
    final update = ClientUpdate(
      build: '240',
      fetch: () async => deployed,
      visible: () => true,
      reloadPage: () => reloads++,
      typing: () => false,
      read: (_) => null,
      write: (_, _) {},
    );
    await _open(tester, ClientUpdateRow(update: update));
    expect(find.text('网页客户端可更新'), findsNothing);
    deployed = '241';
    await update.check();
    await tester.pump();
    expect(find.text('网页客户端可更新'), findsOneWidget);
    expect(find.text('重新载入'), findsOneWidget);
    expect(tester.getSize(find.byType(ClientUpdateRow)).height, greaterThanOrEqualTo(40));
    await tester.tap(find.text('网页客户端可更新'));
    expect(reloads, 1);
  });

  testWidgets('建議添加到主屏幕：點了展開怎麼添加，「知道了」以後不再提示', (tester) async {
    final prefs = Prefs.memory();
    await _open(tester, HomeScreenNotice(prefs: prefs, suggest: true));
    expect(find.text('建议添加到主屏幕使用'), findsOneWidget);
    expect(find.text('$homeScreenReason$homeScreenSteps'), findsNothing);
    await tester.tap(find.text('建议添加到主屏幕使用'));
    await tester.pump();
    expect(find.text('$homeScreenReason$homeScreenSteps'), findsOneWidget);
    await tester.tap(find.text('知道了'));
    await tester.pump();
    expect(find.text('建议添加到主屏幕使用'), findsNothing);
    expect(prefs.homeScreenDismissed, isTrue);

    await _open(tester, HomeScreenNotice(prefs: prefs, suggest: true));
    expect(find.text('建议添加到主屏幕使用'), findsNothing);
    // 不該建議的瀏覽器（原生版、電腦、主屏幕 App）不出現。
    await _open(tester, HomeScreenNotice(prefs: Prefs.memory(), suggest: false));
    expect(find.text('建议添加到主屏幕使用'), findsNothing);
  });
}
