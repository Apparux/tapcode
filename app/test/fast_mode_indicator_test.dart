import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/option_menu.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show wrap;

void main() {
  for (final touch in [true, false]) {
    for (final size in [13, 18]) {
      testWidgets('快速模式與模型基線對齊，切換不改變列高（touch=$touch size=$size）', (tester) async {
        tester.view.physicalSize = const Size(1280, 860);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        Future<void> show(bool fast) => tester.pumpWidget(
          wrap(
            UiScale(
              touch: touch,
              size: size,
              child: Center(
                child: SizedBox(
                  width: 220,
                  child: OptionPair(
                    model: OptionChip(
                      text: 'GPT-6.1-Codex',
                      label: '模型',
                      look: ChipLook.model,
                      after: fast ? const FastModeIndicator() : null,
                    ),
                    effort: const OptionChip(text: 'High', label: '思考强度', look: ChipLook.effort),
                  ),
                ),
              ),
            ),
            Brightness.light,
          ),
        );
        await show(false);
        final before = tester.getRect(find.byType(OptionPair));
        await show(true);
        final model = tester.renderObject<RenderParagraph>(find.text('GPT-6.1-Codex'));
        final effort = tester.renderObject<RenderParagraph>(find.text('High'));
        double baseline(RenderParagraph text) =>
            text.localToGlobal(Offset(0, text.getDryBaseline(text.constraints, TextBaseline.alphabetic)!)).dy;
        final icon = tester.getRect(
          find.descendant(of: find.byType(FastModeIndicator), matching: find.byType(TapIconView)),
        );
        final scale = size / 13;
        final unit = touch ? 1.0 : desktopPx;
        expect(icon.width, closeTo(12 * unit * scale, 0.01));
        expect(icon.height, closeTo(12 * unit * scale, 0.01));
        expect(baseline(model), closeTo(baseline(effort), 0.01));
        expect(baseline(model) - icon.center.dy, closeTo(4 * unit * scale, 0.01));
        expect(tester.getRect(find.byType(OptionPair)).height, closeTo(before.height, 0.01));
        expect(tester.takeException(), isNull);
      });
    }
  }
}
