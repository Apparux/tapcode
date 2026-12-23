// 終端的閱讀版：PTY 比這台寬（電腦也在看，用電腦的全寬）時，把終端的每一列照本機的寬度重新換行顯示，不縮小、不左右
// 捲動。對應 web/src/Terminal.tsx 的 lineHtml 與 renderReader：網頁端把每一列轉成帶顏色的 HTML，這裡轉成一段一段
// 有樣式的字（ReaderRun），畫面照它排。規則一樣：
// - 行尾的空白（沒有底色的）去掉；右側的框線（兩個以上的空白接一條直線，例如 Claude Code 輸入框的右邊）去掉；太長的純
//   框線裁到這台塞得下的欄數。
// - 字對底色不夠清楚時跟終端一樣調（淡色的字只要一半的對比）；框線、方塊符號不調。
// - 終端自動折行的列接回上一列；最多看最後 800 列，最後的空列去掉。
// 跟終端畫面不同（網頁端也是這樣）：粗體不換成亮色，反白直接對調前景與背景。
import 'dart:ui' show Color;

import 'package:xterm/xterm.dart';

import 'ansi.dart';

/// 閱讀版裡一段樣式相同的字。顏色是 null 時照終端的前景、沒有底色。
class ReaderRun {
  const ReaderRun(
    this.text, {
    this.color,
    this.background,
    this.bold = false,
    this.italic = false,
    this.dim = false,
    this.underline = false,
    this.strike = false,
  });

  final String text;
  final Color? color;
  final Color? background;
  final bool bold;
  final bool italic;
  final bool dim;
  final bool underline;
  final bool strike;

  bool sameStyle(ReaderRun other) =>
      color == other.color &&
      background == other.background &&
      bold == other.bold &&
      italic == other.italic &&
      dim == other.dim &&
      underline == other.underline &&
      strike == other.strike;

  ReaderRun withText(String text) => ReaderRun(
    text,
    color: color,
    background: background,
    bold: bold,
    italic: italic,
    dim: dim,
    underline: underline,
    strike: strike,
  );

  @override
  bool operator ==(Object other) => other is ReaderRun && other.text == text && sameStyle(other);

  @override
  int get hashCode => Object.hash(text, color, background, bold, italic, dim, underline, strike);

  @override
  String toString() => 'ReaderRun(${[text, ?color, ?background, if (bold) 'bold', if (dim) 'dim'].join(', ')})';
}

/// 一列只有空白與框線。
final _boxLine = RegExp(r'^[\s─-╿]+$', unicode: true);

/// 右側的框線：兩個以上的空白接一條直線，後面只剩空白。
final _rightBorder = RegExp(r'\s{2,}[│┃║┆┇┊┋]\s*$', unicode: true);

/// 一格的顏色（xterm 套件的編碼）：預設是 null，16 色與 256 色照配色，真彩色照原樣。
Color? cellColor(int value, TerminalPalette palette) => switch (value & CellColor.typeMask) {
  CellColor.normal => null,
  CellColor.named || CellColor.palette => ansiColor(value & 0xff, palette),
  _ => Color(0xff000000 | (value & CellColor.valueMask)),
};

/// 一列終端轉成閱讀版的字（網頁端的 lineHtml）。[clip] 是純框線裁到幾欄。
List<ReaderRun> readerLine(BufferLine line, int clip, TerminalPalette palette) {
  final cells = <ReaderRun>[];
  var wide = false;
  for (var x = 0; x < line.length; x++) {
    final code = line.getCodePoint(x);
    // 寬字元的後半格（xterm 記成 0）不算；沒寫過的格子也是 0，照前一格是不是寬字元分（沒寫過的是空白）。
    if (wide) {
      wide = false;
      if (code == 0) continue;
    }
    wide = line.getWidth(x) == 2;
    final attrs = line.getAttributes(x);
    var fg = cellColor(line.getForeground(x), palette);
    var bg = cellColor(line.getBackground(x), palette);
    final dim = attrs & CellAttr.faint != 0;
    if (attrs & CellAttr.inverse != 0) {
      final swapped = bg ?? palette.background;
      bg = fg ?? palette.foreground;
      fg = swapped;
    }
    final chars = code == 0 ? '' : String.fromCharCode(code);
    if ((fg != null || bg != null) && !drawsBackground(chars)) {
      final readable = ensureContrast(fg ?? palette.foreground, bg ?? palette.background, dim ? 2.25 : 4.5);
      if (fg != null || readable != palette.foreground) fg = readable;
    }
    cells.add(
      ReaderRun(
        attrs & CellAttr.invisible != 0 || chars.isEmpty ? ' ' : chars,
        color: fg,
        background: bg,
        bold: attrs & CellAttr.bold != 0,
        italic: attrs & CellAttr.italic != 0,
        dim: dim,
        underline: attrs & CellAttr.underline != 0,
        strike: attrs & CellAttr.strikethrough != 0,
      ),
    );
  }
  var end = cells.length;
  while (end > 0 && cells[end - 1].text == ' ' && cells[end - 1].background == null) {
    end--;
  }
  var plain = cells.take(end).map((cell) => cell.text).join();
  final border = _rightBorder.firstMatch(plain);
  if (border != null) {
    plain = plain.substring(0, border.start);
    end = plain.runes.length;
  }
  if (_boxLine.hasMatch(plain) && end > clip) end = clip;
  final runs = <ReaderRun>[];
  final text = StringBuffer();
  ReaderRun? style;
  for (final cell in cells.take(end)) {
    if (style != null && !cell.sameStyle(style)) {
      runs.add(style.withText(text.toString()));
      text.clear();
    }
    if (style == null || !cell.sameStyle(style)) style = cell;
    text.write(cell.text);
  }
  if (style != null && text.isNotEmpty) runs.add(style.withText(text.toString()));
  return runs;
}

/// 整個閱讀版：最後 800 列，自動折行的接回上一列，最後的空列去掉。[cache] 留著上一次每一列轉好的字：捲到上面去的列
/// （索引在 [scrollBack] 之前）文字沒變就沿用，不再重轉（網頁端的 rowCache）。
List<List<ReaderRun>> readerLines(
  Buffer buffer,
  int clip,
  TerminalPalette palette, {
  Map<BufferLine, List<ReaderRun>>? cache,
}) {
  final lines = <List<ReaderRun>>[];
  final next = <BufferLine, List<ReaderRun>>{};
  final total = buffer.lines.length;
  final top = buffer.scrollBack;
  for (var y = total > 800 ? total - 800 : 0; y < total; y++) {
    final line = buffer.lines[y];
    final kept = y < top && cache != null ? cache[line] : null;
    final runs = kept ?? readerLine(line, clip, palette);
    next[line] = runs;
    if (line.isWrapped && lines.isNotEmpty) {
      lines.last = [...lines.last, ...runs];
    } else {
      lines.add(runs);
    }
  }
  while (lines.isNotEmpty && lines.last.isEmpty) {
    lines.removeLast();
  }
  if (cache != null) {
    cache
      ..clear()
      ..addAll(next);
  }
  return lines;
}

/// 閱讀版選了字拷貝時，一列選到的字要寫成什麼：空的一列在畫面上是一個空白（才有一行高），拷貝時還原成空行。
String readerCopyLine(String selected) => selected == ' ' ? '' : selected;
