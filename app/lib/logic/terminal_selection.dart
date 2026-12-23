// 終端選取保留列物件，不保留畫面座標；捲回新增與環形緩衝淘汰列時，不會改選到別段輸出。
import 'dart:math' as math;
import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';

import 'terminal_fit.dart' show CellSize;

typedef TerminalSelectionPoint = ({BufferLine line, int column});
typedef TerminalSelectionRange = ({TerminalSelectionPoint start, TerminalSelectionPoint end});

/// 游標在終端網格命中的字元格：[startCol]..[endCol) 為完整字元範圍（單寬 1 格、全形寬字 2 格），
/// 落在行尾實際文字右側空白處時 [trailing] 為真且兩端皆為 [contentEnd]。
typedef TerminalCellHit = ({BufferLine line, int startCol, int endCol, int contentEnd, bool trailing});

const _visibleLookMask = CellAttr.underline | CellAttr.strikethrough | CellAttr.inverse;

/// 比較兩個選取點的先後順序。
int compareSelectionPoints(TerminalSelectionPoint a, TerminalSelectionPoint b) {
  final lineDiff = a.line.index.compareTo(b.line.index);
  return lineDiff != 0 ? lineDiff : a.column.compareTo(b.column);
}

/// 一列實際有內容（非空白字元、或帶有底色／底線／刪除線／反白）的尾端欄位索引（`0..maxCols`）。
/// 若下一列為自動折行（[continues] 為真），整列連折行前空白皆屬同一邏輯長行；惟寬字元在末欄換行留空時停在 `maxCols - 1`。
int lineContentEnd(BufferLine line, int maxCols, {bool continues = false, bool nextStartsWide = false}) {
  final limit = math.min(line.length, maxCols);
  if (limit <= 0) return 0;
  if (continues) {
    if (nextStartsWide &&
        limit >= 2 &&
        line.getCodePoint(limit - 1) == 0 &&
        line.getWidth(limit - 1) == 1 &&
        (line.getBackground(limit - 1) & CellColor.typeMask) == CellColor.normal) {
      return limit - 1;
    }
    return limit;
  }
  var end = 0;
  var wide = false;
  for (var col = 0; col < limit; col++) {
    final code = line.getCodePoint(col);
    if (wide) {
      wide = false;
      if (code == 0) continue;
    }
    final width = line.getWidth(col) == 2 ? 2 : 1;
    wide = width == 2;
    final hasBg = (line.getBackground(col) & CellColor.typeMask) != CellColor.normal;
    final decorated = (line.getAttributes(col) & _visibleLookMask) != 0;
    if ((code != 0 && code != 0x20) || hasBg || decorated) {
      end = math.min(limit, col + width);
    }
  }
  return end;
}

bool _continuesAt(Buffer buffer, int index) {
  final lines = buffer.lines;
  return index + 1 < lines.length && lines[index + 1].isWrapped;
}

bool _startsWideAt(Buffer buffer, int index) {
  final lines = buffer.lines;
  return index + 1 < lines.length && lines[index + 1].length > 0 && lines[index + 1].getWidth(0) == 2;
}

int _contentEndAt(Buffer buffer, int index, int cols) => lineContentEnd(
  buffer.lines[index],
  cols,
  continues: _continuesAt(buffer, index),
  nextStartsWide: _startsWideAt(buffer, index),
);

/// 網格本地座標 [local]（已由 `RenderBox.globalToLocal` 消化介面縮放與鏡像縮放）加上捲動偏移 [scrollOffset]，
/// 換算為游標所在的字元格。當選取仍在起點同一列時傳入 [anchorLineIndex]，提供微小垂直防手抖邊界，只在真正越過行時才跨行。
TerminalCellHit? hitTerminalCell(
  Buffer buffer,
  int cols, {
  required Offset local,
  required double scrollOffset,
  required CellSize cell,
  int? anchorLineIndex,
}) {
  final lines = buffer.lines;
  if (lines.length == 0 || cols <= 0 || cell.width <= 0 || cell.height <= 0) return null;
  final docY = local.dy + scrollOffset;
  int row;
  if (anchorLineIndex != null && anchorLineIndex >= 0 && anchorLineIndex < lines.length) {
    final slop = math.min(3.0, cell.height * 0.22);
    final top = anchorLineIndex * cell.height;
    final bottom = top + cell.height;
    if (docY >= top - slop && docY < bottom + slop) {
      row = anchorLineIndex;
    } else {
      row = (docY / cell.height).floor().clamp(0, lines.length - 1);
    }
  } else {
    row = (docY / cell.height).floor().clamp(0, lines.length - 1);
  }

  final line = lines[row];
  final continues = row + 1 < lines.length && lines[row + 1].isWrapped;
  final nextWide = row + 1 < lines.length && lines[row + 1].length > 0 && lines[row + 1].getWidth(0) == 2;
  final contentEnd = lineContentEnd(line, cols, continues: continues, nextStartsWide: nextWide);

  if (local.dx < 0) {
    return (line: line, startCol: 0, endCol: 0, contentEnd: contentEnd, trailing: contentEnd == 0);
  }
  if (local.dx >= contentEnd * cell.width) {
    return (line: line, startCol: contentEnd, endCol: contentEnd, contentEnd: contentEnd, trailing: true);
  }

  final rawCol = (local.dx / cell.width).floor().clamp(0, contentEnd - 1);
  final int startCol;
  final int endCol;
  if (rawCol > 0 && line.getWidth(rawCol - 1) == 2) {
    startCol = rawCol - 1;
    endCol = math.min(cols, rawCol + 1);
  } else if (line.getWidth(rawCol) == 2) {
    startCol = rawCol;
    endCol = math.min(cols, rawCol + 2);
  } else {
    startCol = rawCol;
    endCol = math.min(cols, rawCol + 1);
  }
  return (line: line, startCol: startCol, endCol: endCol, contentEnd: contentEnd, trailing: false);
}

/// 依按下時的字元格 [anchor] 與拖曳中的字元格 [current] 計算選取範圍：
/// - 同一行尾空白處拖曳不產生選取；
/// - 同一有效字元格內拖曳選取該完整字元（單寬 1 格、全形寬字 2 格）；
/// - 跨字元或跨列時，兩端完整包覆起訖字元格；若從上一行非空行尾空白往下拖入下一非折行列，起點自下一列行首算起。
TerminalSelectionRange? resolveMouseSelection(
  Buffer buffer,
  int cols, {
  required TerminalCellHit anchor,
  required TerminalCellHit current,
}) {
  final lines = buffer.lines;
  if (!anchor.line.attached || !current.line.attached) return null;
  final aRow = anchor.line.index;
  final cRow = current.line.index;

  if (aRow == cRow && anchor.startCol == current.startCol && anchor.endCol == current.endCol) {
    if (anchor.trailing || anchor.startCol == anchor.endCol) return null;
    return (start: (line: anchor.line, column: anchor.startCol), end: (line: anchor.line, column: anchor.endCol));
  }

  final forward =
      cRow > aRow ||
      (cRow == aRow &&
          (current.startCol > anchor.startCol ||
              (current.startCol == anchor.startCol && current.endCol >= anchor.endCol)));
  final startHit = forward ? anchor : current;
  var startLine = startHit.line;
  var startCol = startHit.startCol;
  final endLine = forward ? current.line : anchor.line;
  final endCol = forward ? current.endCol : anchor.endCol;

  // 起點落在上一行非空文字右側空白且選取跨入下一非折行列時（無論正向往下拖或反向往上拖），不包含上一行行尾空白與前導空換行。
  if (startHit.trailing &&
      startHit.contentEnd > 0 &&
      startLine.index < endLine.index &&
      startLine.index + 1 < lines.length &&
      !lines[startLine.index + 1].isWrapped) {
    startLine = lines[startLine.index + 1];
    startCol = 0;
  }

  if (startLine.index == endLine.index && startCol >= endCol) return null;

  // 若選取完全落在終端底部尚未輸出的空白列之間，不產生幽靈選取。
  var anyContent = false;
  for (var y = startLine.index; y <= endLine.index && y < lines.length; y++) {
    final continues = y + 1 < lines.length && lines[y + 1].isWrapped;
    final nextWide = y + 1 < lines.length && lines[y + 1].length > 0 && lines[y + 1].getWidth(0) == 2;
    if (lineContentEnd(lines[y], cols, continues: continues, nextStartsWide: nextWide) > 0) {
      anyContent = true;
      break;
    }
  }
  if (!anyContent) return null;

  return (start: (line: startLine, column: startCol), end: (line: endLine, column: endCol));
}

class TerminalSelection extends ChangeNotifier {
  TerminalSelectionPoint? _anchor;
  TerminalSelectionPoint? _extent;

  void begin(BufferLine line, int column) {
    _anchor = (line: line, column: column);
    _extent = _anchor;
    notifyListeners();
  }

  void extend(BufferLine line, int column) {
    if (_anchor == null) return;
    final next = (line: line, column: column);
    if (_extent == next) return;
    _extent = next;
    notifyListeners();
  }

  /// 一次換掉兩端（滑鼠字元格拖選、雙擊選詞、三擊選行、手機長按選詞、拖把手）。
  void select(TerminalSelectionPoint anchor, TerminalSelectionPoint extent) {
    if (_anchor == anchor && _extent == extent) return;
    _anchor = anchor;
    _extent = extent;
    notifyListeners();
  }

  /// 全選終端所有有效輸出範圍（排除底部尚未寫入的空白列）。
  bool selectAll(Terminal terminal) {
    final lines = terminal.buffer.lines;
    final width = terminal.viewWidth;
    BufferLine? firstLine;
    BufferLine? lastLine;
    var lastEnd = 0;
    for (var y = 0; y < lines.length; y++) {
      final continues = y + 1 < lines.length && lines[y + 1].isWrapped;
      final nextWide = y + 1 < lines.length && lines[y + 1].length > 0 && lines[y + 1].getWidth(0) == 2;
      final end = lineContentEnd(lines[y], width, continues: continues, nextStartsWide: nextWide);
      if (end > 0) {
        firstLine ??= lines[y];
        lastLine = lines[y];
        lastEnd = end;
      }
    }
    if (firstLine == null || lastLine == null) {
      clear();
      return false;
    }
    select((line: firstLine, column: 0), (line: lastLine, column: lastEnd));
    return true;
  }

  void clear() {
    if (_anchor == null) return;
    _anchor = _extent = null;
    notifyListeners();
  }

  TerminalSelectionRange? get range {
    final anchor = _anchor;
    final extent = _extent;
    if (anchor == null || extent == null || !anchor.line.attached || !extent.line.attached) return null;
    if (anchor == extent) return null;
    final forward = compareSelectionPoints(anchor, extent) < 0;
    var start = forward ? anchor : extent;
    var end = forward ? extent : anchor;
    // 寬字的第二格不是獨立文字：選到半個字時保留整個字，複製不產生缺字。
    if (start.column > 0 && start.column <= start.line.length && start.line.getWidth(start.column - 1) == 2) {
      start = (line: start.line, column: start.column - 1);
    }
    if (end.column > 0 && end.column < end.line.length && end.line.getWidth(end.column - 1) == 2) {
      end = (line: end.line, column: end.column + 1);
    }
    return (start: start, end: end);
  }

  bool get hasSelection => range != null;

  /// 一列要反白的欄位（右端不含）。[clampToContent] 為真時（桌面滑鼠選字）貼合該列實際內容尾端，不把行尾無字空白整片反白；
  /// 為假時（手機觸控選字）跨列中間列維持整列反白，並使反白邊緣與選取把手位置一致。
  ({int start, int end})? columns(BufferLine line, int width, {Buffer? buffer, bool clampToContent = false}) {
    final selected = range;
    if (selected == null || line.index < selected.start.line.index || line.index > selected.end.line.index) return null;
    if (!clampToContent) {
      final start = identical(line, selected.start.line) ? selected.start.column : 0;
      final end = identical(line, selected.end.line) ? selected.end.column : width;
      final clampedStart = start.clamp(0, width);
      return (start: clampedStart, end: end.clamp(clampedStart, width));
    }
    final lines = buffer?.lines;
    final continues = lines != null && line.index + 1 < lines.length && lines[line.index + 1].isWrapped;
    final nextWide =
        lines != null &&
        line.index + 1 < lines.length &&
        lines[line.index + 1].length > 0 &&
        lines[line.index + 1].getWidth(0) == 2;
    final contentEnd = lineContentEnd(line, width, continues: continues, nextStartsWide: nextWide);
    final rawStart = identical(line, selected.start.line) ? selected.start.column : 0;
    final rawEnd = identical(line, selected.end.line) ? math.min(selected.end.column, contentEnd) : contentEnd;
    final clampedStart = rawStart.clamp(0, contentEnd);
    final clampedEnd = rawEnd.clamp(clampedStart, contentEnd);
    return (start: clampedStart, end: clampedEnd);
  }

  String text(Terminal terminal) {
    final selected = range;
    if (selected == null) return '';
    final buffer = terminal.buffer;
    final lines = buffer.lines;
    final result = StringBuffer();
    for (var y = selected.start.line.index; y <= selected.end.line.index && y < lines.length; y++) {
      final line = lines[y];
      if (y > selected.start.line.index && !line.isWrapped) result.write('\n');
      final columns = this.columns(line, line.length, buffer: buffer, clampToContent: true)!;
      final row = StringBuffer();
      for (var x = columns.start; x < columns.end; x++) {
        if (x > 0 && line.getWidth(x - 1) == 2) continue;
        final code = line.getCodePoint(x);
        row.writeCharCode(code == 0 ? 32 : code);
      }
      // 自動折行前的空白屬於原文；只有實際換行尾端才移除終端補齊的空白。
      final continues = y < selected.end.line.index && y + 1 < lines.length && lines[y + 1].isWrapped;
      result.write(continues ? row : row.toString().trimRight());
    }
    return result.toString();
  }
}

/// 終端緩衝區是否有任何非空白輸出（控制右鍵選單「全选」是否可用）。
bool hasTerminalContent(Terminal terminal) {
  final buffer = terminal.buffer;
  final lines = buffer.lines;
  final width = terminal.viewWidth;
  for (var y = 0; y < lines.length; y++) {
    if (_contentEndAt(buffer, y, width) > 0) return true;
  }
  return false;
}

/// 雙擊、長按選詞時隔開詞的字（xterm.js wordSeparator 的預設）：空白、括號、引號。路徑、網址、命令的選項整段是一個詞。
const _separators = ' ()[]{}\'",`';

/// 這一格是不是詞的一部分（寬字的第二格照前一格算）。
bool _inWord(BufferLine line, int column) {
  if (column < 0 || column >= line.length) return false;
  if (column > 0 && line.getWidth(column - 1) == 2) column--;
  final code = line.getCodePoint(column);
  return code != 0 && !_separators.contains(String.fromCharCode(code));
}

/// 這一格的寬（寬字 2，其他 1）。
int _cellWidth(BufferLine line, int column) => line.getWidth(column) == 2 ? 2 : 1;

/// 雙擊或手機長按選詞：[line] 第 [column] 格所在的詞的兩端（右端不含）。自動折行的列接著找（長的路徑、網址
/// 折到下一列也整段選起來）。游標下是空白或隔開詞的字時回傳 null。
TerminalSelectionRange? wordAt(Terminal terminal, BufferLine line, int column) {
  if (!line.attached || column < 0 || column >= line.length) return null;
  if (column > 0 && line.getWidth(column - 1) == 2) column--;
  if (!_inWord(line, column)) return null;
  final lines = terminal.buffer.lines;
  // 往左：到列首時，這一列是上一列折下來的就接著往上一列的尾巴找。
  var startLine = line;
  var start = column;
  while (true) {
    var previous = start - 1;
    if (previous > 0 && startLine.getWidth(previous - 1) == 2) previous--;
    if (previous < 0) {
      final index = startLine.index;
      if (!startLine.isWrapped || index == 0) break;
      final above = lines[index - 1];
      var last = above.length - 1;
      if (last > 0 && above.getWidth(last - 1) == 2) last--;
      if (!_inWord(above, last)) break;
      startLine = above;
      start = last;
      continue;
    }
    if (!_inWord(startLine, previous)) break;
    start = previous;
  }
  // 往右：到列尾時，下一列是這一列折下來的就接著往下找。
  var endLine = line;
  var end = column + _cellWidth(line, column);
  while (true) {
    if (end >= endLine.length) {
      final index = endLine.index;
      if (index + 1 >= lines.length) break;
      final below = lines[index + 1];
      if (!below.isWrapped || !_inWord(below, 0)) break;
      endLine = below;
      end = 0;
    }
    if (!_inWord(endLine, end)) break;
    end += _cellWidth(endLine, end);
  }
  return (start: (line: startLine, column: start), end: (line: endLine, column: math.min(end, endLine.length)));
}

/// 三擊選取整條邏輯行：合併同一邏輯行前後所有自動折行（`isWrapped`）的列，右端停在該邏輯行實際內容尾端。
TerminalSelectionRange? logicalLineAt(Terminal terminal, BufferLine line) {
  if (!line.attached) return null;
  final lines = terminal.buffer.lines;
  if (lines.length == 0) return null;
  var startIndex = line.index.clamp(0, lines.length - 1);
  while (startIndex > 0 && lines[startIndex].isWrapped) {
    startIndex--;
  }
  var endIndex = line.index.clamp(0, lines.length - 1);
  while (endIndex + 1 < lines.length && lines[endIndex + 1].isWrapped) {
    endIndex++;
  }
  final endCol = lineContentEnd(lines[endIndex], terminal.viewWidth);
  if (startIndex == endIndex && endCol == 0) return null;
  return (start: (line: lines[startIndex], column: 0), end: (line: lines[endIndex], column: endCol));
}

/// 雙擊後按著拖曳：以詞（無詞處退回字元格邊界）為單位延伸選取。
TerminalSelectionRange extendWordSelection(
  Terminal terminal,
  TerminalSelectionRange anchorWord,
  TerminalCellHit current,
) {
  final over = current.trailing ? null : wordAt(terminal, current.line, current.startCol);
  final probe = (line: current.line, column: current.startCol);
  if (compareSelectionPoints(probe, anchorWord.start) < 0) {
    final left = over?.start ?? probe;
    return (start: left, end: anchorWord.end);
  }
  final fallbackEnd = (line: current.line, column: current.endCol);
  final candidate = over?.end ?? fallbackEnd;
  final right = compareSelectionPoints(candidate, anchorWord.end) < 0 ? anchorWord.end : candidate;
  return (start: anchorWord.start, end: right);
}

/// 三擊後按著拖曳：以整條邏輯行為單位延伸選取。
TerminalSelectionRange extendLineSelection(
  Terminal terminal,
  TerminalSelectionRange anchorLine,
  BufferLine currentLine,
) {
  final over = logicalLineAt(terminal, currentLine);
  if (currentLine.index < anchorLine.start.line.index) {
    final left = over?.start ?? (line: currentLine, column: 0);
    return (start: left, end: anchorLine.end);
  }
  if (currentLine.index > anchorLine.end.line.index) {
    final endCol = lineContentEnd(currentLine, terminal.viewWidth);
    final right = over?.end ?? (line: currentLine, column: endCol);
    return (start: anchorLine.start, end: right);
  }
  return anchorLine;
}
