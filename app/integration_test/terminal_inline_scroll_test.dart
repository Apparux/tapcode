// 真實 iOS 完整會話頁：非全螢幕 Codex 的分區重畫須保留歷史，單指拖動與鍵盤收合不會將歷史拉回尾端。
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_handles.dart';
import 'package:tap_code/ui/icon.dart' show preloadMascots;

import '../test/takeover_layout_test.dart' show TakeoverHarness;
import '../test/terminal_scroll_region_test.dart' show inlineScrollUpdate;

ScrollPosition _position(WidgetTester tester) => tester
    .state<ScrollableState>(find.descendant(of: find.byType(TerminalStage), matching: find.byType(Scrollable)).first)
    .position;

Future<void> _keyboard(WidgetTester tester, bool open) async {
  for (var i = 0; i < 100 && (tester.view.viewInsets.bottom > 0) != open; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(tester.view.viewInsets.bottom > 0, open, reason: '原生鍵盤應${open ? '開啟' : '收起'}');
  await tester.pumpAndSettle();
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    HttpOverrides.global = null;
    await preloadMascots(rootBundle);
  });
  setUp(SessionHandles.reset);
  for (final brightness in Brightness.values) {
    testWidgets('Codex 非全螢幕 ${brightness.name}：觸控歷史、持續重畫與鍵盤收合', (tester) async {
      final harness = (await TakeoverHarness.start(tester))..echoSize = true;
      try {
        await tester.pumpWidget(harness.app(agent: 'codex', size: 12, brightness: brightness));
        await harness.waitForControl(tester, true);
        await tester.tap(find.bySemanticsLabel('终端'));
        await tester.pump(const Duration(seconds: 1));
        harness.output([for (var i = 0; i < 180; i++) inlineScrollUpdate(i)].join());
        await tester.pump(const Duration(seconds: 1));
        final stage = find.byType(TerminalStage);
        final terminal = tester.widget<TerminalStage>(stage).terminal;
        expect(terminal.terminal.isUsingAltBuffer, isFalse);
        expect(terminal.terminal.buffer.scrollBack, greaterThanOrEqualTo(180));
        final bottom = _position(tester).pixels;
        await tester.dragFrom(tester.getRect(stage).center, const Offset(0, 180));
        await tester.pumpAndSettle();
        expect(_position(tester).pixels, lessThan(bottom - 60));
        final held = _position(tester).pixels;
        for (var i = 180; i < 190; i++) {
          harness.output(inlineScrollUpdate(i));
          await tester.pump(const Duration(milliseconds: 130));
          expect(_position(tester).pixels, closeTo(held, 1));
        }
        await binding.takeScreenshot('codex-inline-${brightness.name}-history');
        await tester.tap(harness.field);
        await _keyboard(tester, true);
        await tester.tap(find.bySemanticsLabel('收起键盘'));
        await _keyboard(tester, false);
        expect(_position(tester).pixels, lessThan(_position(tester).maxScrollExtent - 30));
        await tester.tap(find.bySemanticsLabel('回到最新输出（有新输出）'));
        await tester.pumpAndSettle();
        expect(_position(tester).pixels, closeTo(_position(tester).maxScrollExtent, 0.5));
        await binding.takeScreenshot('codex-inline-${brightness.name}-latest');
      } finally {
        await harness.close(tester);
      }
    });
  }
}
