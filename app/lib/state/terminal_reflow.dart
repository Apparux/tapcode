// 終端改大小時主畫面怎麼重排（reflow），逐段照網頁端的 xterm.js 6.0（common/buffer/Buffer.ts 的 resize、_reflowLarger、
// _reflowSmaller 與 BufferReflow.ts）。xterm 套件（4.0.0）自己的做法跟它不一樣，app/test/terminal_reflow_test.dart 照
// xterm.js 跑出來的參考答案（app/tool/spec/reflow-cases.mjs）逐列比對：
// - 游標所在的那一行（含它自動折行的幾列）不重排：shell 收到改大小會自己照原本佔的列數往上清、重畫提示符；套件把它接回
//   或折開、游標又沒跟著搬，shell 清錯列（吃掉上面的字），打的字落在別處。
// - 游標上面的列接回或折開時，游標跟著內容走（沒有捲回的歷史時從下面補空列、游標往上；折開時游標往下推）。
// - 變高：游標在最後一列才往上露出捲回的歷史，不然在下面加空列（套件一律往上露出歷史，畫面上的字往下跑）。
// - 變寬：新的格子是空的（套件的列縮短時資料還留著，再變寬時舊的字又冒出來）。
// 只處理主畫面：全螢幕畫面（alt screen）沒有捲回的歷史，xterm.js 也不重排它，照套件原本的做法。
//
// 跟 xterm.js 不同：套件的總列數上限是固定的（5000 列，含畫面），xterm.js 是捲回 5000 列加畫面；存起來的游標（DECSC）
// 套件不讓外面改，不跟著挪；剛寫滿最後一欄、等著換列的游標套件只讀得到最後一欄（xterm.js 留在欄數那一格）。
import 'dart:math' as math;

import 'package:xterm/xterm.dart' show BufferLine;

/// 一格在 [BufferLine.data] 裡佔幾個 32 位元的數（字色、底色、屬性、字與寬度）。
const _cellSize = 4;

/// 改完大小的主畫面：整份的列（最後 [rows] 列是畫面）與游標（[x] 欄，[y] 是畫面裡的第幾列）。
typedef ReflowResult = ({List<BufferLine> lines, int x, int y});

/// 把主畫面從 [cols]×[rows] 改成 [newCols]×[newRows]（xterm.js 的 Buffer.resize）。[lines] 是整份的列（捲回的歷史加畫面，
/// 最後 [rows] 列是畫面），游標在畫面的第 [y] 列、第 [x] 欄；[maxLength] 是最多留幾列。傳進來的列會被改動、沿用。
ReflowResult reflowResize(
  List<BufferLine> lines, {
  required int x,
  required int y,
  required int cols,
  required int rows,
  required int newCols,
  required int newRows,
  required int maxLength,
}) {
  final state = _Reflow(List.of(lines), x, y, math.max(0, lines.length - rows), cols, maxLength);
  state.resize(newCols, newRows);
  // 畫面一定要有 [newRows] 列（xterm.js 照這樣維持；防萬一）。
  while (state.lines.length < newRows) {
    state.lines.add(BufferLine(newCols));
  }
  return (lines: state.lines, x: state.x, y: state.y);
}

class _Reflow {
  _Reflow(this.lines, this.x, this.y, this.ybase, this.cols, this.maxLength);

  List<BufferLine> lines;
  int x;
  int y;

  /// 畫面第一列在整份裡的位置（xterm.js 的 ybase）。
  int ybase;
  int cols;
  final int maxLength;

  void resize(int newCols, int newRows) {
    final rows = lines.length - ybase;
    if (lines.isNotEmpty) {
      // 變寬：先把每一列加長（新的格子是空的）；變窄要等重排完才截掉。
      if (cols < newCols) {
        for (final line in lines) {
          _fit(line, newCols);
        }
      }
      // 變高：游標在最後一列才往上露出捲回的歷史，不然在下面加空列；變矮：先拿掉游標下面的列，不夠再往下捲。
      var addToY = 0;
      if (rows < newRows) {
        for (var row = rows; row < newRows; row++) {
          if (lines.length < newRows + ybase) {
            if (ybase > 0 && lines.length <= ybase + y + addToY + 1) {
              ybase--;
              addToY++;
            } else {
              lines.add(BufferLine(newCols));
            }
          }
        }
      } else {
        for (var row = rows; row > newRows; row--) {
          if (lines.length > newRows + ybase) {
            if (lines.length > ybase + y + 1) {
              lines.removeLast();
            } else {
              ybase++;
            }
          }
        }
      }
      x = math.min(x, newCols - 1);
      y = math.min(y, newRows - 1) + addToY;
    }
    if (newCols != cols) {
      if (newCols > cols) {
        _reflowLarger(newCols, newRows);
      } else {
        _reflowSmaller(newCols, newRows);
        for (final line in lines) {
          _fit(line, newCols);
        }
      }
    }
    cols = newCols;
  }

  // ── 變寬：自動折行的列接回去（BufferReflow.ts 的 reflowLargerGetLinesToRemove 等） ──

  void _reflowLarger(int newCols, int newRows) {
    final cursor = ybase + y;
    final toRemove = <int>[];
    for (var row = 0; row < lines.length - 1; row++) {
      var next = row + 1;
      if (!lines[next].isWrapped) continue;
      final wrapped = <BufferLine>[lines[row]];
      while (next < lines.length && lines[next].isWrapped) {
        wrapped.add(lines[next]);
        next++;
      }
      // 游標所在的那一行不動（shell 會自己重畫）。
      if (cursor >= row && cursor < next) {
        row += wrapped.length - 1;
        continue;
      }
      var destLine = 0;
      var destCol = _wrappedLength(wrapped, destLine, cols);
      var srcLine = 1;
      var srcCol = 0;
      while (srcLine < wrapped.length) {
        final srcLength = _wrappedLength(wrapped, srcLine, cols);
        final count = math.min(srcLength - srcCol, newCols - destCol);
        _copy(wrapped[destLine], wrapped[srcLine], srcCol, destCol, count, reverse: false);
        destCol += count;
        if (destCol == newCols) {
          destLine++;
          destCol = 0;
        }
        srcCol += count;
        if (srcCol == srcLength) {
          srcLine++;
          srcCol = 0;
        }
        // 上一列最後一格是寬字元的前半：整個搬到這一列的開頭，上一列最後一格留空。
        if (destCol == 0 && destLine != 0 && wrapped[destLine - 1].getWidth(newCols - 1) == 2) {
          _copy(wrapped[destLine], wrapped[destLine - 1], newCols - 1, destCol++, 1, reverse: false);
          wrapped[destLine - 1].resetCell(newCols - 1);
        }
      }
      // 接完剩下的格子清掉；最後空下來的列拿掉。
      for (var col = destCol; col < newCols; col++) {
        wrapped[destLine].resetCell(col);
      }
      var count = 0;
      for (var index = wrapped.length - 1; index > 0; index--) {
        if (index > destLine || _trimmed(wrapped[index]) == 0) {
          count++;
        } else {
          break;
        }
      }
      if (count > 0) {
        toRemove
          ..add(row + wrapped.length - count)
          ..add(count);
      }
      row += wrapped.length - 1;
    }
    if (toRemove.isEmpty) return;
    final kept = <BufferLine>[];
    var removed = 0;
    var next = 0;
    for (var index = 0; index < lines.length; index++) {
      if (next < toRemove.length && toRemove[next] == index) {
        final count = toRemove[next + 1];
        index += count - 1;
        removed += count;
        next += 2;
      } else {
        kept.add(lines[index]);
      }
    }
    lines = kept;
    // 拿掉了幾列：有捲回的歷史時畫面往上（ybase 少），沒有時游標往上、下面補空列。
    for (var step = 0; step < removed; step++) {
      if (ybase == 0) {
        if (y > 0) y--;
        if (lines.length < newRows) lines.add(BufferLine(newCols));
      } else {
        ybase--;
      }
    }
  }

  // ── 變窄：太長的行折成幾列（Buffer.ts 的 _reflowSmaller） ──

  void _reflowSmaller(int newCols, int newRows) {
    final toInsert = <({int start, List<BufferLine> lines})>[];
    var countToInsert = 0;
    for (var row = lines.length - 1; row >= 0; row--) {
      // 下面的行多出列時從最底下拿掉了空列（見後面），這一列可能已經不在了（xterm.js 讀到 undefined 也是跳過）。
      if (row >= lines.length) continue;
      var line = lines[row];
      if (!line.isWrapped && _trimmed(line) <= newCols) continue;
      final wrapped = <BufferLine>[line];
      while (line.isWrapped && row > 0) {
        line = lines[--row];
        wrapped.insert(0, line);
      }
      // 游標所在的那一行不動（shell 會自己重畫）。
      final cursor = ybase + y;
      if (cursor >= row && cursor < row + wrapped.length) continue;
      final lastLength = _trimmed(wrapped.last);
      final lengths = _newLineLengths(wrapped, cols, newCols);
      if (lengths.isEmpty) continue;
      final linesToAdd = lengths.length - wrapped.length;
      final trimmedLines = ybase == 0 && y != lines.length - 1
          ? math.max(0, y - maxLength + linesToAdd)
          : math.max(0, lines.length - maxLength + linesToAdd);
      final added = [for (var index = 0; index < linesToAdd; index++) BufferLine(newCols, isWrapped: true)];
      if (added.isNotEmpty) {
        toInsert.add((start: row + wrapped.length + countToInsert, lines: added));
        countToInsert += added.length;
      }
      wrapped.addAll(added);
      // 從後面往前搬（同一份裡挪動，不會蓋掉還沒搬的）。
      var destLine = lengths.length - 1;
      var destCol = lengths[destLine];
      if (destCol == 0) {
        destLine--;
        destCol = lengths[destLine];
      }
      var srcLine = wrapped.length - linesToAdd - 1;
      var srcCol = lastLength;
      while (srcLine >= 0) {
        if (destLine < 0 || destLine >= wrapped.length) break;
        final count = math.min(srcCol, destCol);
        if (srcLine < wrapped.length) {
          _copy(wrapped[destLine], wrapped[srcLine], srcCol - count, destCol - count, count, reverse: true);
        }
        destCol -= count;
        if (destCol == 0) {
          destLine--;
          if (destLine < 0) break;
          destCol = lengths[destLine];
        }
        srcCol -= count;
        if (srcCol == 0) {
          srcLine--;
          srcCol = _wrappedLength(wrapped, math.max(srcLine, 0), cols);
        }
      }
      // 寬字元換到下一列時，這一列空出來的最後一格清掉。
      for (var index = 0; index < wrapped.length && index < lengths.length; index++) {
        if (lengths[index] < newCols) wrapped[index].resetCell(lengths[index]);
      }
      // 多出來的列：沒有捲回的歷史時游標往下（拿掉最下面的空列），不然畫面往下。
      for (var step = 0; step < linesToAdd - trimmedLines; step++) {
        if (ybase == 0) {
          if (y < newRows - 1) {
            y++;
            lines.removeLast();
          } else {
            ybase++;
          }
        } else if (ybase < math.min(maxLength, lines.length + countToInsert) - newRows) {
          ybase++;
        }
      }
    }
    if (toInsert.isEmpty) return;
    // 一次插進去（從後面往前排；超過上限時最上面的列不要了）。
    final original = lines;
    final length = math.min(maxLength, original.length + countToInsert);
    final placed = List<BufferLine?>.filled(length, null);
    var originalIndex = original.length - 1;
    var nextInsert = 0;
    var inserted = 0;
    for (var index = math.min(maxLength - 1, original.length + countToInsert - 1); index >= 0; index--) {
      if (nextInsert < toInsert.length && toInsert[nextInsert].start > originalIndex + inserted) {
        final group = toInsert[nextInsert].lines;
        for (var item = group.length - 1; item >= 0; item--) {
          if (index >= 0) placed[index] = group[item];
          index--;
        }
        index++;
        inserted += group.length;
        nextInsert++;
      } else if (originalIndex >= 0) {
        placed[index] = original[originalIndex--];
      }
    }
    lines = [for (final line in placed) line ?? BufferLine(newCols)];
  }

  // ── 共用 ──

  /// 一列有字的長度（xterm.js 的 getTrimmedLength：最後一個有字的格子，CLI 寫的空白也算）。只看這一列的長度以內：
  /// 套件的列縮短時後面的資料還留著。
  static int _trimmed(BufferLine line) => line.getTrimmedLength(line.length);

  /// 一行裡第 [index] 列有幾格（getWrappedLineTrimmedLength）：最後一列照有字的長度；中間的列整列都算，除非最後一格是
  /// 空的、下一列開頭是寬字元（寬字元放不下換到下一列，這一格只是佔位）。
  static int _wrappedLength(List<BufferLine> wrapped, int index, int cols) {
    if (index == wrapped.length - 1) return _trimmed(wrapped[index]);
    final line = wrapped[index];
    // 空的那一格：沒有字，也不是前一格寬字元的後半。
    final endsInNull = line.getCodePoint(cols - 1) == 0 && !(cols >= 2 && line.getWidth(cols - 2) == 2);
    if (endsInNull && wrapped[index + 1].getWidth(0) == 2) return cols - 1;
    return cols;
  }

  /// 變窄時一行折成幾列、每列幾格（reflowSmallerGetNewLineLengths）：寬字元不拆在兩列，那一列少一格。
  static List<int> _newLineLengths(List<BufferLine> wrapped, int oldCols, int newCols) {
    final lengths = <int>[];
    var needed = 0;
    for (var index = 0; index < wrapped.length; index++) {
      needed += _wrappedLength(wrapped, index, oldCols);
    }
    var srcCol = 0;
    var srcLine = 0;
    var available = 0;
    while (available < needed) {
      if (needed - available < newCols) {
        lengths.add(needed - available);
        break;
      }
      srcCol += newCols;
      final oldLength = _wrappedLength(wrapped, srcLine, oldCols);
      if (srcCol > oldLength) {
        srcCol -= oldLength;
        srcLine++;
      }
      final endsWithWide = srcCol > 0 && srcLine < wrapped.length && wrapped[srcLine].getWidth(srcCol - 1) == 2;
      if (endsWithWide) srcCol--;
      final length = endsWithWide ? newCols - 1 : newCols;
      lengths.add(length);
      available += length;
    }
    return lengths;
  }

  /// 把 [source] 從 [from] 起的 [count] 格搬到 [target] 的 [to] 起（copyCellsFrom）；同一列裡往後挪時從後面搬（[reverse]）。
  static void _copy(BufferLine target, BufferLine source, int from, int to, int count, {required bool reverse}) {
    if (count <= 0) return;
    final src = source.data;
    final dst = target.data;
    if (reverse) {
      for (var cell = count - 1; cell >= 0; cell--) {
        for (var item = 0; item < _cellSize; item++) {
          dst[(to + cell) * _cellSize + item] = src[(from + cell) * _cellSize + item];
        }
      }
    } else {
      for (var cell = 0; cell < count; cell++) {
        for (var item = 0; item < _cellSize; item++) {
          dst[(to + cell) * _cellSize + item] = src[(from + cell) * _cellSize + item];
        }
      }
    }
  }

  /// 一列改成 [length] 格：加長時新的格子清空（套件的 resize 不清，縮短時留著的舊字會冒出來）。
  static void _fit(BufferLine line, int length) {
    final old = line.length;
    if (old == length) return;
    line.resize(length);
    for (var index = old; index < length; index++) {
      line.resetCell(index);
    }
  }
}
