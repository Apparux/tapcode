// 以完整新會話首頁量收合時每一格的建置與繪製；系統鍵盤高度用 Ticker 逐格送入，不連後端。
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/keyboard_bar.dart';
import 'package:tap_code/ui/ui_scale.dart';

import '../test/new_draft_test.dart' as draft;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('鍵盤收合的完整首頁逐格排版', (tester) async {
    final workspace = draft.FakeWorkspace();
    final text = TextEditingController();
    final keyboard = ValueNotifier<double>(300);
    final page = draft.draft(workspace, text, plugins: const []);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Center(
          child: SizedBox(
            width: 402,
            height: 874,
            child: ValueListenableBuilder<double>(
              valueListenable: keyboard,
              builder: (context, height, _) => MediaQuery(
                data: MediaQueryData(
                  size: const Size(402, 874),
                  viewPadding: const EdgeInsets.only(bottom: 34),
                  viewInsets: EdgeInsets.only(bottom: height),
                ),
                child: UiScale(
                  touch: true,
                  size: 12,
                  child: TapThemeScope(
                    brightness: Brightness.light,
                    child: KeyboardBar(enabled: true, child: page),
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
        final done = AnimationController(vsync: tester, duration: const Duration(milliseconds: 350));
        done.addListener(() => keyboard.value = math.max(0, 300 * (1 - Curves.easeOut.transform(done.value))));
        await done.forward();
        done.dispose();
        keyboard.value = 300;
        await tester.pump();
      }
    }, reportKey: 'keyboard_close');
    await tester.pumpWidget(const SizedBox());
    keyboard.dispose();
    text.dispose();
    workspace.space.dispose();
    workspace.dispose();
    workspace.servers.dispose();
  });
}
