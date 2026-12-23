// 輸入框叫出的鍵盤須跟著系統深淺色（main.dart 的 materialTheme），避免深色模式下鍵盤仍維持淺色。
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/main.dart' show materialTheme;

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('系統是${brightness == Brightness.dark ? '深色' : '淺色'}時鍵盤也是', (tester) async {
      tester.platformDispatcher.platformBrightnessTestValue = brightness;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      await tester.pumpWidget(
        MaterialApp(
          theme: materialTheme(Brightness.light),
          darkTheme: materialTheme(Brightness.dark),
          home: const Center(child: CupertinoTextField()),
        ),
      );
      await tester.tap(find.byType(CupertinoTextField));
      await tester.pump();
      expect(tester.testTextInput.setClientArgs?['keyboardAppearance'], brightness.toString());
    });
  }
}
