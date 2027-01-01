import 'package:flutter/widgets.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/turn_trace.dart' show TraceHead;
import 'package:tap_code/ui/markdown.dart';

import 'conversation_test.dart' show Fixed, traceButton, traceHead, view;
import 'login_test.dart' show wrap;

void main() {
  testWidgets('只看得到三行的思考在窄欄可展開，調寬後不再顯示按鈕', (tester) async {
    final feed = Fixed([UserEvent(uuid: 'u', text: '检查'), ThinkingEvent(uuid: 't', text: List.filled(70, '查').join())]);
    Future<void> show(double width) async {
      await tester.pumpWidget(
        wrap(
          Center(
            child: SizedBox(width: width, height: 440, child: view(feed)),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
    }

    await show(600);
    expect(find.text('展开'), findsNothing);
    await show(160);
    final preview = tester.getSize(find.byType(MarkdownView)).height;
    await tester.tap(find.text('展开'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(MarkdownView)).height, greaterThan(preview));
    await tester.tap(find.text('收起'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(MarkdownView)).height, preview);
    await show(600);
    expect(find.text('展开'), findsNothing);
  });

  testWidgets('寬欄僅佔兩到四行不因字元數誤折疊；超過四行才折疊，且「展开」疊於末行不另佔一行', (tester) async {
    Future<void> show(String text) async {
      await tester.pumpWidget(
        wrap(
          Center(
            child: SizedBox(
              width: 720,
              height: 440,
              child: view(Fixed([UserEvent(uuid: 'u', text: '检查'), ThinkingEvent(uuid: 't', text: text)])),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
    }

    // 160 字在寬欄僅佔 2–3 行：絕不應被折疊，也不應出現「展开」按鈕。
    await show('**${List.filled(160, 'a').join()}** 末尾');
    expect(find.text('展开'), findsNothing);
    expect(find.textContaining('末尾', findRichText: true), findsOneWidget);

    // 剛好 4 行（上限 3 行 + 1 行寬限）：折疊反而浪費互動與視覺，直接完整顯示。
    await show('第一行\n\n第二行\n\n第三行\n\n第四行');
    expect(find.text('展开'), findsNothing);
    expect(find.textContaining('第四行', findRichText: true), findsOneWidget);

    // 實際 6 行（超出 3 + 1 行）：折疊成前 3 行，且「展开」疊在末行區域內，不額外增加高度。
    await show('第一行\n\n第二行\n\n第三行\n\n第四行\n\n第五行\n\n第六行');
    expect(find.text('展开'), findsOneWidget);
    final mdRect = tester.getRect(find.byType(MarkdownView));
    final clipRect = tester.getRect(
      find.descendant(of: find.byType(MarkdownView), matching: find.byType(ClipRect)).first,
    );
    final expandRect = tester.getRect(find.text('展开'));
    expect(mdRect.height, closeTo(clipRect.height, 0.5));
    expect(expandRect.bottom, lessThanOrEqualTo(clipRect.bottom + 1));

    // 展開後顯示全文與緊湊「收起」。
    await tester.tap(find.text('展开'));
    await tester.pumpAndSettle();
    expect(find.text('收起'), findsOneWidget);
    expect(tester.getSize(find.byType(MarkdownView)).height, greaterThan(clipRect.height));
  });

  testWidgets('段間距不算另一行，預覽最後一行不能只露出半個字', (tester) async {
    final text = List.filled(150, '查').join();
    final feed = Fixed([UserEvent(uuid: 'u', text: '检查'), ThinkingEvent(uuid: 't', text: '**标题**\n\n$text')]);
    await tester.pumpWidget(
      wrap(Center(child: SizedBox(width: 180, height: 500, child: view(feed))), Brightness.light),
    );
    await tester.pumpAndSettle();
    final body = find.descendant(
      of: find.byType(MarkdownView),
      matching: find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().startsWith('查')),
    );
    final paragraph = tester.renderObject<RenderParagraph>(body);
    final boxes = paragraph.getBoxesForSelection(
      TextSelection(baseOffset: 0, extentOffset: paragraph.text.toPlainText().length),
    );
    final clip = tester.getRect(find.descendant(of: find.byType(MarkdownView), matching: find.byType(ClipRect)).first);
    // 緊湊行高下，字形可能超出行框不到半個像素；以行中線計數，另檢查邊界不會露出半行。
    final visible = boxes.where((box) => paragraph.localToGlobal(box.toRect().center).dy < clip.bottom).toList();
    expect(visible, hasLength(2));
    expect(paragraph.localToGlobal(visible.last.toRect().bottomLeft).dy, lessThanOrEqualTo(clip.bottom + 0.5));
    final hidden = boxes.firstWhere((box) => paragraph.localToGlobal(box.toRect().center).dy >= clip.bottom);
    expect(clip.bottom - paragraph.localToGlobal(hidden.toRect().topLeft).dy, lessThanOrEqualTo(0.5));
  });

  testWidgets('步驟內的思考預設只佔一行，點擊直接展開完整全文、再點收起', (tester) async {
    final feed = Fixed([
      UserEvent(uuid: 'u', text: '检查'),
      ToolEvent(uuid: 't', id: 'read', name: 'Read', summary: 'file.txt'),
    ]);
    feed.timeline.items.whereType<StepsItem>().single.steps.add(
      ThinkingStep(key: 'reasoning', text: [for (var i = 1; i <= 24; i++) '第 $i 段'].join('\n\n\n')),
    );
    await tester.pumpWidget(wrap(view(feed, live: true), Brightness.light));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    // 進行中步驟自動展開，但思考那一列預設收合為單行（只寫第一句，不寫「思考」二字，讀屏保留「思考：」）。
    expect(find.byType(MarkdownView), findsNothing);
    expect(find.text('思考'), findsNothing);
    expect(find.bySemanticsLabel(RegExp(r'^思考：第 1 段')), findsOneWidget);
    expect(find.textContaining('第 1 段'), findsOneWidget);
    expect(find.textContaining('第 24 段', findRichText: true), findsNothing);

    // 點擊思考列直接展開全文，無 3 行截斷、無額外「展开／收起」連結，且連續空行合併為一個。
    await tester.tap(find.bySemanticsLabel(RegExp(r'^思考：第 1 段')));
    await tester.pump(const Duration(milliseconds: 200));
    final md = tester.widget<MarkdownView>(find.byType(MarkdownView));
    expect(md.text.contains('\n\n\n'), isFalse);
    expect(find.textContaining('第 24 段', findRichText: true), findsOneWidget);
    expect(find.text('展开'), findsNothing);
    expect(find.text('收起'), findsNothing);

    // 再次點擊思考列收起。
    await tester.tap(find.bySemanticsLabel(RegExp(r'^思考：第 1 段')));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(MarkdownView), findsNothing);
    expect(find.text('file.txt', findRichText: true), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  // 網頁端 Conversation.tsx 的 Thought：思考一秒以上才寫「思考了 Xs」；有內容、沒有時長（或不到一秒）時不寫小標；既沒時長也沒
  // 內容時寫「思考」。
  testWidgets('思考的小標照網頁端：不到一秒不寫時長，有內容時不另外寫「思考」', (tester) async {
    Future<void> show(ThinkingEvent thought) async {
      await tester.pumpWidget(wrap(view(Fixed([UserEvent(uuid: 'u', text: '检查'), thought])), Brightness.light));
      await tester.pumpAndSettle();
    }

    await show(ThinkingEvent(uuid: 't', text: '先看配置'));
    expect(find.textContaining('先看配置', findRichText: true), findsOneWidget);
    expect(find.text('思考'), findsNothing);
    expect(find.textContaining('思考了'), findsNothing);

    await show(ThinkingEvent(uuid: 't', text: '先看配置', ms: 400));
    expect(find.text('思考'), findsNothing);
    expect(find.textContaining('思考了'), findsNothing);

    await show(ThinkingEvent(uuid: 't', text: '先看配置', ms: 2300));
    expect(find.text('思考了 2s'), findsOneWidget);

    await show(ThinkingEvent(uuid: 't', ms: 2300));
    expect(find.text('思考了 2s'), findsOneWidget);
    expect(find.text('思考'), findsNothing);

    // 沒有內容、想不到一秒（Claude Code 預設不存思考內容）：只寫「思考」。
    await show(ThinkingEvent(uuid: 't', ms: 400));
    expect(find.text('思考'), findsOneWidget);
    expect(find.textContaining('思考了'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('步驟純文字說明在寬欄不到十二行不因字元數誤折疊；超過上限才折疊且不另佔一行', (tester) async {
    // 400 個英文字元在寬欄（720px）僅佔約 4 行，不應被舊的 360 字硬切觸發折疊。
    final medium = List.filled(40, 'abcdefghij').join();
    await tester.pumpWidget(
      wrap(
        Center(
          child: SizedBox(
            width: 720,
            height: 500,
            child: view(
              Fixed([
                UserEvent(uuid: 'u', text: '检视'),
                ToolEvent(uuid: 't', id: 'read', name: 'Read', summary: 'a.dart', description: medium),
                ResultEvent(uuid: 'r', id: 'read', ok: true, text: List.generate(11, (i) => 'line $i').join('\n')),
              ]),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(traceButton());
    await tester.pumpAndSettle();
    await tester.tap(find.text('读取'));
    await tester.pumpAndSettle();
    // 400 字單段說明與 11 行輸出（上限 10 行 + 1 行寬限）均不應被折疊。
    expect(find.text('展开'), findsNothing);

    // 14 行輸出（超出 10 + 1 行）：折疊成 10 行，且「展开」疊於末行右側不增加額外高度。
    await tester.pumpWidget(
      wrap(
        Center(
          child: SizedBox(
            width: 720,
            height: 500,
            child: view(
              Fixed([
                UserEvent(uuid: 'u', text: '检视'),
                ToolEvent(uuid: 't2', id: 'read2', name: 'Read', summary: 'b.dart'),
                ResultEvent(
                  uuid: 'r2',
                  id: 'read2',
                  ok: true,
                  text: List.generate(14, (i) => 'output line $i').join('\n'),
                ),
              ]),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    if (!tester.widget<TraceHead>(traceHead()).open) {
      await tester.tap(traceButton());
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('b.dart', findRichText: true));
    await tester.pumpAndSettle();
    expect(find.text('展开'), findsOneWidget);
    expect(tester.widget<Text>(find.textContaining('output line 0')).maxLines, 10);
    await tester.tap(find.text('展开'));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.textContaining('output line 0')).maxLines, isNull);
    expect(find.text('收起'), findsOneWidget);
  });
}
