import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/ui/markdown.dart';

import 'conversation_test.dart' show Fixed, traceButton, view;
import 'login_test.dart' show wrap;

void main() {
  testWidgets('思考的段落與清單更緊湊，保留字級與 Markdown 格式', (tester) async {
    const text = '**检查结构**\n\n确认第一项。\n\n确认第二项。\n\n- 读取配置\n- 验证结果';
    Future<double> height(bool compact) async {
      await tester.pumpWidget(
        wrap(
          Center(
            child: SizedBox(
              width: 320,
              child: MarkdownView(text, fontSize: 11.1429, lineHeight: compact ? 1.45 : 1.55, compact: compact),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('检查结构', findRichText: true), findsOneWidget);
      expect(find.textContaining('读取配置', findRichText: true), findsOneWidget);
      return tester.getSize(find.byType(MarkdownView)).height;
    }

    final regular = await height(false);
    final dense = await height(true);
    expect(dense, lessThan(regular * 0.9));
    // 切回正文密度要重建快取，不能沿用上一段緊湊內容的排版。
    expect(await height(false), regular);
  });

  testWidgets('Codex 思考使用緊湊排版，回覆保留正文密度', (tester) async {
    const thought = '第一段思考。\n\n第二段思考。';
    await tester.pumpWidget(
      wrap(
        view(
          Fixed([
            UserEvent(uuid: 'u', text: '检查布局'),
            ThinkingEvent(uuid: 't', text: thought, ms: 2300),
            AssistantEvent(uuid: 'a', text: '回复正文。'),
          ]),
          agent: 'codex',
          markdown: true,
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(traceButton());
    await tester.pumpAndSettle();
    // 電腦上展開記錄就看得到思考的內容，那一列寫著用時。
    expect(find.text('思考'), findsOneWidget);
    expect(find.text('2s'), findsWidgets);
    final blocks = tester.widgetList<MarkdownView>(find.byType(MarkdownView)).toList();
    expect(blocks.singleWhere((block) => block.text == thought).compact, isTrue);
    expect(blocks.singleWhere((block) => block.text == '回复正文。').compact, isFalse);
    expect(blocks.singleWhere((block) => block.text == '回复正文。').lineHeight, 1.6);
  });
}
