// 真實 iOS 鍵盤配合 view/size 回送，檢查鍵盤收合之後終端是否持續移動。
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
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
    for (var i = 0; i < 150 && !ready(); i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    debugPrint(
      'TERMINAL_WAIT $reason inset=${tester.view.viewInsets.bottom} focus=${FocusManager.instance.primaryFocus}',
    );
    expect(ready(), isTrue, reason: reason);
    await tester.pump(const Duration(seconds: 1));
  }

  for (final brightness in Brightness.values) {
    testWidgets('原生終端 ${brightness.name}：鍵盤開啟與收起之後位置穩定', (tester) async {
      final harness = (await TakeoverHarness.start(tester))..echoSize = true;
      await tester.pumpWidget(harness.app(agent: 'shell', size: 12, brightness: brightness));
      await harness.waitForControl(tester, true);
      harness.output([for (var i = 0; i < 150; i++) 'line $i: terminal keyboard resize\r\n'].join());
      await tester.pump(const Duration(seconds: 1));
      final stage = find.byType(TerminalStage);
      final composerBaseline = tester.getRect(stage);
      await tester.tap(harness.field);
      await waitFor(tester, () => tester.view.viewInsets.bottom > 0, '輸入卡鍵盤應升起');
      await stable(tester, harness, '${brightness.name}-composer-open');
      await tester.tap(find.bySemanticsLabel('收起键盘'));
      await waitFor(tester, () => tester.view.viewInsets.bottom == 0, '輸入卡鍵盤應收起');
      await stable(tester, harness, '${brightness.name}-composer-closed');
      expect(tester.getRect(stage), rectMoreOrLessEquals(composerBaseline, epsilon: 1));
      Rect? baseline;
      for (var round = 0; round < 2; round++) {
        if (round == 0) {
          await tester.tap(find.bySemanticsLabel('直接键入').first);
        } else {
          await tester.tapAt(tester.getRect(stage).center);
        }
        await waitFor(tester, () => tester.view.viewInsets.bottom > 0, '終端鍵盤應升起');
        await stable(tester, harness, '${brightness.name}-open-$round');
        await tester.tap(find.bySemanticsLabel('收起键盘'));
        await waitFor(tester, () => tester.view.viewInsets.bottom == 0, '原生鍵盤應收起');
        await stable(tester, harness, '${brightness.name}-closed-$round');
        baseline ??= tester.getRect(stage);
        expect(tester.getRect(stage), rectMoreOrLessEquals(baseline, epsilon: 1));
      }
      await harness.close(tester);
    });
  }
}

Future<void> stable(WidgetTester tester, TakeoverHarness harness, String name) async {
  final stage = find.byType(TerminalStage);
  final scroll = find.descendant(of: stage, matching: find.byType(Scrollable)).first;
  final state = tester.state<ScrollableState>(scroll);
  final pixels = <double>[];
  final rects = <Rect>[];
  await tester.pump(const Duration(seconds: 2));
  final count = harness.views.length;
  debugPrint('TERMINAL_SHOT $name');
  for (var frame = 0; frame < 120; frame++) {
    await tester.pump(const Duration(milliseconds: 16));
    pixels.add(state.position.pixels);
    rects.add(tester.getRect(stage));
  }
  debugPrint(
    'TERMINAL_KEYBOARD $name pixels=${pixels.toSet()} rects=${rects.toSet()} views=${harness.views.length - count}',
  );
  expect(pixels.toSet().length, 1, reason: '鍵盤停止後捲動位置應穩定');
  expect(rects.toSet().length, 1, reason: '鍵盤停止後終端外框應穩定');
  expect(harness.views.length, count, reason: '鍵盤停止後不應反覆協商尺寸');
  for (var frame = 0; frame < 30; frame++) {
    harness.output('line after keyboard resize\r\n');
    await tester.pump(const Duration(milliseconds: 16));
    expect(state.position.pixels, closeTo(state.position.maxScrollExtent, .05), reason: '持續輸出時維持停底');
  }
}
