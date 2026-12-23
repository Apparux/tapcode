// 在 macOS profile 模式量測手機終端逐格收合鍵盤，同時模擬 CLI 重畫。
import 'dart:convert';
import 'dart:typed_data';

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
  testWidgets('終端鍵盤收合與 CLI 重畫的逐格排版', (tester) async {
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(Uint8List.fromList(utf8.encode([for (var i = 0; i < 150; i++) 'line $i: terminal resize\r\n'].join())));
    final height = ValueNotifier<double>(0);
    final focus = FocusNode();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Center(
          child: SizedBox(
            width: 402,
            height: 650,
            child: UiScale(
              touch: true,
              child: TapThemeScope(
                brightness: Brightness.dark,
                child: ValueListenableBuilder<double>(
                  valueListenable: height,
                  builder: (context, value, _) => Padding(
                    padding: EdgeInsets.only(bottom: value),
                    child: TerminalStage(
                      terminal: terminal,
                      size: null,
                      fontSize: 12,
                      agent: 'shell',
                      mine: true,
                      direct: false,
                      connecting: false,
                      focusNode: focus,
                      onFit: terminal.resize,
                      onReader: (_) {},
                      onInput: (_, {typed = false}) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await binding.traceAction(() async {
      for (var repeat = 0; repeat < 8; repeat++) {
        final animation = AnimationController(vsync: tester, duration: const Duration(milliseconds: 700));
        animation.addListener(() {
          final value = animation.value;
          height.value = 300 * (1 - (value * 2 - 1).abs());
          terminal.write(Uint8List.fromList(utf8.encode('\x1b[0m')));
        });
        await animation.forward();
        animation.dispose();
      }
    }, reportKey: 'terminal_keyboard_resize');
    await tester.pumpWidget(const SizedBox());
    focus.dispose();
    height.dispose();
    terminal.dispose();
  });
}
