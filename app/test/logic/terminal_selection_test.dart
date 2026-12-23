import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/terminal_selection.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:xterm/xterm.dart';

Uint8List _utf8(String text) => Uint8List.fromList(utf8.encode(text));

void main() {
  test('反向跨列選取保留空格與實際換行；桌面模式反白貼合文字尾端，觸控模式維持整列反白', () {
    final terminal = Terminal()..resize(20, 5);
    terminal.write('a b\r\nc d\r\ne f');
    final selection = TerminalSelection();
    final lines = terminal.buffer.lines;
    selection.begin(lines[2], 3);
    selection.extend(lines[0], 0);
    expect(selection.text(terminal), 'a b\nc d\ne f');
    // 桌面滑鼠模式（clampToContent: true）：每列反白收在實際文字尾端。
    expect(selection.columns(lines[0], 20, buffer: terminal.buffer, clampToContent: true), (start: 0, end: 3));
    expect(selection.columns(lines[1], 20, buffer: terminal.buffer, clampToContent: true), (start: 0, end: 3));
    expect(selection.columns(lines[2], 20, buffer: terminal.buffer, clampToContent: true), (start: 0, end: 3));
    // 觸控模式（預設 clampToContent: false）：跨列中間列整列反白，尾端與選取欄位對齊。
    expect(selection.columns(lines[0], 20), (start: 0, end: 20));
    expect(selection.columns(lines[1], 20), (start: 0, end: 20));
    expect(selection.columns(lines[2], 20), (start: 0, end: 3));
    selection.clear();
    expect(selection.hasSelection, isFalse);
    selection.dispose();
  });

  test('自動折行不插入換行，寬字的半格選取保留完整文字', () {
    final terminal = Terminal()..resize(6, 5);
    terminal.write('ab中文cd');
    final lines = terminal.buffer.lines;
    final selection = TerminalSelection();
    selection.begin(lines[0], 3);
    selection.extend(lines[1], 2);
    expect(selection.text(terminal), '中文cd');
    expect(selection.columns(lines[0], 6, buffer: terminal.buffer, clampToContent: true), (start: 2, end: 6));
    selection.begin(lines[0], 0);
    selection.extend(lines[0], 3);
    expect(selection.text(terminal), 'ab中');
    selection.dispose();
  });

  test('自動折行邊界的空白不會把兩個單詞黏在一起', () {
    final terminal = Terminal()..resize(6, 5);
    terminal.write('ab cd ef');
    final lines = terminal.buffer.lines;
    final selection = TerminalSelection();
    selection.begin(lines[0], 0);
    selection.extend(lines[1], 2);
    expect(selection.columns(lines[0], 6, buffer: terminal.buffer, clampToContent: true), (start: 0, end: 6));
    expect(selection.text(terminal), 'ab cd ef');
    selection.dispose();
  });

  test('環形緩衝淘汰選取列後不會複製到新的列', () {
    final terminal = Terminal(maxLines: 30)..resize(10, 2);
    terminal.write('first\r\nsecond');
    final selection = TerminalSelection();
    selection.begin(terminal.buffer.lines[0], 0);
    selection.extend(terminal.buffer.lines[1], 6);
    terminal.write(List.generate(40, (index) => '\r\nrow $index').join());
    expect(selection.hasSelection, isFalse);
    expect(selection.text(terminal), '');
    selection.dispose();
  });

  test('hitTerminalCell 與 resolveMouseSelection：捲動偏移、全形字左右半格、行尾空白與同列防手抖', () {
    final session = SessionTerminal(cols: 20, rows: 6);
    addTearDown(session.dispose);
    // 第 8 列含英文與雙寬漢字「中文」（欄 0:a, 1:b, 2-3:中, 4-5:文, 6:e, 7:f，contentEnd=8）。
    final linesText = List.generate(12, (i) => i == 8 ? 'ab中文ef' : 'row-$i-text').join('\r\n');
    session.write(_utf8(linesText));
    final term = session.terminal;
    const cell = (width: 6.5, height: 14.0);
    // 模擬往上捲動停在第 6 列頂端（scrollOffset = 6 * 14 = 84），畫面 dy = 2 * 14 + 7 即對應第 8 列。
    const scrollOffset = 6 * 14.0;

    // 1. 按在「中」（欄 2..4）的右半格（dx = 3.6 * 6.5），往右拖到「文」（欄 4..6）的左半格（dx = 4.2 * 6.5）：
    //    完整包覆「中文」（欄 2..6），不漏選「中」也不切半字。
    final downOnWideRight = hitTerminalCell(
      term.buffer,
      20,
      local: const Offset(3.6 * 6.5, 2 * 14.0 + 12.0),
      scrollOffset: scrollOffset,
      cell: cell,
    )!;
    expect((downOnWideRight.line.index, downOnWideRight.startCol, downOnWideRight.endCol), (8, 2, 4));

    // 同列橫拉時手往下微偏 2px（docY = 8*14 + 14 + 2.0，在防手抖範圍內），仍保持在第 8 列不亂跨行。
    final slightDrift = hitTerminalCell(
      term.buffer,
      20,
      local: const Offset(4.2 * 6.5, 3 * 14.0 + 2.0),
      scrollOffset: scrollOffset,
      cell: cell,
      anchorLineIndex: downOnWideRight.line.index,
    )!;
    expect(slightDrift.line.index, 8);
    final wideRange = resolveMouseSelection(term.buffer, 20, anchor: downOnWideRight, current: slightDrift)!;
    final selection = TerminalSelection()..select(wideRange.start, wideRange.end);
    expect(selection.text(term), '中文');

    // 真正往下拖進第 9 列中間（docY = 9*14 + 7.0）：正常延伸到第 9 列（row-9-text 的前 5 個字 row-9）。
    final nextRowHit = hitTerminalCell(
      term.buffer,
      20,
      local: const Offset(4.2 * 6.5, 3 * 14.0 + 7.0),
      scrollOffset: scrollOffset,
      cell: cell,
      anchorLineIndex: downOnWideRight.line.index,
    )!;
    expect(nextRowHit.line.index, 9);
    final crossRow = resolveMouseSelection(term.buffer, 20, anchor: downOnWideRight, current: nextRowHit)!;
    selection.select(crossRow.start, crossRow.end);
    expect(selection.text(term), '中文ef\nrow-9');

    // 2. 反向拖選：從「文」左半格往左拖到「中」右半格，同樣完整選取「中文」。
    final reverseRange = resolveMouseSelection(term.buffer, 20, anchor: slightDrift, current: downOnWideRight)!;
    selection.select(reverseRange.start, reverseRange.end);
    expect(selection.text(term), '中文');

    // 3. 在行尾空白處（dx = 12 * 6.5 > 8 * 6.5）橫拉：不產生幽靈選取。
    final blankA = hitTerminalCell(
      term.buffer,
      20,
      local: const Offset(12 * 6.5, 2 * 14.0 + 6.0),
      scrollOffset: scrollOffset,
      cell: cell,
    )!;
    final blankB = hitTerminalCell(
      term.buffer,
      20,
      local: const Offset(17 * 6.5, 2 * 14.0 + 6.0),
      scrollOffset: scrollOffset,
      cell: cell,
    )!;
    expect(blankA.trailing, isTrue);
    expect(resolveMouseSelection(term.buffer, 20, anchor: blankA, current: blankB), isNull);

    // 4. 從上一行行尾空白往下拉入下一行，或從下一行反向往上拖到上一行行尾空白：起點自動從下一行第 0 欄開始，不帶前導空換行。
    final fromBlankDown = resolveMouseSelection(term.buffer, 20, anchor: blankA, current: nextRowHit)!;
    selection.select(fromBlankDown.start, fromBlankDown.end);
    expect(selection.text(term), 'row-9');

    final reverseToBlankUp = resolveMouseSelection(term.buffer, 20, anchor: nextRowHit, current: blankA)!;
    selection.select(reverseToBlankUp.start, reverseToBlankUp.end);
    expect(selection.text(term), 'row-9');

    // 5. 同一列從第 0 欄往左拉出網格左緣（local.dx < 0）：保留首字元選取不被清掉。
    final col0Hit = hitTerminalCell(
      term.buffer,
      20,
      local: const Offset(0.3 * 6.5, 2 * 14.0 + 6.0),
      scrollOffset: scrollOffset,
      cell: cell,
    )!;
    final leftOutsideHit = hitTerminalCell(
      term.buffer,
      20,
      local: const Offset(-12.0, 2 * 14.0 + 6.0),
      scrollOffset: scrollOffset,
      cell: cell,
      anchorLineIndex: col0Hit.line.index,
    )!;
    expect((leftOutsideHit.startCol, leftOutsideHit.endCol), (0, 0));
    final keepCol0 = resolveMouseSelection(term.buffer, 20, anchor: col0Hit, current: leftOutsideHit)!;
    selection.select(keepCol0.start, keepCol0.end);
    expect(selection.text(term), 'a');

    // 6. 往下跨列拖到網格左側之外（local.dx < 0）：落在下一列第 0 欄之前，不多選到下一列的第一個字。
    final crossLeftOutside = hitTerminalCell(
      term.buffer,
      20,
      local: const Offset(-12.0, 5 * 14.0 + 6.0),
      scrollOffset: scrollOffset,
      cell: cell,
    )!;
    expect((crossLeftOutside.line.index, crossLeftOutside.startCol, crossLeftOutside.endCol), (11, 0, 0));
    final threeLinesOnly = resolveMouseSelection(term.buffer, 20, anchor: col0Hit, current: crossLeftOutside)!;
    selection.select(threeLinesOnly.start, threeLinesOnly.end);
    expect(selection.text(term), 'ab中文ef\nrow-9-text\nrow-10-text\n');
    expect(selection.columns(term.buffer.lines[11], 20, buffer: term.buffer, clampToContent: true), (start: 0, end: 0));
    selection.dispose();
  });

  test('寬字在最後一欄自動換行留空時，lineContentEnd 不包含補位空格；三擊選邏輯行與全選準確', () {
    final session = SessionTerminal(cols: 7, rows: 6);
    addTearDown(session.dispose);
    // 7 欄寫入 'abcdef中文xyz\r\n獨立行'：
    // 第 0 列 'abcdef'（第 6 欄留空補位），第 1 列 '中文xyz'（isWrapped），第 2 列 '獨立行'。
    session.write(_utf8('abcdef中文xyz\r\n獨立行'));
    final term = session.terminal;
    final lines = term.buffer.lines;
    expect(lines[1].isWrapped, isTrue);
    expect(lineContentEnd(lines[0], 7, continues: true, nextStartsWide: lines[1].getWidth(0) == 2), 6);

    // 三擊折行長行的任意一列（第 0 列或第 1 列）皆選取整條邏輯行，不含第 2 列。
    final logical0 = logicalLineAt(term, lines[0])!;
    final logical1 = logicalLineAt(term, lines[1])!;
    expect(logical0, logical1);
    final selection = TerminalSelection()..select(logical0.start, logical0.end);
    expect(selection.text(term), 'abcdef中文xyz');

    // 全選：包含所有有效輸出列，不含第 3..5 列的底部空白列。
    expect(selection.selectAll(term), isTrue);
    expect(selection.range!.end.line.index, 2);
    expect(selection.text(term), 'abcdef中文xyz\n獨立行');
    selection.dispose();
  });

  test('雙擊與三擊拖曳延伸：extendWordSelection 與 extendLineSelection 正向與反向皆準確', () {
    final session = SessionTerminal(cols: 20, rows: 5);
    addTearDown(session.dispose);
    session.write(_utf8('alpha 中文路径 gamma\r\nsecond line here\r\nthird line'));
    final term = session.terminal;
    final lines = term.buffer.lines;
    const cell = (width: 6.5, height: 14.0);

    final anchorWord = wordAt(term, lines[0], 7)!; // '中文路径'
    final selection = TerminalSelection();

    // 往左拖到 'alpha'
    final hitLeft = hitTerminalCell(term.buffer, 20, local: const Offset(2.2 * 6.5, 5.0), scrollOffset: 0, cell: cell)!;
    final extendedLeft = extendWordSelection(term, anchorWord, hitLeft);
    selection.select(extendedLeft.start, extendedLeft.end);
    expect(selection.text(term), 'alpha 中文路径');

    // 往右拖到 'gamma'
    final hitRight = hitTerminalCell(
      term.buffer,
      20,
      local: const Offset(15.2 * 6.5, 5.0),
      scrollOffset: 0,
      cell: cell,
    )!;
    final extendedRight = extendWordSelection(term, anchorWord, hitRight);
    selection.select(extendedRight.start, extendedRight.end);
    expect(selection.text(term), '中文路径 gamma');

    // 邏輯行延伸：從第 1 列往上拖到第 0 列、往下拖到第 2 列
    final anchorLine = logicalLineAt(term, lines[1])!;
    final upLines = extendLineSelection(term, anchorLine, lines[0]);
    selection.select(upLines.start, upLines.end);
    expect(selection.text(term), 'alpha 中文路径 gamma\nsecond line here');

    final downLines = extendLineSelection(term, anchorLine, lines[2]);
    selection.select(downLines.start, downLines.end);
    expect(selection.text(term), 'second line here\nthird line');
    selection.dispose();
  });

  test('長按與雙擊選詞：路徑、網址、選項整段；括號、引號、空白隔開；空白處沒有詞', () {
    final terminal = Terminal()..resize(40, 5);
    terminal.write('\$ cat "/srv/a b.txt" (--flag=on) x');
    final line = terminal.buffer.lines[0];
    String? word(int column) {
      final found = wordAt(terminal, line, column);
      if (found == null) return null;
      final selection = TerminalSelection()..select(found.start, found.end);
      final text = selection.text(terminal);
      selection.dispose();
      return text;
    }

    expect(word(0), r'$');
    expect(word(3), 'cat');
    expect(word(8), '/srv/a');
    expect(word(14), 'b.txt');
    expect(word(22), '--flag=on');
    expect(word(1), isNull);
    expect(word(6), isNull);
    expect(word(39), isNull);
  });

  test('長按與雙擊選詞：寬字的第二格算同一個字，自動折行的接著選，換行的不接', () {
    final terminal = Terminal()..resize(10, 5);
    terminal.write('ok 中文/路径\r\nabcdefghijklmn\r\nnext');
    final lines = terminal.buffer.lines;
    String text(TerminalSelectionRange? found) {
      final selection = TerminalSelection()..select(found!.start, found.end);
      final value = selection.text(terminal);
      selection.dispose();
      return value;
    }

    // 「中」佔第 3、4 格，「文」佔第 5、6 格：按在第二格也選得到整個詞。
    expect(text(wordAt(terminal, lines[0], 4)), '中文/路径');
    expect(text(wordAt(terminal, lines[0], 6)), '中文/路径');
    // 「路径」折到下一列，從下一列按也接回上一列。
    expect(lines[1].isWrapped, isTrue);
    expect(text(wordAt(terminal, lines[1], 0)), '中文/路径');
    // 第二行折成兩列，按哪一列都是整段；真的換行的下一行不接。
    expect(text(wordAt(terminal, lines[2], 2)), 'abcdefghijklmn');
    expect(text(wordAt(terminal, lines[3], 1)), 'abcdefghijklmn');
    expect(text(wordAt(terminal, lines[4], 0)), 'next');
  });
}
