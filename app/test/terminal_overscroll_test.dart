// 活躍的 iOS 拖動與回彈遇到終端持續重畫，不得每格被停底更正拉回。
import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/state/session_terminal.dart';

import 'terminal_mobile_motion_test.dart' show MotionHarness, position;
import 'login_test.dart' show phone, wrap;

void main() {
  testWidgets('按住尾端回彈區持續重畫，輸出不能抵消手指拉動距離', (tester) async {
    await phone(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(Uint8List.fromList(utf8.encode(List.generate(200, (i) => 'line $i\r\n').join())));
    await tester.pumpWidget(
      wrap(
        ScrollConfiguration(
          behavior: const MaterialScrollBehavior().copyWith(physics: const BouncingScrollPhysics()),
          child: MotionHarness(terminal: terminal),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    final scroll = position(tester);
    debugPrint('OVERSCROLL physics=${scroll.physics} max=${scroll.maxScrollExtent}');
    final samples = <double>[];
    final gesture = await tester.startGesture(const Offset(160, 420));
    for (var i = 0; i < 12; i++) {
      await gesture.moveBy(const Offset(0, -8));
      await tester.pump(const Duration(milliseconds: 16));
      samples.add(scroll.pixels - scroll.maxScrollExtent);
    }
    debugPrint('OVERSCROLL samples=$samples');
    expect(scroll.pixels - scroll.maxScrollExtent, greaterThan(5));
    final held = scroll.pixels;
    for (var i = 0; i < 30; i++) {
      terminal.write(Uint8List.fromList(utf8.encode('\x1b[0m')));
      await tester.pump(const Duration(milliseconds: 16));
      expect(scroll.pixels, closeTo(held, .05), reason: '手指尚未移動，SGR重畫不能把位置修正回尾端');
    }
    await gesture.up();
    var previous = scroll.pixels - scroll.maxScrollExtent;
    for (var i = 0; i < 90; i++) {
      terminal.write(Uint8List.fromList(utf8.encode('\x1b[0m')));
      await tester.pump(const Duration(milliseconds: 16));
      final current = scroll.pixels - scroll.maxScrollExtent;
      expect(current, lessThanOrEqualTo(previous + .1), reason: '放手後回彈應持續收斂，不被重畫拉回後再次反彈');
      previous = current;
    }
    await tester.pumpAndSettle();
    expect(scroll.pixels, closeTo(scroll.maxScrollExtent, .5));
    await tester.pumpWidget(const SizedBox());
    terminal.dispose();
  });
}
