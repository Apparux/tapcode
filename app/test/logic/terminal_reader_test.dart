// 終端的閱讀版（logic/terminal_reader.dart）：一列轉成的字跟網頁端 Terminal.tsx 的 lineHtml 一樣（網頁端沒有這段的
// vitest，案例照它的規則寫：行尾空白、右側框線、純框線裁到欄數、對比、反白、寬字元、自動折行接回）。
import 'dart:ui' show Color;

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/ansi.dart';
import 'package:tap_code/logic/terminal_reader.dart';
import 'package:xterm/xterm.dart';

Terminal terminal(String text, {int cols = 40, int rows = 6}) => Terminal(maxLines: 100)
  ..resize(cols, rows)
  ..write(text);

/// 每一段的字。
List<String> texts(List<ReaderRun> runs) => [for (final run in runs) run.text];

void main() {
  const p = nativePalette;

  test('顏色與樣式一段一段分開；預設色沒有顏色，行尾空白去掉', () {
    final t = terminal('\x1b[31mred\x1b[0m plain \x1b[1mbold\x1b[0m   ');
    final runs = readerLine(t.buffer.lines[0], 40, p);
    expect(texts(runs), ['red', ' plain ', 'bold']);
    expect(runs[0].color, p.ansi[1]);
    expect(runs[1].color, isNull);
    expect(runs[2].bold, isTrue);
    // 粗體不換成亮色（終端裡會）。
    final bold = readerLine(terminal('\x1b[1;31mB\x1b[0m').buffer.lines[0], 40, p);
    expect(bold.single.color, p.ansi[1]);
  });

  test('有底色的空白留著；不夠清楚的字調亮，淡色的字只要一半的對比', () {
    final t = terminal('\x1b[30mdark\x1b[0m \x1b[44m  \x1b[0m\r\n\x1b[2;30mdim\x1b[0m');
    final runs = readerLine(t.buffer.lines[0], 40, p);
    expect(texts(runs), ['dark', ' ', '  ']);
    expect(runs[0].color, ensureContrast(p.ansi[0], p.background));
    expect(contrastRatio(runs[0].color!, p.background), greaterThanOrEqualTo(4.5));
    expect(runs[2].background, p.ansi[4]);
    final dim = readerLine(t.buffer.lines[1], 40, p).single;
    expect(dim.dim, isTrue);
    expect(dim.color, ensureContrast(p.ansi[0], p.background, 2.25));
  });

  test('反白：前景與背景對調，預設的換成配色的', () {
    final runs = readerLine(terminal('\x1b[7minv\x1b[0m').buffer.lines[0], 40, p);
    expect(runs.single.background, p.foreground);
    expect(runs.single.color, p.background);
  });

  test('右側的框線去掉；太長的純框線裁到欄數', () {
    final t = terminal('│ > hello          │\r\n${'─' * 30}\r\n╭───╮', cols: 40);
    expect(texts(readerLine(t.buffer.lines[0], 40, p)), ['│ > hello']);
    expect(readerLine(t.buffer.lines[1], 12, p).single.text, '─' * 12);
    expect(readerLine(t.buffer.lines[2], 12, p).single.text, '╭───╮');
  });

  test('中文佔兩格：後半格不多出字；游標移動留下的空格子是空白', () {
    final t = terminal('中文x\x1b[2C好');
    expect(readerLine(t.buffer.lines[0], 40, p).single.text, '中文x  好');
  });

  test('自動折行的列接回一行；最後的空列去掉；看不見的字是空白', () {
    final t = terminal('0123456789abcdef\r\n\x1b[8msecret\x1b[0m!\r\n\r\n', cols: 10, rows: 6);
    final lines = readerLines(t.buffer, 10, p);
    expect(lines.map((line) => texts(line).join()), ['0123456789abcdef', '      !']);
  });

  test('捲到上面的列沿用上一次轉好的；欄數變了由呼叫的一方清掉', () {
    final t = terminal('${List.generate(8, (index) => 'line $index').join('\r\n')}\r\n', cols: 20, rows: 3);
    final cache = <BufferLine, List<ReaderRun>>{};
    final first = readerLines(t.buffer, 20, p, cache: cache);
    expect(first.first.single.text, 'line 0');
    final kept = cache[t.buffer.lines[0]];
    readerLines(t.buffer, 20, p, cache: cache);
    expect(identical(cache[t.buffer.lines[0]], kept), isTrue);
  });

  test('一格的顏色：預設是 null，16 色、256 色照配色，真彩色照原樣', () {
    final t = terminal('\x1b[38;5;208mA\x1b[38;2;1;2;3mB\x1b[94mC');
    final line = t.buffer.lines[0];
    expect(cellColor(line.getForeground(0), p), ansiColor(208));
    expect(cellColor(line.getForeground(1), p), const Color(0xff010203));
    expect(cellColor(line.getForeground(2), p), p.ansi[12]);
    expect(cellColor(line.getBackground(0), p), isNull);
  });
}
