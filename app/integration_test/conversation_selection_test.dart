// 原生選取回歸：使用與座標單元測試相同的正式對話元件，驗證滑鼠拖選與觸控長按。
// flutter test integration_test/conversation_selection_test.dart -d <iOS 模擬器或 macos>
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/pages/session/conversation.dart';

import '../test/conversation_selection_coordinates_test.dart' show selectionScreen;

StaticSelectionContainerDelegate _selection(WidgetTester tester) => tester
    .widgetList<SelectionContainer>(
      find.descendant(of: find.byType(Conversation), matching: find.byType(SelectionContainer)),
    )
    .map((container) => container.delegate)
    .whereType<StaticSelectionContainerDelegate>()
    .first;

({Offset a, Offset b, String expected}) _target(WidgetTester tester) {
  final pane = tester.getRect(find.byKey(const ValueKey('selection-coordinate-pane')));
  for (final paragraph in tester.renderObjectList<RenderParagraph>(find.byType(RichText))) {
    final text = paragraph.text.toPlainText();
    for (var index = 0; index < 400; index++) {
      final label = 'line_${index.toString().padLeft(3, '0')} alpha';
      final start = text.indexOf(label);
      if (start < 0) continue;
      final box = paragraph.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: start + 1)).first;
      Offset point(int offset) {
        final caret = paragraph.getOffsetForCaret(TextPosition(offset: offset), Rect.zero);
        return paragraph.localToGlobal(Offset(caret.dx + 0.2, (box.top + box.bottom) / 2));
      }

      final a = point(start);
      if (a.dy < pane.top + 80 || a.dy > pane.bottom - 80) continue;
      return (a: a, b: point(start + label.length), expected: label);
    }
  }
  throw StateError('對話視口中沒有可選取的文字');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final markdown in [false, true]) {
    testWidgets('原生${markdown ? ' Markdown' : '純文字'}捲動後拖選仍對準游標', (tester) async {
      await tester.pumpWidget(selectionScreen(size: 14, top: 80, markdown: markdown, count: 400, sidebar: 0));
      await tester.pumpAndSettle();
      final scrollable = tester.state<ScrollableState>(
        find.descendant(of: find.byType(Conversation), matching: find.byType(Scrollable)).first,
      );
      for (final distance in [220.0, 4000.0]) {
        scrollable.position.jumpTo(distance);
        await tester.pumpAndSettle();
        final target = _target(tester);
        final drag = await tester.startGesture(target.a, kind: PointerDeviceKind.mouse);
        await tester.pump();
        for (var step = 1; step <= 8; step++) {
          await drag.moveTo(Offset.lerp(target.a, target.b, step / 8)!);
          await tester.pump(const Duration(milliseconds: 16));
        }
        await drag.up();
        await drag.removePointer();
        await tester.pumpAndSettle();
        expect(_selection(tester).getSelectedContent()?.plainText.trim(), target.expected);
        expect(scrollable.position.pixels, distance);
        tester.state<SelectionAreaState>(find.byType(SelectionArea)).selectableRegion.clearSelection();
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
  }

  testWidgets('原生觸控長按捲動後的回覆仍選中該行', (tester) async {
    const snapshot = ValueKey('selection-snapshot');
    await tester.pumpWidget(
      RepaintBoundary(
        key: snapshot,
        child: selectionScreen(size: 14, top: 80, markdown: true, count: 400, touch: true, sidebar: 0),
      ),
    );
    await tester.pumpAndSettle();
    final scrollable = tester.state<ScrollableState>(
      find.descendant(of: find.byType(Conversation), matching: find.byType(Scrollable)).first,
    );
    scrollable.position.jumpTo(4000);
    await tester.pumpAndSettle();
    final target = _target(tester);
    final touch = await tester.startGesture(target.a + const Offset(20, 0), kind: PointerDeviceKind.touch);
    await tester.pump(const Duration(milliseconds: 800));
    await touch.up();
    await tester.pumpAndSettle();
    final selected = _selection(tester).getSelectedContent()?.plainText.trim();
    expect(selected, isNotNull);
    expect(selected, isNotEmpty);
    expect(target.expected, contains(selected!));
    expect(tester.takeException(), isNull);
    final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(snapshot));
    final image = await boundary.toImage(pixelRatio: tester.view.devicePixelRatio);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File('${Directory.systemTemp.path}/tap-selection-${Platform.operatingSystem}.png');
    await file.writeAsBytes(png!.buffer.asUint8List());
    image.dispose();
    debugPrint('SELECTION_FILE ${file.path}');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });
}
