import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_find.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/ui/markdown.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'login_test.dart' show wrap;

void main() {
  test('stepOutputIsMarkdown 僅對自然語言／Markdown 步驟結果啟用，保留終端與讀檔原文', () {
    final searchStep = ToolStep(
      id: 't1',
      key: 'step-1',
      name: 'WebSearch',
      summary: 'antigravity cli',
      result: ResultEvent(id: 't1', ok: true, text: '### 結果\n- **項目一**'),
    );
    final bashStep = ToolStep(
      id: 't2',
      key: 'step-2',
      name: 'Bash',
      summary: 'echo **raw**',
      result: ResultEvent(id: 't2', ok: true, text: '**not bold**\n- raw line'),
    );
    final failedSearch = ToolStep(
      id: 't3',
      key: 'step-3',
      name: 'WebSearch',
      summary: 'err',
      result: ResultEvent(id: 't3', ok: false, text: '**Error**'),
    );
    expect(stepOutputIsMarkdown(searchStep), isTrue);
    expect(stepOutputIsMarkdown(bashStep), isFalse);
    expect(stepOutputIsMarkdown(failedSearch), isFalse);
    expect(stepBlocks(searchStep, agent: false).last.markdown, isTrue);
    expect(stepBlocks(bashStep, agent: false).last.markdown, isFalse);
  });

  testWidgets('對話步驟展開時，WebSearch 結果以 MarkdownView 渲染而非裸露語法', (tester) async {
    await phone(tester);
    final feed = Fixed([
      UserEvent(uuid: 'u1', at: 1000, text: '查一下文件'),
      ToolEvent(uuid: 't1', at: 1200, id: 't1', name: 'WebSearch', summary: 'Antigravity docs'),
      ResultEvent(uuid: 'r1', at: 2600, id: 't1', ok: true, text: '### 说明\n支持 **粗体** 与 `行内代码`'),
      AssistantEvent(uuid: 'a1', at: 3000, text: '已完成查询。', model: 'gemini-4-neon-high'),
      TurnEvent(at: 3100, ms: 2100),
    ]);
    addTearDown(feed.dispose);
    await tester.pumpWidget(
      wrap(
        Conversation(feed: feed, agent: 'agy', live: false, onMissing: (_) {}, search: false),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('工作了 2s'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1 个步骤'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('搜索网页'));
    await tester.pumpAndSettle();
    final mdFinder = find.byType(MarkdownView);
    expect(mdFinder, findsOneWidget);
    expect(tester.widget<MarkdownView>(mdFinder).text, contains('### 说明'));
    expect(find.textContaining('###'), findsNothing);
    expect(find.textContaining('**粗体**'), findsNothing);
  });
}
