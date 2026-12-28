// 終端網格逐列編譯快取（_CompiledTerminalRow）與閱讀版視口虛擬化（CustomScrollView + SliverList）：
// - 網格往返捲動與游標閃爍期間完全命中列快取，不重排 ui.Paragraph、不重編譯列；列快取上限維持在 256 列以內。
// - 既有 BufferLine 就地覆寫（\r 回車改字或改前景／背景色）時，32 位元儲存格快照立即失效並重繪新字與新色，其餘未變列維持命中。
// - 字級縮放、深淺主題切換、背景釋放與超過 3000 段淘汰時，已釋放的 ui.Paragraph 不會被快取列誤用。
// - 1500 列緩衝在閱讀版下僅掛載可視區與 cacheExtent 視窗內的 RichText，捲至頂／底、向上捲動逆序掛載拖選與全選皆準確。
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show wrap;
import 'pages_fakes.dart' show phone1x;

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

Widget _stage({
  required SessionTerminal terminal,
  ({int cols, int rows})? size = (cols: 62, rows: 48),
  FocusNode? focus,
  bool mine = true,
  bool direct = false,
  int fontSize = 12,
  GlobalKey<TerminalStageState>? stageKey,
  Key? boundaryKey,
  ValueChanged<bool>? onReader,
}) {
  Widget child = SizedBox(
    width: 402,
    height: 649.5,
    child: TerminalStage(
      key: stageKey,
      terminal: terminal,
      size: size,
      fontSize: fontSize,
      agent: 'claude',
      mine: mine,
      direct: direct,
      connecting: false,
      focusNode: focus ?? FocusNode(),
      onFit: (_, _) {},
      onReader: onReader ?? (_) {},
      onInput: (_, {typed = false}) {},
    ),
  );
  if (boundaryKey != null) {
    child = RepaintBoundary(key: boundaryKey, child: child);
  }
  return Align(alignment: Alignment.topLeft, child: child);
}

ScrollPosition _scrollOf(WidgetTester tester) => tester
    .state<ScrollableState>(find.descendant(of: find.byType(TerminalStage), matching: find.byType(Scrollable)).first)
    .position;

Future<({int width, int height, Color Function(int x, int y) at})> _capture(
  WidgetTester tester,
  GlobalKey boundaryKey,
) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(boundaryKey));
  final (width, height, data) = (await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    final raw = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final w = image.width;
    final h = image.height;
    image.dispose();
    return (w, h, raw!);
  }))!;
  return (
    width: width,
    height: height,
    at: (x, y) {
      final offset = (y * width + x) * 4;
      return Color.fromARGB(
        data.getUint8(offset + 3),
        data.getUint8(offset),
        data.getUint8(offset + 1),
        data.getUint8(offset + 2),
      );
    },
  );
}

void main() {
  testWidgets('網格往返捲動與游標閃爍命中逐列快取：10 格捲動與閃爍零新建段落、零重編譯，快取列數受限於 256', (tester) async {
    await phone1x(tester);
    final out = StringBuffer();
    for (var i = 0; i < 160; i++) {
      out.write(
        '\x1b[38;5;${32 + (i % 120)}mrow-$i\x1b[0m '
        '\x1b[48;5;${17 + (i % 8)}m bg${i % 8} \x1b[0m '
        '中文測試 ╭────╮ █░▒\r\n',
      );
    }
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(_bytes(out.toString()));
    final focus = FocusNode();
    final stageKey = GlobalKey<TerminalStageState>();
    try {
      await tester.pumpWidget(
        wrap(_stage(terminal: terminal, focus: focus, direct: true, stageKey: stageKey), Brightness.dark),
      );
      focus.requestFocus();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final scroll = _scrollOf(tester);
      // 先從底部分段捲到頂再捲回底部，讓 160 列皆編譯進列快取（上限 256）。
      for (var step = 8; step >= 0; step--) {
        scroll.jumpTo(scroll.maxScrollExtent * (step / 8));
        await tester.pump();
      }
      for (var step = 1; step <= 8; step++) {
        scroll.jumpTo(scroll.maxScrollExtent * (step / 8));
        await tester.pump();
      }

      final paragraphsBefore = debugTerminalParagraphs;
      final compilesBefore = debugTerminalRowCompiles;
      expect(stageKey.currentState!.debugCompiledRowCount, lessThanOrEqualTo(256));
      expect(stageKey.currentState!.debugCompiledRowCount, greaterThan(40));

      // 往返捲動 10 格：所有列均命中 _CompiledTerminalRow，不新建 ui.Paragraph、不重編譯列。
      for (var frame = 0; frame < 10; frame++) {
        final fraction = frame.isEven ? (1.0 - (frame + 1) * 0.08) : (0.2 + frame * 0.07);
        scroll.jumpTo((scroll.maxScrollExtent * fraction).clamp(0.0, scroll.maxScrollExtent));
        await tester.pump(const Duration(milliseconds: 8));
      }
      expect(debugTerminalParagraphs, paragraphsBefore);
      expect(debugTerminalRowCompiles, compilesBefore);

      // 游標閃爍 10 次（每次 500ms）：僅游標狀態切換，列快取 100% 命中。
      scroll.jumpTo(scroll.maxScrollExtent);
      await tester.pump();
      for (var blink = 0; blink < 10; blink++) {
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(debugTerminalParagraphs, paragraphsBefore);
      expect(debugTerminalRowCompiles, compilesBefore);

      // 再寫入 260 列新歷史並捲過全部列：列快取嚴格維持不超過 256 列。
      final more = StringBuffer();
      for (var i = 160; i < 420; i++) {
        more.write('extra-history-line-$i abcdefg\r\n');
      }
      terminal.write(_bytes(more.toString()));
      await tester.pump();
      for (var step = 10; step >= 0; step--) {
        scroll.jumpTo(scroll.maxScrollExtent * (step / 10));
        await tester.pump();
      }
      expect(stageKey.currentState!.debugCompiledRowCount, lessThanOrEqualTo(256));
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      focus.dispose();
      terminal.dispose();
    }
  });

  testWidgets('同一 BufferLine 就地改字與改色（\\r 覆寫）：Int32List 快照立即失效並精準重繪新文字、底色與方塊色', (tester) async {
    await phone1x(tester);
    final shotKey = GlobalKey();
    final stageKey = GlobalKey<TerminalStageState>();
    final focus = FocusNode();
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(
        _bytes(
          'UNCHANGED_ROW_0\r\n'
          '\x1b[48;2;200;30;30m\x1b[38;2;255;255;255mOLD_TEXT █   \x1b[0m',
        ),
      );
    try {
      final mutatedLine = terminal.terminal.buffer.lines[1];
      await tester.pumpWidget(
        wrap(_stage(terminal: terminal, focus: focus, stageKey: stageKey, boundaryKey: shotKey), Brightness.dark),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final gridOrigin =
          tester.getTopLeft(find.byWidgetPredicate((w) => '${w.runtimeType}' == '_TerminalGrid')) -
          tester.getTopLeft(find.byKey(shotKey));
      final gx = gridOrigin.dx.round();
      final gy = gridOrigin.dy.round();
      // 一格 6×13；第 1 列（y: gy + 13..gy + 26）：第 9 欄為滿格方塊「█」（畫前景），第 11 欄為空白（畫底色）。
      final blockX = gx + 9 * 6 + 3;
      final bgX = gx + 11 * 6 + 3;
      final row1Y = gy + 13 + 6;

      final beforeShot = await _capture(tester, shotKey);
      expect(beforeShot.at(bgX, row1Y), const Color.fromARGB(255, 200, 30, 30));
      expect(beforeShot.at(blockX, row1Y), const Color.fromARGB(255, 255, 255, 255));
      final beforeTextPixels = [
        for (var x = gx; x < gx + 8 * 6; x++)
          for (var y = gy + 13; y < gy + 26; y++) beforeShot.at(x, y),
      ];

      // 以 \r 在同一列就地覆寫文字、底色與前景色：BufferLine 實例不變，僅該列快照失效並重編譯 1 列。
      final compilesBefore = debugTerminalRowCompiles;
      terminal.write(_bytes('\r\x1b[48;2;20;150;60m\x1b[38;2;250;220;80mNEW_DATA █   \x1b[0m'));
      expect(identical(terminal.terminal.buffer.lines[1], mutatedLine), isTrue);
      await tester.pump();

      expect(debugTerminalRowCompiles, compilesBefore + 1, reason: '僅就地變動的第 1 列重編譯，其餘列維持命中');
      final afterTextAndColor = await _capture(tester, shotKey);
      expect(afterTextAndColor.at(bgX, row1Y), const Color.fromARGB(255, 20, 150, 60));
      expect(afterTextAndColor.at(blockX, row1Y), const Color.fromARGB(255, 250, 220, 80));
      final afterTextPixels = [
        for (var x = gx; x < gx + 8 * 6; x++)
          for (var y = gy + 13; y < gy + 26; y++) afterTextAndColor.at(x, y),
      ];
      expect(afterTextPixels, isNot(equals(beforeTextPixels)), reason: '文字段落已隨列快照失效更新為 NEW_DATA');

      // 文字完全不變，僅就地更改 ANSI 前景色：快照仍須偵測 fgRaw 變動並更新顏色。
      final compilesBeforeFgOnly = debugTerminalRowCompiles;
      terminal.write(_bytes('\r\x1b[48;2;20;150;60m\x1b[38;2;90;230;255mNEW_DATA █   \x1b[0m'));
      expect(identical(terminal.terminal.buffer.lines[1], mutatedLine), isTrue);
      await tester.pump();

      expect(debugTerminalRowCompiles, compilesBeforeFgOnly + 1);
      final afterFgOnly = await _capture(tester, shotKey);
      expect(afterFgOnly.at(bgX, row1Y), const Color.fromARGB(255, 20, 150, 60));
      expect(afterFgOnly.at(blockX, row1Y), const Color.fromARGB(255, 90, 230, 255));
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      focus.dispose();
      terminal.dispose();
    }
  });

  testWidgets('字級變更、深淺色切換、背景釋放與超過 3000 段 LRU 淘汰時，零已釋放 Paragraph 例外', (tester) async {
    await phone1x(tester);
    final focus = FocusNode();
    final stageKey = GlobalKey<TerminalStageState>();
    // 85 列（低於 256 列快取上限）× 每列 38 個獨立色碼片段 = 3230 個不重複 (text, look) 段落，觸發 > 3000 段淘汰。
    final heavy = StringBuffer();
    for (var row = 0; row < 85; row++) {
      for (var seg = 0; seg < 38; seg++) {
        final r = (row * 3 + 40) & 0xff;
        final g = (seg * 6 + 30) & 0xff;
        final b = ((row + seg) * 5 + 80) & 0xff;
        heavy.write('\x1b[38;2;$r;$g;${b}m${String.fromCharCode(65 + (seg % 26))}');
      }
      heavy.write('\x1b[0m\r\n');
    }
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(_bytes(heavy.toString()));
    try {
      await tester.pumpWidget(
        wrap(_stage(terminal: terminal, focus: focus, fontSize: 12, stageKey: stageKey), Brightness.dark),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final scroll = _scrollOf(tester);
      // 從頂捲到底再捲回頂：第 0 列留在 _rowCache（85 <= 256），但其早期 ui.Paragraph 已被 3000 上限淘汰並 dispose；
      // 捲回頂部重繪第 0 列時透過 _CachedParagraph.disposed 自動重建，不得觸發 disposed Paragraph 錯誤。
      scroll.jumpTo(0);
      await tester.pump();
      scroll.jumpTo(scroll.maxScrollExtent);
      await tester.pump();
      expect(stageKey.currentState!.cachedParagraphCount, lessThanOrEqualTo(3000));
      scroll.jumpTo(0);
      await tester.pump();
      expect(tester.takeException(), isNull);

      // 字號縮放（12 -> 16 -> 11）與主題深淺色切換。
      for (final (size, brightness) in [
        (16, Brightness.dark),
        (16, Brightness.light),
        (11, Brightness.light),
        (12, Brightness.dark),
      ]) {
        await tester.pumpWidget(
          wrap(_stage(terminal: terminal, focus: focus, fontSize: size, stageKey: stageKey), brightness),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(stageKey.currentState!.cachedParagraphCount, greaterThan(0));
      }

      // 分頁退入背景釋放原生段落後再重繪。
      stageKey.currentState!.clearCachedParagraphs();
      expect(stageKey.currentState!.cachedParagraphCount, 0);
      expect(stageKey.currentState!.debugCompiledRowCount, 0);
      final grid = tester.allRenderObjects.firstWhere((item) => '${item.runtimeType}' == '_RenderTerminalGrid');
      grid.markNeedsPaint();
      await tester.pump();
      expect(stageKey.currentState!.cachedParagraphCount, greaterThan(0));
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      focus.dispose();
      terminal.dispose();
    }
  });

  testWidgets('1500 列緩衝閱讀版視口虛擬化：僅掛載可視與快取視窗的 RichText，捲至頂／底、逆序掛載拖選與全選皆準確', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

    final text = List.generate(1500, (i) => 'line $i: alpha beta gamma delta $i').join('\r\n');
    final terminal = SessionTerminal(cols: 120, rows: 40, maxLines: 2000)..write(_bytes(text));
    final focus = FocusNode();
    final stageKey = GlobalKey<TerminalStageState>();
    final readers = <bool>[];
    try {
      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: false,
            child: _stage(
              terminal: terminal,
              size: (cols: 120, rows: 40),
              focus: focus,
              stageKey: stageKey,
              onReader: readers.add,
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(readers, [true]);
      expect(find.descendant(of: find.byType(TerminalStage), matching: find.byType(CustomScrollView)), findsOneWidget);
      expect(
        find.descendant(of: find.byType(TerminalStage), matching: find.byType(SingleChildScrollView)),
        findsNothing,
      );

      Finder readerRichTexts() => find.descendant(
        of: find.descendant(of: find.byType(TerminalStage), matching: find.byType(CustomScrollView)),
        matching: find.byWidgetPredicate((widget) => widget is RichText),
      );

      // 1500 列緩衝僅掛載可視區加 cacheExtent 內的列（遠小於 1500 與閱讀版 800 列上限），且列快取受限於 512。
      final bottomMounted = readerRichTexts().evaluate().length;
      expect(bottomMounted, lessThan(200));
      expect(stageKey.currentState!.debugReaderCachedLineCount, lessThanOrEqualTo(512));

      final scroll = _scrollOf(tester);
      expect(scroll.pixels, closeTo(scroll.maxScrollExtent, 0.05));
      expect(find.textContaining('line 1499: alpha', findRichText: true), findsOneWidget);
      expect(find.textContaining('line 700: alpha', findRichText: true), findsNothing);

      // 從底部逐步往上捲（觸發 SliverList 向前逆序掛載前置列），再跨列滑鼠拖選驗證上下順序與換行接合。
      scroll.jumpTo(scroll.maxScrollExtent - 900);
      await tester.pump();
      scroll.jumpTo(scroll.maxScrollExtent - 1800);
      await tester.pump();
      expect(readerRichTexts().evaluate().length, lessThan(220));

      final viewportRect = tester.getRect(
        find.descendant(of: find.byType(TerminalStage), matching: find.byType(CustomScrollView)),
      );
      final visibleTexts = [
        for (final element in readerRichTexts().evaluate())
          if (element.widget case final RichText rich)
            if (rich.text.toPlainText() case final plain when plain.startsWith('line '))
              if (tester.getRect(find.byWidget(rich)) case final rect
                  when rect.top >= viewportRect.top + 56 && rect.bottom <= viewportRect.bottom - 56)
                plain,
      ];
      expect(visibleTexts.length, greaterThan(4));
      // 挑選可視區中央相鄰兩列進行滑鼠拖選與複製。
      final mid = visibleTexts.length ~/ 2 - 1;
      final firstLineText = visibleTexts[mid];
      final secondLineText = visibleTexts[mid + 1];
      final firstRect = tester.getRect(find.text(firstLineText, findRichText: true));
      final secondRect = tester.getRect(find.text(secondLineText, findRichText: true));
      expect(secondRect.top, greaterThan(firstRect.top));

      final drag = await tester.startGesture(
        Offset(firstRect.left + 1, firstRect.center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      for (final to in [
        Offset(firstRect.left + 40, firstRect.center.dy),
        Offset(firstRect.center.dx, secondRect.top + 2),
        Offset(secondRect.right - 1, secondRect.center.dy),
      ]) {
        await drag.moveTo(to);
        await tester.pump();
      }
      await drag.up();
      await drag.removePointer();
      await tester.pump();

      expect(stageKey.currentState!.selectedText, '$firstLineText\n$secondLineText');
      final modifier = defaultTargetPlatform == TargetPlatform.macOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(modifier);
      await tester.pump();
      expect(copied, '$firstLineText\n$secondLineText');

      // 捲至最頂端與最底端：掛載數皆維持在虛擬化視窗內，且全選涵蓋未掛載的全部閱讀版列（line 700..line 1499）。
      scroll.jumpTo(0);
      await tester.pump();
      expect(find.textContaining('line 700: alpha', findRichText: true), findsOneWidget);
      expect(find.textContaining('line 1499: alpha', findRichText: true), findsNothing);
      expect(readerRichTexts().evaluate().length, lessThan(200));

      tester
          .state<SelectionAreaState>(find.byType(SelectionArea))
          .selectableRegion
          .selectAll(SelectionChangedCause.toolbar);
      await tester.pump();
      final allSelected = stageKey.currentState!.selectedText;
      expect(allSelected, startsWith('line 700: alpha beta gamma delta 700\n'));
      expect(allSelected, endsWith('\nline 1499: alpha beta gamma delta 1499'));
      expect(allSelected.split('\n'), hasLength(800));

      scroll.jumpTo(scroll.maxScrollExtent);
      await tester.pump();
      expect(find.textContaining('line 1499: alpha', findRichText: true), findsOneWidget);
      expect(find.textContaining('line 700: alpha', findRichText: true), findsNothing);
      expect(readerRichTexts().evaluate().length, lessThan(200));
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      focus.dispose();
      terminal.dispose();
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS, TargetPlatform.linux}));
}
