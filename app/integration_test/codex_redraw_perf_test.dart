// 在 macOS profile 模式量測真實 Codex 分框的閱讀版重畫；fixture 由 CODEX_REDRAW 傳入。
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('Codex 同步分框閱讀版的逐格重畫', (tester) async {
    final fixture =
        jsonDecode(utf8.decode(base64Decode(const String.fromEnvironment('CODEX_REDRAW')))) as Map<String, dynamic>;
    final frames = (fixture['frames'] as List).cast<Map<String, dynamic>>();
    final terminal = SessionTerminal(cols: fixture['cols'] as int, rows: fixture['rows'] as int);
    final focus = FocusNode();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Center(
          child: SizedBox(
            width: 390,
            height: 650,
            child: UiScale(
              touch: true,
              child: TapThemeScope(
                brightness: Brightness.dark,
                child: TerminalStage(
                  terminal: terminal,
                  size: (cols: fixture['cols'] as int, rows: fixture['rows'] as int),
                  fontSize: 12,
                  agent: 'codex',
                  mine: true,
                  direct: false,
                  connecting: false,
                  focusNode: focus,
                  onFit: (_, _) {},
                  onReader: (_) {},
                  onInput: (_, {typed = false}) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    for (final frame in frames) {
      terminal.write(base64Decode(frame['data'] as String));
    }
    await tester.pumpAndSettle();
    await binding.traceAction(() async {
      for (var repeat = 0; repeat < 8; repeat++) {
        for (final frame in frames) {
          terminal.write(base64Decode(frame['data'] as String));
          await tester.pump(const Duration(milliseconds: 32));
        }
        await tester.pump(const Duration(milliseconds: 150));
      }
    }, reportKey: 'codex_sync_redraw');
    await tester.pumpWidget(const SizedBox());
    focus.dispose();
    terminal.dispose();
  });
}
