// 輸入卡的送出歷史（對應網頁端 Composer.tsx 的 keyDown 與 SessionView 的 send、enqueue）：完整的會話頁送成了才記下
// （記在工作區的 ServerSpace，切到別的會話再回來還在），游標在最前面按 ↑ 取回、↓ 回到草稿；截圖照手機與電腦、淺色與深色。
// 按鍵的細節（游標不在最前面時照常移動、按著修飾鍵不算、清單開著時選清單）在 composer_test.dart。
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/session_screen.dart';

import 'golden_tones.dart';
import 'takeover_layout_test.dart' show TakeoverHarness;

void main() {
  setUpAll(() => HttpOverrides.global = null);
  for (final desktop in [false, true]) {
    for (final brightness in lightOnly) {
      final name = '${desktop ? 'desktop' : 'phone'}_${brightness.name}';
      testWidgets('送成了才記下，按 ↑ 取回、↓ 回到草稿（${desktop ? '電腦' : '手機'}，${brightness.name}）', (tester) async {
        tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final harness = await TakeoverHarness.start(tester);
        harness.ackSubmits = true;
        try {
          await tester.pumpWidget(harness.app(touch: !desktop, brightness: brightness));
          await harness.waitForControl(tester, true);
          final space = tester.widget<SessionScreen>(find.byType(SessionScreen)).space;
          final history = space.composerHistory('s1');
          expect(identical(harness.composer(tester).history, history), isTrue);
          await tester.tap(harness.field);
          await tester.enterText(harness.field, '把登录页的报错修好');
          await tester.pump();
          await tester.tap(find.bySemanticsLabel('发送'));
          await tester.pump();
          expect(harness.composer(tester).controller.text, '');
          for (var i = 0; i < 50 && (harness.submitted.isEmpty || history.value.entries.isEmpty); i++) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
            await tester.pump();
          }
          expect(harness.submitted, ['把登录页的报错修好']);
          expect(harness.composer(tester).controller.text, '');
          expect(history.value.entries, ['把登录页的报错修好']);
          // 送出之後輸入框是空的，游標在最前面：↑ 取回，游標在最後。
          await tester.tap(harness.field);
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
          await tester.pump();
          final controller = harness.composer(tester).controller;
          expect(controller.text, '把登录页的报错修好');
          expect(controller.selection.baseOffset, controller.text.length);
          // 輸入卡拿到焦點的紫色外框淡入（200ms）；換字之後游標重新開始閃，500ms 內是亮著的。
          await tester.pump(const Duration(milliseconds: 300));
          await expectLater(find.byType(SessionScreen), matchesGoldenFile('goldens/composer_history_$name.png'));
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await tester.pump();
          expect(controller.text, '');
          if (!desktop && brightness == Brightness.light) {
            // 切到別的會話再回來（會話畫面收掉、重新建立）：記在工作區，照樣取回。
            await tester.pumpWidget(const SizedBox());
            await tester.pumpWidget(harness.app(touch: !desktop, brightness: brightness));
            await harness.waitForControl(tester, true);
            expect(identical(harness.composer(tester).history, history), isTrue);
            await tester.tap(harness.field);
            await tester.pump();
            await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
            await tester.pump();
            expect(harness.composer(tester).controller.text, '把登录页的报错修好');
          }
        } finally {
          await harness.close(tester);
        }
      });
    }
  }
}
