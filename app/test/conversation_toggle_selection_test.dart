// 點擊展開／關閉防誤觸文字選取回歸：滑鼠在對話內的折疊列、步驟標題、命令組、步驟列與「展开／收起」按鈕上
// 伴隨微幅移動或快速連點時，必須穩定切換展開狀態，且不觸發外層 SelectionArea 的文字選擇；正文拖選與觸控捲動不受影響。
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'conversation_test.dart' show Fixed, traceButton;

StaticSelectionContainerDelegate _selection(WidgetTester tester) => tester
    .widgetList<SelectionContainer>(
      find.descendant(of: find.byType(Conversation), matching: find.byType(SelectionContainer)),
    )
    .map((container) => container.delegate)
    .whereType<StaticSelectionContainerDelegate>()
    .first;

String? _selectedText(WidgetTester tester) {
  final text = _selection(tester).getSelectedContent()?.plainText;
  return text == null || text.isEmpty ? null : text;
}

Widget _app({required List<TranscriptEvent> events, bool touch = false}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  builder: (context, child) => UiScale(
    touch: touch,
    size: touch ? 13 : 14,
    child: TapThemeScope(brightness: Brightness.light, child: child!),
  ),
  home: SizedBox.expand(
    child: Conversation(
      feed: Fixed(events),
      agent: 'claude',
      live: false,
      onMissing: (_) {},
      onQuote: (_, _) {},
      reply: (text, image) => MarkdownView(text, image: image),
    ),
  ),
);

List<TranscriptEvent> _sampleEvents() => [
  UserEvent(uuid: 'u1', at: 1000, text: List.generate(15, (i) => '用户长消息第 $i 行内容').join('\n')),
  ThinkingEvent(uuid: 'th1', at: 1500, ms: 2200, text: List.generate(8, (i) => '思考过程第 $i 行细节').join('\n')),
  ToolEvent(uuid: 't1', at: 2000, id: 'c1', name: 'Read', summary: 'lib/main.dart', description: '读取主入口'),
  ResultEvent(uuid: 'r1', at: 2300, id: 'c1', ok: true, text: 'void main() {}\n' * 14),
  ToolEvent(uuid: 't2', at: 2400, id: 'c2', name: 'Bash', summary: 'echo one', description: '第一条命令'),
  ResultEvent(uuid: 'r2', at: 2600, id: 'c2', ok: true, text: 'one'),
  ToolEvent(uuid: 't3', at: 2700, id: 'c3', name: 'Bash', summary: 'echo two', description: '第二条命令'),
  ResultEvent(uuid: 'r3', at: 3000, id: 'c3', ok: true, text: 'two'),
  AssistantEvent(uuid: 'a1', at: 3500, model: 'claude-opus-4-6', text: '这是可以正常拖选的正式回复段落 alpha beta。'),
  TurnEvent(at: 3600, ms: 2600, cost: 0.012),
];

/// 以滑鼠左鍵按下、移動 delta 後放開，模擬桌面常見點擊微抖或拖出按鈕外。
Future<void> _mouseClick(WidgetTester tester, Offset start, {Offset delta = Offset.zero}) async {
  final gesture = await tester.startGesture(start, kind: PointerDeviceKind.mouse, buttons: kPrimaryMouseButton);
  await tester.pump();
  if (delta != Offset.zero) {
    await gesture.moveTo(start + delta);
    await tester.pump();
  }
  await gesture.up();
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('滑鼠微移與快速連點折疊列、步驟與命令組不會觸發文字選擇', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_app(events: _sampleEvents()));
    await tester.pumpAndSettle();

    // 1. 滑鼠微移 6px 點擊步驟那一行：應展開且無文字選取。
    final fold = traceButton();
    expect(fold, findsOneWidget);
    final foldCenter = tester.getCenter(fold);
    await _mouseClick(tester, foldCenter, delta: const Offset(6, 2));
    expect(find.textContaining('2 条命令'), findsOneWidget);
    expect(_selectedText(tester), isNull);
    await _mouseClick(tester, foldCenter, delta: const Offset(-6, 1));
    expect(find.textContaining('2 条命令'), findsNothing);
    expect(_selectedText(tester), isNull);

    // 2. 快速連點兩次（展開 → 收起，間隔 50ms）：不應觸發雙擊選詞。
    final stepsCenter = foldCenter;
    final g1 = await tester.startGesture(stepsCenter, kind: PointerDeviceKind.mouse, buttons: kPrimaryMouseButton);
    await tester.pump();
    await g1.up();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('2 条命令'), findsOneWidget);
    expect(_selectedText(tester), isNull);

    final g2 = await tester.startGesture(stepsCenter, kind: PointerDeviceKind.mouse, buttons: kPrimaryMouseButton);
    await tester.pump();
    await g2.up();
    await tester.pumpAndSettle();
    expect(find.textContaining('2 条命令'), findsNothing);
    expect(_selectedText(tester), isNull);

    // 再次展開步驟並微移點擊「2 条命令」與單一步驟列。
    await _mouseClick(tester, stepsCenter, delta: const Offset(-5, 1));
    expect(find.textContaining('2 条命令'), findsOneWidget);
    expect(_selectedText(tester), isNull);

    final cmdGroup = find.textContaining('2 条命令');
    await _mouseClick(tester, tester.getCenter(cmdGroup), delta: const Offset(5, -2));
    expect(find.text('第一条命令'), findsOneWidget);
    expect(_selectedText(tester), isNull);

    final toolRow = find.text('读取主入口');
    await _mouseClick(tester, tester.getCenter(toolRow), delta: const Offset(4, 2));
    expect(find.textContaining('void main()'), findsOneWidget);
    expect(_selectedText(tester), isNull);

    // 3. 在按鈕上按下並拖出按鈕很遠再放開：取消點擊，且不觸發任何文字選取。
    final beforeOpen = find.textContaining('void main()').evaluate().isNotEmpty;
    await _mouseClick(tester, tester.getCenter(toolRow), delta: const Offset(160, 40));
    expect(find.textContaining('void main()').evaluate().isNotEmpty, beforeOpen);
    expect(_selectedText(tester), isNull);
  });

  testWidgets('點擊「展开／收起」按鈕不觸發文字選擇，正文仍可正常滑鼠拖選', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_app(events: _sampleEvents()));
    await tester.pumpAndSettle();

    // 長使用者訊息的「展开／收起」按鈕微移點擊不觸發選取。
    final toggle = find.text('展开').first;
    final toggleCenter = tester.getCenter(toggle);
    await _mouseClick(tester, toggleCenter, delta: const Offset(5, 1));
    expect(find.text('收起'), findsWidgets);
    expect(_selectedText(tester), isNull);

    // 展開後的正式回覆段落仍能以滑鼠拖曳正常選取文字。
    final reply = find.byWidgetPredicate(
      (widget) => widget is RichText && widget.text.toPlainText().contains('alpha beta'),
    );
    expect(reply, findsOneWidget);
    final paragraph = tester.renderObject<RenderParagraph>(reply);
    final plain = paragraph.text.toPlainText();
    final start = plain.indexOf('alpha');
    final end = start + 'alpha beta'.length;
    final boxStart = paragraph.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: start + 1)).first;
    final p1 = paragraph.localToGlobal(Offset(boxStart.left + 1, (boxStart.top + boxStart.bottom) / 2));
    final endCaret = paragraph.getOffsetForCaret(TextPosition(offset: end), Rect.zero);
    final p2 = paragraph.localToGlobal(Offset(endCaret.dx + 1, (boxStart.top + boxStart.bottom) / 2));

    final drag = await tester.startGesture(p1, kind: PointerDeviceKind.mouse, buttons: kPrimaryMouseButton);
    await tester.pump();
    await drag.moveTo(p2);
    await tester.pump();
    await drag.up();
    await tester.pumpAndSettle();

    expect(_selectedText(tester), contains('alpha beta'));
  });

  testWidgets('觸控在折疊按鈕上垂直滑動仍可捲動清單，不誤觸展開', (tester) async {
    tester.view.physicalSize = const Size(390, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final events = [
      for (var i = 0; i < 8; i++) ...[
        UserEvent(uuid: 'u$i', at: i * 1000, text: '提问 $i\n' * 3),
        AssistantEvent(uuid: 'a$i', at: i * 1000 + 500, text: '回答 $i\n' * 4),
      ],
      ..._sampleEvents(),
    ];
    await tester.pumpWidget(_app(events: events, touch: true));
    await tester.pumpAndSettle();

    final fold = traceButton();
    expect(fold, findsOneWidget);
    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable).first);
    final beforePixels = scrollable.position.pixels;
    await tester.dragFrom(tester.getCenter(fold), const Offset(0, 160));
    await tester.pumpAndSettle();

    // 觸控垂直滑動應該帶動清單捲動且不誤觸展開逐條記錄。
    expect(find.textContaining('2 条命令'), findsNothing);
    expect(scrollable.position.pixels, greaterThan(beforePixels));
  });
}
