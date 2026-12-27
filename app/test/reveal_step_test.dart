// 跳到對話裡的某一步（交付卡的測試記錄，網頁端 chatScroll 的 revealStep）：收著的過程、步驟組、命令組都展開，那一步
// 展開看輸出。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/theme/theme.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed, commandRound, traceHead;
import 'login_test.dart' show wrap;

void main() {
  testWidgets('跳到那一步：過程、步驟組、命令組展開，那一步展開看輸出；收下後清掉', (tester) async {
    await phone(tester);
    final feed = Fixed(commandRound());
    final steps = feed.timeline.items.whereType<StepsItem>().first;
    final step = steps.steps.whereType<ToolStep>().firstWhere((item) => item.id == 'test');
    final target = ValueNotifier<StepTarget?>(null);
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => ColoredBox(
            color: TapTheme.colorsOf(context).bg,
            child: Conversation(feed: feed, agent: 'claude', live: false, onMissing: (_) {}, stepTarget: target),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    // 這一輪做完了：過程收著，看不到步驟。
    expect(traceHead('9s'), findsOneWidget);
    expect(find.text('运行单元测试'), findsNothing);
    target.value = (item: steps.key, step: step.key, serial: 1);
    await tester.pumpAndSettle();
    expect(find.text('运行单元测试'), findsOneWidget);
    // 那一步展開了：看得到那次的輸出。
    expect(find.textContaining('Tests  1 failed | 12 passed (13)'), findsOneWidget);
    // 別的命令沒有跟著展開。
    expect(find.textContaining('0 problems'), findsNothing);
    expect(target.value, isNull);
    // 展開的狀態照樣記著：收起那一步之後不會又被打開。
    await tester.tap(find.text('运行单元测试'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Tests  1 failed | 12 passed (13)'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
