// 量測終端每次重畫的時間（以元件測試計時）：144×52 的
// 畫面，一份像 Claude Code 全螢幕畫面（上下兩條整寬的分隔線、圓角框、每列左右的「│」、方塊），一份把框線換成一般的字
// （「-」「|」「+」，以前框線照字型畫時跟一般的字一起排成段落，成本跟它差不多）。每一份標記重畫、pump 一格，算中位數與
// 最慢的幾格。元件測試是 JIT 的除錯模式（比發佈版慢好幾倍），看兩份的比例。
// 平常不跑（計時跟機器忙不忙有關）：TAP_BENCH=1 flutter test test/terminal_paint_bench_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_terminal.dart';

import 'login_test.dart' show wrap;

/// Claude Code 全螢幕畫面的樣子（144×52）。[box] 是 false 時框線換成一般的字。
String _screen({required bool box}) {
  String glyphs(String text) => box
      ? text
      : text
            .replaceAll(RegExp('[─━═]'), '-')
            .replaceAll(RegExp('[│┃║]'), '|')
            .replaceAll(RegExp('[╭╮╯╰┌┐└┘├┤┬┴┼]'), '+')
            .replaceAll(RegExp('[█▀▄▐▛▜▌▝▘]'), '#');
  final out = StringBuffer('\x1b[?1049h\x1b[H');
  out.write(
    glyphs(' ▐▛███▜▌   Claude Code v2.1.321\r\n▝▜█████▛▘  Opus 5.5 · Claude API\r\n  ▘▘ ▝▝    /srv/web-app\r\n\r\n'),
  );
  out.write(glyphs('\x1b[38;5;208m╭${'─' * 142}╮\x1b[0m\r\n'));
  for (var row = 0; row < 40; row++) {
    // 中文佔兩格：補到 134 個字（加上 6 個中文的寬）剛好 144 格。
    final text = '● 第 $row 行：读取 src/login.ts，+${row % 9} -${row % 5} ${'x' * (row % 60)}';
    out.write(glyphs('\x1b[38;5;208m│\x1b[0m ${text.padRight(134)}\x1b[38;5;208m│\x1b[0m\r\n'));
  }
  out.write(glyphs('\x1b[38;5;208m╰${'─' * 142}╯\x1b[0m\r\n'));
  out.write(glyphs('${'─' * 144}\r\n❯ 你好，这是终端里的中文宽字测试\r\n${'─' * 144}\r\n'));
  out.write('  \x1b[33mauto mode on\x1b[0m (shift+tab to cycle)');
  return out.toString();
}

Future<({double median, double p90, double worst})> _measure(WidgetTester tester, {required bool box}) async {
  final terminal = SessionTerminal(cols: 144, rows: 52)..write(Uint8List.fromList(utf8.encode(_screen(box: box))));
  await tester.pumpWidget(
    wrap(
      SizedBox(
        width: 1000,
        height: 760,
        child: TerminalStage(
          terminal: terminal,
          size: (cols: 144, rows: 52),
          fontSize: 12,
          agent: 'claude',
          mine: false,
          direct: false,
          connecting: false,
          focusNode: FocusNode(),
          onFit: (_, _) {},
          onReader: (_) {},
          onInput: (data, {typed = false}) {},
        ),
      ),
      Brightness.dark,
    ),
  );
  await tester.pump(const Duration(milliseconds: 400));
  final grid = tester.allRenderObjects.firstWhere((item) => '${item.runtimeType}' == '_RenderTerminalGrid');
  // 先暖一下（段落排好放進快取，跟一直在看的終端一樣）。
  for (var i = 0; i < 20; i++) {
    grid.markNeedsPaint();
    await tester.pump();
  }
  final times = <double>[];
  for (var i = 0; i < 400; i++) {
    grid.markNeedsPaint();
    final watch = Stopwatch()..start();
    await tester.pump();
    times.add(watch.elapsedMicroseconds / 1000);
  }
  times.sort();
  await tester.pumpWidget(const SizedBox());
  // 中位數（機器忙時偶爾有一格特別慢，平均會被拉高）。
  return (median: times[times.length ~/ 2], p90: times[(times.length * 0.9).floor()], worst: times.last);
}

void main() {
  testWidgets('每次重畫的時間：框線自己畫 vs 換成一般的字', (tester) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final drawn = await _measure(tester, box: true);
    final text = await _measure(tester, box: false);
    String show(({double median, double p90, double worst}) t) =>
        '中位數 ${t.median.toStringAsFixed(3)} ms、p90 ${t.p90.toStringAsFixed(3)} ms、最慢 ${t.worst.toStringAsFixed(3)} ms';
    // ignore: avoid_print
    print('框線自己畫：${show(drawn)}\n換成一般的字：${show(text)}');
  }, skip: Platform.environment['TAP_BENCH'] == null);
}
