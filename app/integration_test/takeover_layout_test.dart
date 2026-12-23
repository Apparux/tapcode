// 在 iOS 模擬器使用原生鍵盤，確認接管不重建輸入框，收合後回到同一個安全區位置。
// 執行：flutter test integration_test/takeover_layout_test.dart -d <模擬器 UDID>。
// TAKEOVER_SHOT 標記供外部 simctl 腳本擷取原生畫面，包含系統鍵盤。
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/state/session_handles.dart';
import 'package:tap_code/ui/icon.dart' show preloadMascots;

import '../test/takeover_layout_test.dart' show TakeoverHarness;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    HttpOverrides.global = null;
    await preloadMascots(rootBundle);
  });
  setUp(SessionHandles.reset);

  Future<void> waitFor(WidgetTester tester, bool Function() ready, String reason) async {
    for (var i = 0; i < 100 && !ready(); i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(ready(), isTrue, reason: reason);
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> shot(WidgetTester tester, String name) async {
    // 外部截圖要等穩定畫面，再保留足夠時間讓 simctl 讀取。
    debugPrint('TAKEOVER_SHOT $name');
    await tester.pump(const Duration(seconds: 2));
  }

  for (final brightness in Brightness.values) {
    testWidgets('原生鍵盤 ${brightness.name}：接管、收合與再次接管', (tester) async {
      final harness = await TakeoverHarness.start(tester, mine: true);
      await tester.pumpWidget(harness.app(size: 12, keyboardBar: true, brightness: brightness));
      await harness.waitForControl(tester, true);
      await tester.pump(const Duration(seconds: 1));
      final baselineField = tester.getRect(harness.field);
      final baselineStatus = tester.getRect(harness.status);
      final composerState = tester.state(find.byType(harness.composer(tester).runtimeType));
      final fieldState = tester.state(harness.field);
      await shot(tester, '${brightness.name}-baseline');

      for (var round = 0; round < 2; round++) {
        harness.control(false);
        await harness.waitForControl(tester, false);
        await tester.pump(const Duration(milliseconds: 500));
        if (round == 1) {
          harness.composer(tester).controller.text = '保留草稿';
          await tester.pump();
        }
        await tester.tap(find.text('切换到这台'));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('确认切换'));
        await harness.waitForControl(tester, true);
        await waitFor(tester, () => tester.view.viewInsets.bottom > 0, '接管後原生鍵盤應升起');
        expect(tester.state(find.byType(harness.composer(tester).runtimeType)), same(composerState));
        expect(tester.state(harness.field), same(fieldState));
        expect(harness.composer(tester).focusNode.hasFocus, isTrue);
        expect(harness.takeovers, round + 1);
        await shot(tester, '${brightness.name}-round$round-keyboard');
        await tester.tap(find.bySemanticsLabel('收起键盘'));
        await waitFor(tester, () => tester.view.viewInsets.bottom == 0, '勾選後原生鍵盤應收合');
        expect(harness.composer(tester).focusNode.hasFocus, isFalse);
        expect(tester.getRect(harness.field), rectMoreOrLessEquals(baselineField, epsilon: 1));
        expect(tester.getRect(harness.status), rectMoreOrLessEquals(baselineStatus, epsilon: 1));
        await shot(tester, '${brightness.name}-round$round-closed');
      }
      await harness.close(tester);
    });
  }
}
