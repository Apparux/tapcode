// 終端改大小（reflow）照網頁端的 xterm.js：app/tool/spec/reflow-cases.mjs 用 xterm.js 6.0 跑幾個情境（寫入輸出、改大小），記下
// 每次改大小之後整份緩衝的每一列（自動折行的列前面是「+」）與游標（test/fixtures/reflow_cases.json）；這裡用 App 的終端
// （state/session_terminal.dart）照同樣的步驟跑、逐列比對。情境：回放照這台的寬度解析再改成 PTY 的大小（網頁端
// 留下改大小時的提示符、App 沒有）、游標上方的長行接回與再折、寬字元落在最後一欄、清畫面之後變高、游標所在的長命令、
// 沒有捲回的歷史。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:xterm/xterm.dart' show BufferLine;

/// 一列的字照 xterm.js 的 `translateToString(true)`：寫到最後一個有字的格子（CLI 寫的空白也算），寬字元的後半格略過。
String rowText(BufferLine line) {
  final end = line.getTrimmedLength(line.length);
  final out = StringBuffer();
  var wide = false;
  for (var index = 0; index < end; index++) {
    final code = line.getCodePoint(index);
    if (wide) {
      wide = false;
      if (code == 0) continue;
    }
    out.writeCharCode(code == 0 ? 0x20 : code);
    wide = line.getWidth(index) == 2;
  }
  return out.toString();
}

/// 整份緩衝（跟 reflow-cases.mjs 的 snapshot 同一個寫法）。
({List<String> lines, List<int> cursor}) snapshot(SessionTerminal session) {
  final buffer = session.terminal.buffer;
  return (
    lines: [
      for (var index = 0; index < buffer.lines.length; index++)
        '${buffer.lines[index].isWrapped ? '+' : ' '}${rowText(buffer.lines[index])}',
    ],
    cursor: [buffer.cursorX, buffer.absoluteCursorY],
  );
}

void main() {
  final cases = jsonDecode(File('test/fixtures/reflow_cases.json').readAsStringSync()) as List<dynamic>;
  for (final item in cases.cast<Map<String, dynamic>>()) {
    test('改大小照 xterm.js：${item['name']}', () {
      final session = SessionTerminal(cols: item['cols'] as int, rows: item['rows'] as int);
      final dumps = (item['dumps'] as List<dynamic>).cast<Map<String, dynamic>>();
      var index = 0;
      for (final step in (item['steps'] as List<dynamic>).cast<Map<String, dynamic>>()) {
        final write = step['write'] as String?;
        if (write != null) {
          session.write(Uint8List.fromList(utf8.encode(write)));
          continue;
        }
        final size = (step['resize'] as List<dynamic>).cast<int>();
        session.resize(size[0], size[1]);
        final want = dumps[index++];
        final got = snapshot(session);
        expect(
          got.lines,
          (want['lines'] as List<dynamic>).cast<String>(),
          reason: '第 $index 次改大小（${size.join('×')}）的每一列',
        );
        expect(
          got.cursor,
          (want['cursor'] as List<dynamic>).cast<int>(),
          reason: '第 $index 次改大小（${size.join('×')}）的游標',
        );
      }
      expect(index, dumps.length);
    });
  }
}
