// 選取座標回歸：滑鼠在同一行拖動時只能選到該行，外層位置與介面縮放不能改變選到的文字。
// 對話使用反向捲動清單，另有共用選字工具列的容器；以真實 Conversation 檢查容器之間的座標換算。
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/api/models.dart' show Approval, ApprovalQuestion;
import 'package:tap_code/pages/session/approval.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'approval_test.dart' show proceed;
import 'conversation_test.dart' show Fixed;

const _pane = ValueKey('selection-coordinate-pane');

String _line(int index) => 'line_${index.toString().padLeft(3, '0')} alpha beta gamma';

Widget selectionScreen({
  required int size,
  required double top,
  required bool markdown,
  int count = 60,
  bool separate = false,
  bool touch = false,
  Widget? footer,
  double sidebar = 240,
  List<TranscriptEvent>? rows,
}) {
  final text = List.generate(count, _line).join(markdown ? '\n\n' : '\n');
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    builder: (context, child) => UiScale(
      touch: touch,
      size: size,
      child: TapThemeScope(brightness: Brightness.light, child: child!),
    ),
    home: Column(
      children: [
        SizedBox(height: top),
        Expanded(
          child: Row(
            children: [
              SizedBox(width: sidebar),
              Expanded(
                child: SizedBox.expand(
                  key: _pane,
                  child: Conversation(
                    feed: Fixed(
                      rows ??
                          [
                            if (separate)
                              for (var index = 0; index < count; index++)
                                AssistantEvent(uuid: 'a$index', at: index, text: _line(index))
                            else
                              AssistantEvent(uuid: 'a', at: 1, text: text),
                          ],
                    ),
                    agent: 'claude',
                    live: false,
                    onMissing: (_) {},
                    onQuote: (_, _) {},
                    footer: footer,
                    reply: markdown ? (text, image) => MarkdownView(text, image: image) : null,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 130),
      ],
    ),
  );
}

StaticSelectionContainerDelegate _selection(WidgetTester tester) => tester
    .widgetList<SelectionContainer>(
      find.descendant(of: find.byType(Conversation), matching: find.byType(SelectionContainer)),
    )
    .map((container) => container.delegate)
    .whereType<StaticSelectionContainerDelegate>()
    .first;

({RenderParagraph paragraph, int start, int end, Offset a, Offset b, int line}) _target(WidgetTester tester) {
  final pane = tester.getRect(find.byKey(_pane));
  final paragraphs = tester.renderObjectList<RenderParagraph>(
    find.descendant(of: find.byType(Conversation), matching: find.byType(RichText)),
  );
  for (final paragraph in paragraphs) {
    final text = paragraph.text.toPlainText();
    for (var index = 0; index < 400; index++) {
      final start = text.indexOf(_line(index));
      if (start < 0) continue;
      final end = start + 'line_000 alpha'.length;
      final caret = paragraph.getOffsetForCaret(TextPosition(offset: start), Rect.zero);
      final lineHeight = paragraph
          .getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: start + 1))
          .first;
      final a = paragraph.localToGlobal(Offset(caret.dx + 0.2, (lineHeight.top + lineHeight.bottom) / 2));
      if (a.dy < pane.top + 100 || a.dy > pane.bottom - 100) continue;
      final endCaret = paragraph.getOffsetForCaret(TextPosition(offset: end), Rect.zero);
      final b = paragraph.localToGlobal(Offset(endCaret.dx + 0.2, (lineHeight.top + lineHeight.bottom) / 2));
      return (paragraph: paragraph, start: start, end: end, a: a, b: b, line: index);
    }
  }
  throw StateError('畫面中央沒有可供拖選的回覆');
}

Offset _linePoint(WidgetTester tester, int line, {bool end = false}) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find
        .descendant(
          of: find.byType(Conversation),
          matching: find.byWidgetPredicate(
            (widget) => widget is RichText && widget.text.toPlainText().contains(_line(line)),
          ),
        )
        .first,
  );
  final start = paragraph.text.toPlainText().indexOf(_line(line));
  final at = start + (end ? 'line_000 alpha'.length : 0);
  final box = paragraph.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: start + 1)).first;
  final caret = paragraph.getOffsetForCaret(TextPosition(offset: at), Rect.zero);
  return paragraph.localToGlobal(Offset(caret.dx + 0.2, (box.top + box.bottom) / 2));
}

ScrollableState _scrollable(WidgetTester tester) => tester.state<ScrollableState>(
  find.descendant(of: find.byType(Conversation), matching: find.byType(Scrollable)).first,
);

Future<void> _drag(WidgetTester tester, Offset a, Offset b) async {
  final drag = await tester.startGesture(a, kind: PointerDeviceKind.mouse);
  await tester.pump();
  for (var step = 1; step <= 6; step++) {
    await drag.moveTo(Offset.lerp(a, b, step / 6)!);
    await tester.pump(const Duration(milliseconds: 16));
  }
  await drag.up();
  await drag.removePointer();
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('只有 Markdown 回覆時：跨行程式碼前後的普通文字與第二段程式碼都可拖選', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 1060);
    addTearDown(tester.view.reset);
    const head = 'BEFORELEFT';
    const first = '$head `inline tag with many short words on a wrapping line` MIDDLE';
    const both = '$first `second tag` AFTEREND then follow.';
    Future<void> show(String text, double side) async {
      await tester.pumpWidget(
        selectionScreen(
          size: 14,
          top: 0,
          markdown: true,
          sidebar: side,
          rows: [AssistantEvent(uuid: 'same-reply', at: 1, text: text)],
        ),
      );
      await tester.pumpAndSettle();
    }

    try {
      await show(head, 970);
      await show(first, 970);
      await show(both, 970);
      for (final side in [970.0, 650.0, 970.0]) {
        await show(both, side);
        final p = tester.renderObject<RenderParagraph>(
          find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().startsWith(head)).first,
        );
        final source = p.text.toPlainText();
        Offset edge(int i, {bool after = false}) {
          final r = p.getBoxesForSelection(TextSelection(baseOffset: i, extentOffset: i + 1)).first.toRect();
          return p.localToGlobal(Offset(after ? r.right - 0.2 : r.left + 0.2, r.center.dy));
        }

        for (final pair in [('BEFORELEFT', 'BEFORELEFT'), ('second', 'second'), ('BEFORELEFT', 'AFTEREND')]) {
          final start = source.indexOf(pair.$1), end = source.indexOf(pair.$2) + pair.$2.length;
          final expected = source.substring(start, end).replaceAll(RegExp('[\u2060\uFFFC]'), '');
          for (final reverse in [false, true]) {
            final a = edge(start), b = edge(end - 1, after: true);
            await _drag(tester, reverse ? b : a, reverse ? a : b);
            expect(_selection(tester).getSelectedContent()?.plainText, expected, reason: '宽度 $side、反向 $reverse');
            tester.state<SelectionAreaState>(find.byType(SelectionArea)).selectableRegion.clearSelection();
            await tester.pump(const Duration(milliseconds: 500));
          }
        }
      }
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }
  });

  testWidgets('尚無對話紀錄時收到的計畫審批可選取與引用，操作按鈕不參與選取', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 860);
    addTearDown(tester.view.reset);
    final card = WaitingCard(
      agent: 'claude',
      approval: const Approval(
        id: 'plan',
        tool: 'ExitPlanMode',
        summary: 'Review plan',
        detailKind: 'markdown',
        detail: '## Review title\n\n- first item\n\n`inline code`\n\n```sh\nscript text\n```',
      ),
      onDecide: (decision, {message, answers, option, persist = false}) {},
      onTerminal: () {},
    );
    try {
      for (final hasHistory in [false, true]) {
        await tester.pumpWidget(
          selectionScreen(
            size: 14,
            top: 0,
            sidebar: 890,
            markdown: true,
            footer: card,
            rows: [if (hasHistory) AssistantEvent(uuid: 'later', at: 1, text: 'Next reply')],
          ),
        );
        await tester.pumpAndSettle();
        for (final word in ['Review title', 'first item', 'inline code', 'script text']) {
          final p = tester.renderObject<RenderParagraph>(
            find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(word)).first,
          );
          final start = p.text.toPlainText().indexOf(word);
          final boxes = p.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: start + word.length));
          final left = boxes.first.toRect(), right = boxes.last.toRect();
          await _drag(
            tester,
            p.localToGlobal(Offset(left.left + 0.2, left.center.dy)),
            p.localToGlobal(Offset(right.right - 0.2, right.center.dy)),
          );
          expect(_selection(tester).getSelectedContent()?.plainText.trim(), word);
          expect(find.text('引用'), findsOneWidget);
          tester.state<SelectionAreaState>(find.byType(SelectionArea)).selectableRegion.clearSelection();
          await tester.pump(const Duration(milliseconds: 500));
        }
        final button = tester.renderObject<RenderParagraph>(
          find.descendant(of: find.text('批准并开始'), matching: find.byType(RichText)),
        );
        expect(button.registrar, isNull);
      }
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }
  });
  testWidgets('折疊思考只參與可見行的選取，後續標題、正文與引用都能獨立拖選', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 1060);
    addTearDown(tester.view.reset);
    final thought = List.generate(10, (i) => '第$i段混合文字内容').join('');
    const reply = '# Heading first\n\nBody second\n\n> Quoted third\n\nLast paragraph';
    await tester.pumpWidget(
      selectionScreen(
        size: 14,
        top: 0,
        markdown: true,
        sidebar: 970,
        rows: [
          ThinkingEvent(uuid: 't', at: 1, text: thought),
          AssistantEvent(uuid: 'a', at: 2, text: reply),
          RecapEvent(at: 3, text: 'Recap'),
        ],
      ),
    );
    await tester.pumpAndSettle();
    final region = tester.state<SelectionAreaState>(find.byType(SelectionArea)).selectableRegion;
    String selected() => _selection(tester).getSelectedContent()?.plainText ?? '';
    RenderParagraph paragraph(String text) => tester.renderObject<RenderParagraph>(
      find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText(includeSemanticsLabels: false) == text).first,
    );
    Offset point(String text, int offset) {
      final p = paragraph(text);
      final box = p.getBoxesForSelection(TextSelection(baseOffset: offset, extentOffset: offset + 1)).first;
      return p.localToGlobal(Offset(box.left + 0.2, box.toRect().center.dy));
    }

    Future<void> clear() async {
      region.clearSelection();
      await tester.pump(const Duration(milliseconds: 500));
    }

    try {
      for (final text in ['Heading first', 'Body second', 'Quoted third', 'Last paragraph']) {
        await _drag(tester, point(text, 0), point(text, 6));
        expect(selected().trim(), text.substring(0, 6), reason: '應選到游標所在行 $text');
        await clear();
      }
      // 用實際行框取得可見尾端，避免把固定的字型換行數當作正確答案。
      final p = paragraph(thought);
      RenderObject? clip = p.parent;
      while (clip != null && clip is! RenderClipRect) {
        clip = clip.parent;
      }
      final limit = (clip! as RenderBox).localToGlobal(Offset(0, (clip as RenderBox).size.height)).dy;
      final firstHidden = List.generate(thought.length, (i) => i).firstWhere((i) => point(thought, i).dy >= limit);
      expect(firstHidden, greaterThan(1));
      final visible = thought.substring(0, firstHidden);
      final hidden = thought.substring(firstHidden);
      for (final reverse in [false, true]) {
        final a = point(thought, 0), b = point('Body second', 4);
        await _drag(tester, reverse ? b : a, reverse ? a : b);
        expect(selected(), contains(visible));
        expect(selected(), isNot(contains(thought.substring(0, firstHidden + 1))));
        expect(selected(), contains('Body'));
        await clear();
      }
      region.selectAll(SelectionChangedCause.keyboard);
      await tester.pump();
      expect(selected(), contains(visible));
      expect(selected(), isNot(contains(hidden)));
      await clear();
      await tester.tap(find.text('展开').first);
      await tester.pumpAndSettle();
      await _drag(tester, point(thought, firstHidden), point(thought, firstHidden + 3));
      expect(selected(), hidden.substring(0, 3));
      await tester.tap(find.text('收起').first);
      await tester.pumpAndSettle();
      expect(selected(), isNot(contains(hidden.substring(0, 3))));
      await _drag(tester, point('Body second', 0), point('Body second', 4));
      expect(selected().trim(), 'Body');
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }
  });
  for (final size in [13, 14]) {
    for (final top in [0.0, 180.0]) {
      for (final markdown in [false, true]) {
        testWidgets('字號 $size、頂部 $top、${markdown ? 'Markdown' : '純文字'}：拖選位置不隨捲動或外框偏移', (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(1280, 860);
          addTearDown(tester.view.reset);
          try {
            await tester.pumpWidget(selectionScreen(size: size, top: top, markdown: markdown));
            await tester.pumpAndSettle();
            final scrollable = tester.state<ScrollableState>(
              find.descendant(of: find.byType(Conversation), matching: find.byType(Scrollable)).first,
            );
            for (final scroll in [0.0, 220.0]) {
              scrollable.position.jumpTo(scroll);
              await tester.pumpAndSettle();
              final target = _target(tester);
              final expected = target.paragraph.text.toPlainText().substring(target.start, target.end);
              final before = scrollable.position.pixels;
              final drag = await tester.startGesture(target.a, kind: PointerDeviceKind.mouse);
              await tester.pump();
              for (var step = 1; step <= 6; step++) {
                await drag.moveTo(Offset.lerp(target.a, target.b, step / 6)!);
                await tester.pump(const Duration(milliseconds: 16));
              }
              await drag.up();
              await drag.removePointer();
              await tester.pumpAndSettle();
              final selected = _selection(tester).getSelectedContent()?.plainText ?? '';
              expect(
                selected.trim(),
                expected,
                reason: '游標行 ${target.line}，全域端點 ${target.a}→${target.b}，捲動 $before→${scrollable.position.pixels}',
              );
              expect(scrollable.position.pixels, closeTo(before, 0.01), reason: '游標在視口中央拖動不應自動捲動');
              tester.state<SelectionAreaState>(find.byType(SelectionArea)).selectableRegion.clearSelection();
              await tester.pump();
            }
          } finally {
            await tester.pumpWidget(const SizedBox());
            await tester.pump(const Duration(seconds: 1));
          }
        });
      }
    }
  }

  for (final size in [12, 15]) {
    testWidgets('字號 $size：長對話捲動 4000 後仍選中游標所在行', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 860);
      addTearDown(tester.view.reset);
      try {
        await tester.pumpWidget(selectionScreen(size: size, top: 180, markdown: false, count: 400));
        await tester.pumpAndSettle();
        final scrollable = _scrollable(tester);
        scrollable.position.jumpTo(4000);
        await tester.pumpAndSettle();
        final target = _target(tester);
        await _drag(tester, target.a, target.b);
        expect(_selection(tester).getSelectedContent()?.plainText.trim(), _line(target.line).substring(0, 14));
        expect(scrollable.position.pixels, 4000);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      }
    });
  }

  for (final size in [12, 14, 15]) {
    testWidgets('字號 $size：跨 Markdown 段落選好後捲動，文字與端點跟著原內容移動', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 860);
      addTearDown(tester.view.reset);
      try {
        await tester.pumpWidget(selectionScreen(size: size, top: 180, markdown: true));
        await tester.pumpAndSettle();
        final scrollable = _scrollable(tester);
        scrollable.position.jumpTo(220);
        await tester.pumpAndSettle();
        final target = _target(tester);
        await _drag(tester, target.a, _linePoint(tester, target.line + 1, end: true));
        final selected = _selection(tester).getSelectedContent()!.plainText;
        expect(selected.trim(), '${_line(target.line)}\n${_line(target.line + 1).substring(0, 14)}');
        scrollable.position.jumpTo(300);
        await tester.pumpAndSettle();
        final delegate = _selection(tester);
        expect(delegate.getSelectedContent()?.plainText, selected);
        final start = delegate.value.startSelectionPoint!;
        final selectedAt = MatrixUtils.transformPoint(delegate.getTransformTo(null), start.localPosition);
        final contentAt = _linePoint(tester, target.line);
        expect(selectedAt.dx, closeTo(contentAt.dx, 1));
        expect((selectedAt.dy - contentAt.dy).abs(), lessThan(start.lineHeight * size / 13));
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      }
    });

    testWidgets('字號 $size：拖出上緣會自動捲入舊項目並延伸選取，放手後停止捲動', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 860);
      addTearDown(tester.view.reset);
      try {
        await tester.pumpWidget(selectionScreen(size: size, top: 180, markdown: true, count: 100, separate: true));
        await tester.pumpAndSettle();
        final scrollable = _scrollable(tester);
        final target = _target(tester);
        final built = tester
            .widgetList<RichText>(find.descendant(of: find.byType(Conversation), matching: find.byType(RichText)))
            .expand((text) => RegExp('line_(\\d+)').allMatches(text.text.toPlainText()))
            .map((match) => int.parse(match.group(1)!))
            .reduce((a, b) => a < b ? a : b);
        final pane = tester.getRect(find.byKey(_pane));
        final before = scrollable.position.pixels;
        final drag = await tester.startGesture(target.a, kind: PointerDeviceKind.mouse);
        await tester.pump();
        await drag.moveTo(Offset(target.a.dx + 20, target.a.dy));
        await tester.pump();
        await drag.moveTo(Offset(target.a.dx + 20, pane.top - 30));
        for (var index = 0; index < 30; index++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(scrollable.position.pixels, greaterThan(before + 300));
        final selected = _selection(tester).getSelectedContent()?.plainText ?? '';
        final selectedLines = RegExp('line_(\\d+)').allMatches(selected).map((match) => int.parse(match.group(1)!));
        expect(selectedLines, isNotEmpty);
        expect(selectedLines.reduce((a, b) => a < b ? a : b), lessThan(built), reason: '虛擬清單新建的舊項目也必須納入選取');
        await drag.up();
        await drag.removePointer();
        await tester.pumpAndSettle();
        final stopped = scrollable.position.pixels;
        final finished = _selection(tester).getSelectedContent()?.plainText;
        await tester.pump(const Duration(seconds: 1));
        expect(scrollable.position.pixels, closeTo(stopped, 0.01));
        scrollable.position.jumpTo(stopped + 50);
        await tester.pumpAndSettle();
        expect(_selection(tester).getSelectedContent()?.plainText, finished, reason: '自動捲動選好之後再捲，選取範圍不能跳回原端點');
        scrollable.position.jumpTo(stopped + 2000);
        await tester.pumpAndSettle();
        final chosenLine = RegExp('line_(\\d+)').allMatches(finished!).map((match) => int.parse(match.group(1)!)).last;
        final original = find.byWidgetPredicate(
          (widget) => widget is RichText && widget.text.toPlainText().contains(_line(chosenLine)),
          skipOffstage: false,
        );
        expect(original, findsOneWidget, reason: '仍被選取的起點離開快取範圍後保留');
        tester.state<SelectionAreaState>(find.byType(SelectionArea)).selectableRegion.clearSelection();
        await tester.pumpAndSettle();
        expect(original, findsNothing, reason: '清除選取後釋放已離開快取範圍的項目');
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      }
    });
  }

  for (final size in [12, 14]) {
    testWidgets('字號 $size：由下往上跨段落拖選，拖出下緣仍能向最新內容自動捲動', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 860);
      addTearDown(tester.view.reset);
      try {
        await tester.pumpWidget(selectionScreen(size: size, top: 180, markdown: true, count: 100, separate: true));
        await tester.pumpAndSettle();
        final scrollable = _scrollable(tester);
        scrollable.position.jumpTo(1500);
        await tester.pumpAndSettle();
        final target = _target(tester);
        await _drag(tester, _linePoint(tester, target.line + 1, end: true), target.a);
        expect(
          _selection(tester).getSelectedContent()?.plainText.trim(),
          '${_line(target.line)}${_line(target.line + 1).substring(0, 14)}',
        );
        tester.state<SelectionAreaState>(find.byType(SelectionArea)).selectableRegion.clearSelection();
        await tester.pump();
        final before = scrollable.position.pixels;
        final pane = tester.getRect(find.byKey(_pane));
        final drag = await tester.startGesture(target.a, kind: PointerDeviceKind.mouse);
        await tester.pump();
        await drag.moveTo(Offset(target.a.dx + 20, target.a.dy));
        await tester.pump();
        await drag.moveTo(Offset(target.a.dx + 20, pane.bottom + 30));
        for (var index = 0; index < 30; index++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(scrollable.position.pixels, lessThan(before - 300));
        await drag.up();
        await drag.removePointer();
        await tester.pumpAndSettle();
        final selected = _selection(tester).getSelectedContent()?.plainText;
        expect(selected, isNotEmpty);
        final stopped = scrollable.position.pixels;
        scrollable.position.jumpTo(stopped + 50);
        await tester.pumpAndSettle();
        expect(_selection(tester).getSelectedContent()?.plainText, selected);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      }
    });
  }

  testWidgets('單詞粒度與鍵盤延伸在捲動後保留完整單詞', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 860);
    addTearDown(tester.view.reset);
    try {
      await tester.pumpWidget(selectionScreen(size: 14, top: 180, markdown: true));
      await tester.pumpAndSettle();
      final scrollable = _scrollable(tester);
      scrollable.position.jumpTo(220);
      await tester.pumpAndSettle();
      final target = _target(tester);
      final delegate = _selection(tester);
      final start = target.a + const Offset(20, 0);
      // 模擬 SelectionArea 雙擊後拖動送給代理的單詞事件，終點停在 alpha 中間。
      delegate.dispatchSelectionEvent(SelectWordSelectionEvent(globalPosition: start));
      delegate.dispatchSelectionEvent(
        SelectionEdgeUpdateEvent.forStart(globalPosition: start, granularity: TextGranularity.word),
      );
      delegate.dispatchSelectionEvent(
        SelectionEdgeUpdateEvent.forEnd(
          globalPosition: target.b - const Offset(10, 0),
          granularity: TextGranularity.word,
        ),
      );
      await tester.pumpAndSettle();
      final selected = delegate.getSelectedContent()!.plainText;
      expect(selected.trim(), _line(target.line).substring(0, 14));
      scrollable.position.jumpTo(300);
      await tester.pumpAndSettle();
      expect(delegate.getSelectedContent()?.plainText, selected);
      delegate.dispatchSelectionEvent(
        const GranularlyExtendSelectionEvent(forward: true, isEnd: true, granularity: TextGranularity.word),
      );
      await tester.pumpAndSettle();
      final extended = delegate.getSelectedContent()!.plainText;
      expect(extended.trim(), endsWith('beta'));
      scrollable.position.jumpTo(340);
      await tester.pumpAndSettle();
      expect(delegate.getSelectedContent()?.plainText, extended);
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }
  });

  testWidgets('CLI 選項消失後滾輪與中鍵不建立選取，正文仍可拖選', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 860);
    addTearDown(tester.view.reset);
    final picked = ValueNotifier<int?>(null);
    try {
      await tester.pumpWidget(
        selectionScreen(
          size: 14,
          top: 0,
          markdown: true,
          footer: ValueListenableBuilder<int?>(
            valueListenable: picked,
            builder: (context, value, _) => value != null
                ? const SizedBox.shrink()
                : WaitingCard(
                    agent: 'claude',
                    menu: proceed,
                    onTerminal: () {},
                    onMenuPick: (value) => picked.value = value,
                  ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final label = find.text('Yes');
      final point = tester.getCenter(label);
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(of: label, matching: find.byType(RichText)),
      );
      expect(paragraph.registrar, isNull, reason: '操作按鈕不應成為對話的選取端點');
      final mouse = await tester.startGesture(point, kind: PointerDeviceKind.mouse);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(picked.value, 1);
      final scrollable = _scrollable(tester);
      final before = scrollable.position.pixels;
      await tester.sendEventToBinding(PointerScrollEvent(position: point, scrollDelta: const Offset(0, -160)));
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, greaterThan(before));
      final middle = await tester.startGesture(point, kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
      await middle.up();
      await tester.pumpAndSettle();
      expect(_selection(tester).getSelectedContent()?.plainText ?? '', isEmpty);
      final target = _target(tester);
      await _drag(tester, target.a, target.b);
      expect(_selection(tester).getSelectedContent()?.plainText.trim(), startsWith('line_'));
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      picked.dispose();
    }
  });

  testWidgets('對話底部的等待說明仍能拖選', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 860);
    addTearDown(tester.view.reset);
    try {
      await tester.pumpWidget(
        selectionScreen(size: 14, top: 180, markdown: false, footer: const Text('Permission details available here')),
      );
      await tester.pumpAndSettle();
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(of: find.text('Permission details available here'), matching: find.byType(RichText)),
      );
      final box = paragraph.getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 1)).first;
      final caret = paragraph.getOffsetForCaret(const TextPosition(offset: 10), Rect.zero);
      await _drag(
        tester,
        paragraph.localToGlobal(Offset(0.2, (box.top + box.bottom) / 2)),
        paragraph.localToGlobal(Offset(caret.dx + 0.2, (box.top + box.bottom) / 2)),
      );
      expect(_selection(tester).getSelectedContent()?.plainText.trim(), 'Permission');
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }
  });

  testWidgets('桌面平台點選提問選項（含按住超過 kPressTimeout 與微移）後滾動滾輪不觸發文字選取', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 860);
    addTearDown(() {
      tester.view.reset();
      debugDefaultTargetPlatformOverride = null;
    });
    Map<String, Object>? submitted;
    const ask = Approval(
      id: 'ask-wheel-1',
      tool: 'AskUserQuestion',
      summary: '请选择方案',
      questions: [
        ApprovalQuestion(
          header: '方案',
          question: '你希望采用哪种发布方案？',
          multiSelect: false,
          options: [(label: '方案 A', description: '继续使用当前仓库'), (label: '方案 B', description: '迁移到独立发布仓库')],
        ),
        ApprovalQuestion(
          header: '通知',
          question: '完成后需要通知哪些人？',
          multiSelect: true,
          options: [(label: '团队全员', description: '同步到团队频道'), (label: '仅负责人', description: '私信告知')],
        ),
      ],
    );
    try {
      await tester.pumpWidget(
        selectionScreen(
          size: 14,
          top: 0,
          markdown: true,
          footer: WaitingCard(
            agent: 'claude',
            approval: ask,
            onDecide: (decision, {message, answers, option, persist = false}) {
              if (answers != null) submitted = answers;
            },
            onTerminal: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. 按住滑鼠 120ms（超過 kPressTimeout 100ms）點選單選「方案 A」，隨後捲動滑鼠滾輪。
      final optA = tester.getCenter(find.text('方案 A'));
      final g1 = await tester.startGesture(optA, kind: PointerDeviceKind.mouse, buttons: kPrimaryMouseButton);
      await tester.pump(const Duration(milliseconds: 120));
      await g1.up();
      await tester.pumpAndSettle();

      final scrollable = _scrollable(tester);
      final beforeScroll = scrollable.position.pixels;
      await tester.sendEventToBinding(PointerScrollEvent(position: optA, scrollDelta: const Offset(0, -240)));
      await tester.pumpAndSettle();
      await tester.sendEventToBinding(PointerScrollEvent(position: optA, scrollDelta: const Offset(0, -240)));
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, greaterThan(beforeScroll));
      expect(_selection(tester).getSelectedContent()?.plainText ?? '', isEmpty);
      expect(_selection(tester).value.status, SelectionStatus.none);

      // 捲回底部後，伴隨 3px 微移點擊多選「团队全员」並捲動滾輪，仍不觸發選字且成功勾選。
      scrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
      final optMulti = tester.getCenter(find.text('团队全员'));
      final g2 = await tester.startGesture(optMulti, kind: PointerDeviceKind.mouse, buttons: kPrimaryMouseButton);
      await tester.pump(const Duration(milliseconds: 20));
      await g2.moveTo(optMulti + const Offset(3, 1));
      await tester.pump(const Duration(milliseconds: 20));
      await g2.up();
      await tester.pumpAndSettle();

      await tester.sendEventToBinding(PointerScrollEvent(position: optMulti, scrollDelta: const Offset(0, -200)));
      await tester.pumpAndSettle();
      expect(_selection(tester).getSelectedContent()?.plainText ?? '', isEmpty);

      // 捲回提交回答，確認兩個選項確實皆已選中。
      scrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
      await tester.tap(find.text('提交回答'));
      await tester.pumpAndSettle();
      expect(submitted, {
        '你希望采用哪种发布方案？': '方案 A',
        '完成后需要通知哪些人？': ['团队全员'],
      });

      // 往上捲動讓正文進入畫面中央，確認仍能以滑鼠正常拖選。
      scrollable.position.jumpTo(400);
      await tester.pumpAndSettle();
      final target = _target(tester);
      await _drag(tester, target.a, target.b);
      expect(_selection(tester).getSelectedContent()?.plainText.trim(), startsWith('line_'));
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }
  });

  testWidgets('桌面平台按住對話內一般點擊元件超過 kPressTimeout 後滾動滾輪不誤選文字', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 860);
    addTearDown(() {
      tester.view.reset();
      debugDefaultTargetPlatformOverride = null;
    });
    var tapped = 0;
    try {
      await tester.pumpWidget(
        selectionScreen(
          size: 14,
          top: 0,
          markdown: true,
          footer: SelectionContainer.disabled(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => tapped++,
              child: const Padding(padding: EdgeInsets.all(16), child: Text('普通点击项')),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final center = tester.getCenter(find.text('普通点击项'));
      final g = await tester.startGesture(center, kind: PointerDeviceKind.mouse, buttons: kPrimaryMouseButton);
      await tester.pump(const Duration(milliseconds: 120));
      await g.up();
      await tester.pumpAndSettle();
      expect(tapped, 1);

      final scrollable = _scrollable(tester);
      final before = scrollable.position.pixels;
      await tester.sendEventToBinding(PointerScrollEvent(position: center, scrollDelta: const Offset(0, -240)));
      await tester.pumpAndSettle();
      await tester.sendEventToBinding(PointerScrollEvent(position: center, scrollDelta: const Offset(0, -240)));
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, greaterThan(before));
      expect(_selection(tester).getSelectedContent()?.plainText ?? '', isEmpty);
      expect(_selection(tester).value.status, SelectionStatus.none);
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }
  });
}
