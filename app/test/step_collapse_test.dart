import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed, view;
import 'login_test.dart' show wrap;

List<TranscriptEvent> _round(int round, {bool live = false}) => [
  UserEvent(uuid: 'u$round', at: round * 10000, text: '问题 $round'),
  for (var step = 0; step < 60; step++) ...[
    ToolEvent(
      uuid: 't$round-$step',
      at: round * 10000 + 20 * step,
      id: 'r$round-$step',
      name: 'Read',
      summary: 'file-$step.txt',
    ),
    ResultEvent(uuid: 'r$round-$step', at: round * 10000 + 20 * step + 1, id: 'r$round-$step', ok: true, text: '结果'),
  ],
  if (!live) ...[
    AssistantEvent(uuid: 'a$round', at: round * 10000 + 2000, text: '回复 $round'),
    TurnEvent(at: round * 10000 + 2100, ms: round * 1000),
  ],
];

void main() {
  testWidgets('打開的步驟標題捲出視窗才顯示收起步驟，點按後保留標題', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(view(Fixed(_round(1, live: true)), live: true), Brightness.light));
    await tester.pump();
    final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    expect(find.text('收起步骤'), findsNothing);
    scroll.jumpTo(scroll.position.maxScrollExtent - 170);
    await tester.pump();
    await tester.pump();
    expect(find.text('收起步骤'), findsOneWidget);
    await tester.tap(find.text('收起步骤'));
    await tester.pump();
    await tester.pump();
    expect(find.text('收起步骤'), findsNothing);
    expect(find.text('60 个步骤').hitTestable(), findsOneWidget);
    expect(find.text('file-15.txt'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('兩段過程展開時全部收起；過程優先於裡面已展開的步驟', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(view(Fixed([..._round(1), ..._round(2)])), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.text('工作了 1s'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('工作了 2s'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('60 个步骤').last);
    await tester.pumpAndSettle();
    final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
    scroll.jumpTo(scroll.position.maxScrollExtent - 480);
    await tester.pumpAndSettle();
    expect(find.text('收起过程'), findsOneWidget);
    expect(find.text('收起步骤'), findsNothing);
    await tester.tap(find.text('全部收起'));
    await tester.pumpAndSettle();
    expect(find.text('收起过程'), findsNothing);
    expect(find.text('60 个步骤'), findsNothing);
    expect(find.text('工作了 1s').hitTestable(), findsOneWidget);
    expect(find.text('工作了 2s').hitTestable(), findsOneWidget);
  });
}
