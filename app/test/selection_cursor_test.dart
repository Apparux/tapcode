// 使用真實滑鼠命中與選取容器，確認文字、空白、連結、按鈕各自的游標與操作。
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/ui/selection_cursor.dart';

import 'conversation_selection_coordinates_test.dart' show selectionScreen;

void main() {
  testWidgets('可選文字為工字形，連結與按鈕保留手形，空白與停用選取不變', (tester) async {
    var links = 0;
    var buttons = 0;
    final link = TapGestureRecognizer()..onTap = () => links++;
    await tester.pumpWidget(
      MaterialApp(
        home: SelectionCursor(
          child: Scaffold(
            body: SelectionArea(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 400,
                    height: 80,
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: Builder(
                        builder: (context) => RichText(
                          key: const ValueKey('text'),
                          selectionRegistrar: SelectionContainer.maybeOf(context),
                          selectionColor: const Color(0x440000ff),
                          text: const TextSpan(text: '可选文字 alpha', style: TextStyle(fontSize: 20)),
                        ),
                      ),
                    ),
                  ),
                  Builder(
                    builder: (context) => RichText(
                      key: const ValueKey('link'),
                      selectionRegistrar: SelectionContainer.maybeOf(context),
                      selectionColor: const Color(0x440000ff),
                      text: TextSpan(text: '链接', style: const TextStyle(fontSize: 20), recognizer: link),
                    ),
                  ),
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: () => buttons++,
                      child: const SelectionContainer.disabled(child: Text('操作按钮', key: ValueKey('button'))),
                    ),
                  ),
                  const SelectionContainer.disabled(child: Text('不可选文字', key: ValueKey('disabled'))),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(700, 500));
    Future<void> expectCursor(Offset point, MouseCursor expected) async {
      await mouse.moveTo(point);
      await tester.pump();
      expect(RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1), expected);
    }

    await expectCursor(
      tester.getTopLeft(find.byKey(const ValueKey('text'))) + const Offset(5, 8),
      SystemMouseCursors.text,
    );
    await expectCursor(const Offset(350, 60), SystemMouseCursors.basic);
    await expectCursor(
      tester.getTopLeft(find.byKey(const ValueKey('link'))) + const Offset(5, 8),
      SystemMouseCursors.click,
    );
    await tester.tap(find.byKey(const ValueKey('link')));
    expect(links, 1);
    await expectCursor(
      tester.getTopLeft(find.byKey(const ValueKey('button'))) + const Offset(5, 8),
      SystemMouseCursors.click,
    );
    await tester.tap(find.byKey(const ValueKey('button')));
    expect(buttons, 1);
    await expectCursor(
      tester.getTopLeft(find.byKey(const ValueKey('disabled'))) + const Offset(5, 8),
      SystemMouseCursors.basic,
    );
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox());
    link.dispose();
  });

  for (final size in [12, 14, 15]) {
    testWidgets('字號 $size：真 Markdown 文字游標與拖選位置一致', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(SelectionCursor(child: selectionScreen(size: size, top: 80, markdown: true, count: 5)));
      await tester.pumpAndSettle();
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText().contains('line_000')).first,
      );
      final boxes = paragraph.getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 8));
      final rect = boxes.first.toRect();
      final start = paragraph.localToGlobal(Offset(rect.left + 1, rect.center.dy));
      final end = paragraph.localToGlobal(Offset(rect.right - 1, rect.center.dy));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: start);
      await tester.pump();
      expect(RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1), SystemMouseCursors.text);
      await mouse.down(start);
      await mouse.moveTo(end);
      await mouse.up();
      await tester.pump();
      expect(paragraph.selections, isNotEmpty);
      expect(paragraph.selections.first.start, lessThanOrEqualTo(1));
      expect(paragraph.selections.first.end, inInclusiveRange(7, 8));
      await mouse.removePointer();
    });
  }
}
