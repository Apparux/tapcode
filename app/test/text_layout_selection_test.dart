// 文字引擎升級回歸：中英後備字型、組合字與表情的 UTF-16 範圍，在介面縮放與捲動後仍須複製完整字形。
// 使用真正的 Conversation 與 Markdown，避免只測沒有捲動選取代理的單一段落。
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'conversation_test.dart' show Fixed;

const _pane = ValueKey('mixed-text-selection-pane');
const _selected = '中文与 English，组合 e\u0301，表情 😀 👩🏽‍💻';

String _line(int index) => '第 ${index.toString().padLeft(3, '0')} 行：$_selected，结束。';

Widget _screen(int size, bool markdown) => MaterialApp(
  builder: (context, child) => UiScale(
    touch: false,
    size: size,
    child: TapThemeScope(brightness: Brightness.light, child: child!),
  ),
  home: Column(
    children: [
      const SizedBox(height: 180),
      Expanded(
        child: Row(
          children: [
            const SizedBox(width: 240),
            Expanded(
              child: SizedBox.expand(
                key: _pane,
                child: Conversation(
                  feed: Fixed([
                    for (var index = 0; index < 80; index++)
                      AssistantEvent(
                        uuid: 'mixed$index',
                        at: index,
                        text: markdown ? _line(index).replaceFirst('中文与 English', '**中文与 English**') : _line(index),
                      ),
                  ]),
                  agent: 'claude',
                  live: false,
                  onMissing: (_) {},
                  onQuote: (_, _) {},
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

StaticSelectionContainerDelegate _selection(WidgetTester tester) => tester
    .widgetList<SelectionContainer>(
      find.descendant(of: find.byType(Conversation), matching: find.byType(SelectionContainer)),
    )
    .map((widget) => widget.delegate)
    .whereType<StaticSelectionContainerDelegate>()
    .first;

({Offset start, Offset end}) _target(WidgetTester tester) {
  final pane = tester.getRect(find.byKey(_pane));
  final paragraphs = tester.renderObjectList<RenderParagraph>(
    find.descendant(of: find.byType(Conversation), matching: find.byType(RichText)),
  );
  for (final paragraph in paragraphs) {
    final text = paragraph.text.toPlainText();
    for (var start = text.indexOf(_selected); start >= 0; start = text.indexOf(_selected, start + _selected.length)) {
      final end = start + _selected.length;
      final boxes = paragraph.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: end));
      if (boxes.isEmpty) continue;
      final a = paragraph.getOffsetForCaret(TextPosition(offset: start), Rect.zero);
      final b = paragraph.getOffsetForCaret(TextPosition(offset: end), Rect.zero);
      final first = paragraph.localToGlobal(Offset(a.dx + 0.2, (boxes.first.top + boxes.first.bottom) / 2));
      final last = paragraph.localToGlobal(Offset(b.dx + 0.2, (boxes.last.top + boxes.last.bottom) / 2));
      if (first.dy < pane.top + 100 || last.dy > pane.bottom - 100) continue;
      return (start: first, end: last);
    }
  }
  throw StateError('畫面中央沒有可拖選的中英混排文字');
}

void main() {
  for (final size in [12, 15]) {
    for (final markdown in [false, true]) {
      testWidgets('字號$size、${markdown ? 'Markdown粗體' : '純文字'}：中英、組合字與表情拖選後捲動，字形保持完整', (tester) async {
        tester.view.physicalSize = const Size(1280, 860);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        try {
          await tester.pumpWidget(_screen(size, markdown));
          await tester.pumpAndSettle();
          final scrollable = tester.state<ScrollableState>(
            find.descendant(of: find.byType(Conversation), matching: find.byType(Scrollable)).first,
          );
          scrollable.position.jumpTo(600);
          await tester.pumpAndSettle();
          final target = _target(tester);
          final drag = await tester.startGesture(target.start, kind: PointerDeviceKind.mouse);
          await tester.pump();
          for (var step = 1; step <= 6; step++) {
            await drag.moveTo(Offset.lerp(target.start, target.end, step / 6)!);
            await tester.pump(const Duration(milliseconds: 16));
          }
          await drag.up();
          await drag.removePointer();
          await tester.pumpAndSettle();
          expect(_selection(tester).getSelectedContent()?.plainText.trim(), _selected);
          final before = scrollable.position.pixels;
          scrollable.position.jumpTo(before + 120);
          await tester.pumpAndSettle();
          expect(_selection(tester).getSelectedContent()?.plainText.trim(), _selected);
          expect(scrollable.position.pixels, closeTo(before + 120, 0.01));
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 1));
        }
      });
    }
  }
}
