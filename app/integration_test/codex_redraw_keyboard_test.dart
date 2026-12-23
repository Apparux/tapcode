// 真實 Codex 分框輸出配合原生鍵盤：同步更新結束前，Reader 的完整內容與捲動位置保持穩定。
// 將 test/fixtures/codex_redraw.json 內容以 Base64 放進 dart-define CODEX_REDRAW（可用 --dart-define-from-file）。
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/keyboard_bar.dart';
import 'package:tap_code/ui/ui_scale.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final brightness in Brightness.values) {
    testWidgets('Codex ${brightness.name}：分框重畫與原生鍵盤收合保持完整畫面', (tester) async {
      const source = String.fromEnvironment('CODEX_REDRAW');
      expect(source, isNotEmpty, reason: '請透過 CODEX_REDRAW 提供已遮蔽的真實 Codex 訊框');
      final fixture = jsonDecode(utf8.decode(base64Decode(source))) as Map<String, dynamic>;
      final frames = (fixture['frames'] as List).cast<Map<String, dynamic>>();
      final terminal = SessionTerminal(cols: fixture['cols'] as int, rows: fixture['rows'] as int);
      final focus = FocusNode();
      final field = FocusNode();
      const shot = ValueKey('codex-keyboard-field');
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(brightness: brightness),
          builder: (context, child) => UiScale(
            touch: true,
            size: 12,
            child: TapThemeScope(
              brightness: brightness,
              child: KeyboardBar(child: child!),
            ),
          ),
          home: Builder(
            builder: (context) => SafeArea(
              bottom: false,
              child: Padding(
                padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
                child: Column(
                  children: [
                    Expanded(
                      child: TerminalStage(
                        terminal: terminal,
                        size: (cols: fixture['cols'] as int, rows: fixture['rows'] as int),
                        fontSize: 12,
                        agent: 'codex',
                        mine: true,
                        direct: true,
                        connecting: false,
                        focusNode: focus,
                        onFit: (_, _) {},
                        onReader: (_) {},
                        onInput: (_, {typed = false}) {},
                      ),
                    ),
                    Material(
                      child: TextField(
                        key: shot,
                        focusNode: field,
                        decoration: const InputDecoration(hintText: '输入命令…'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      // 第一個完整交易建立底圖，第二個交易以正式分框逐次送入。
      for (final frame in frames.where((frame) => (frame['sequence'] as int) < 68525)) {
        terminal.write(base64Decode(frame['data'] as String));
      }
      await tester.pump(const Duration(milliseconds: 300));
      for (final keyboard in [true, false]) {
        if (keyboard) {
          await tester.tap(find.byKey(shot));
        } else {
          await tester.tap(find.bySemanticsLabel('收起键盘'));
        }
        for (var i = 0; i < 150 && (tester.view.viewInsets.bottom > 0) != keyboard; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(tester.view.viewInsets.bottom > 0, keyboard);
        await tester.pump(const Duration(seconds: 1));
        final stage = find.byType(TerminalStage);
        final scroll = tester.state<ScrollableState>(
          find.descendant(of: stage, matching: find.byType(Scrollable)).first,
        );
        final before = terminal.screen();
        final pixels = scroll.position.pixels;
        final max = scroll.position.maxScrollExtent;
        final rect = tester.getRect(stage);
        final transaction = frames.skip(6).take(4).toList();
        debugPrint('CODEX_SHOT ${brightness.name}-${keyboard ? 'open' : 'closed'}-before');
        for (var i = 0; i < transaction.length; i++) {
          terminal.write(base64Decode(transaction[i]['data'] as String));
          await tester.pump(const Duration(milliseconds: 144));
          await tester.pump();
          if (i == transaction.length - 1) break;
          expect(terminal.screen(), before, reason: '同步更新中保留上一張完整畫面');
          expect(scroll.position.pixels, pixels);
          expect(scroll.position.maxScrollExtent, max);
          expect(tester.getRect(stage), rect);
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(scroll.position.pixels, closeTo(scroll.position.maxScrollExtent, .05));
        debugPrint('CODEX_SHOT ${brightness.name}-${keyboard ? 'open' : 'closed'}-complete');
        for (var i = 0; i < 120; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          expect(scroll.position.pixels, closeTo(scroll.position.maxScrollExtent, .05));
          expect(tester.getRect(stage), rect);
        }
      }
      await tester.pumpWidget(const SizedBox());
      terminal.dispose();
      focus.dispose();
      field.dispose();
    });
  }
}
