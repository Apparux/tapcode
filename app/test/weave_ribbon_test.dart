import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/session_weave.dart';
import 'package:tap_code/logic/transcript.dart' show TranscriptEvent;
import 'package:tap_code/logic/yarn.dart';
import 'package:tap_code/pages/session/turn_trace.dart';
import 'package:tap_code/ui/weave/yarn_strip.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed, commandRound, conversation, view;
import 'login_test.dart' show wrap;

void main() {
  final dyes = WeaveDyes(dark: false, brand: 0xD97757, small: true);

  testWidgets('織帶：第一次要這條帶子的畫面也等得到圖片，不必等下一次', (tester) async {
    final woven = weaveRibbon([for (var i = 0; i < 3; i++) Stitch(StitchKind.agent, ms: 900 * i)], dyes, maxWarps: 90);
    await tester.runAsync(() async {
      final key = YarnCache.keyOf(woven.signature, 3);
      expect(YarnCache.peek(key), isNull);
      final both = Future.wait([YarnCache.weave(key, woven.cells, 3), YarnCache.weave(key, woven.cells, 3)]);
      final images = await both.timeout(const Duration(seconds: 20));
      expect(images, everyElement(isNotNull));
      for (final image in images) {
        image!.dispose();
      }
    });
  });

  testWidgets('對話：三步以上的一輪織成帶子，一兩步的不織；關閉织线時都沒有', (tester) async {
    await phone(tester);
    Future<Finder> show(List<TranscriptEvent> events, {bool on = true}) async {
      final chat = view(Fixed(events), weave: on ? dyes : null);
      await tester.pumpWidget(wrap(KeyedSubtree(key: UniqueKey(), child: chat), Brightness.light));
      await tester.pumpAndSettle();
      return find.byType(YarnStrip);
    }

    expect(await show(commandRound(), on: false), findsNothing);
    final row = find.byType(TraceHead);
    final plain = tester.getTopLeft(row);
    final strip = await show(commandRound());
    expect(strip, findsOneWidget);
    // 帶子對齊正文，下面那一列不往旁邊讓
    expect(tester.getTopLeft(row).dx, plain.dx);
    expect(tester.getTopLeft(strip).dx, lessThanOrEqualTo(plain.dx));
    expect(tester.getTopLeft(strip).dx, greaterThanOrEqualTo(12));
    expect(await show(conversation), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
