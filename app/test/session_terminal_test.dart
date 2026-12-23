// 會話的終端畫面：讀到的每一列跟網頁端 xterm.js 的 translateToString(true) 一樣；xterm 套件跟 xterm.js 不一樣、
// session_terminal.dart 補上的地方（寬字元寫在最後一欄、不佔格子的字、控制字元、帶前綴的 m、不完整的 SGR），與對查詢
// 的回答只在新來的輸出時送出。最後一段用真的 Claude Code 2.1.321 全螢幕畫面錄下的輸出（test/fixtures/claude_fullscreen.raw：
// 62×48 的 tmux 裡開它、信任暫時的資料夾、在輸入框打一句中文，沒有送出）。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:xterm/xterm.dart' show CellAttr;

Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));

void main() {
  test('游標移動留下的空格子是空白，行尾的空白去掉', () {
    final terminal = SessionTerminal(cols: 20, rows: 3)..write(bytes('a\x1b[3Cb   \r\n'));
    expect(terminal.screen(), ['a   b', '', '']);
  });

  test('CBT（CSI Z）往回跳格點、CHT（CSI I）往前跳，照 xterm；分兩框送來也一樣', () {
    // 第 20 欄（第 19 格）換行後往回跳兩個跳格點：16 → 8。
    final back = SessionTerminal(cols: 40, rows: 3)..write(bytes('\x1b[20G\n\x1b[2Zx'));
    expect(back.screen()[1], '${' ' * 8}x');
    // 從第 3 格往前跳兩個：8 → 16；跳到底停在最後一欄。
    final forward = SessionTerminal(cols: 40, rows: 3)..write(bytes('\x1b[3G\x1b[2Ix\r\n\x1b[9Iy'));
    expect(forward.screen()[0], '${' ' * 16}x');
    expect(forward.screen()[1], '${' ' * 39}y');
    // 往回跳到頭停在第 0 格；不帶參數算 1。
    final start = SessionTerminal(cols: 40, rows: 2)..write(bytes('\x1b[12G\x1b[5Za\x1b[20G\x1b[Zb'));
    expect(start.screen()[0], 'a${' ' * 15}b');
    // 序列切在兩框之間。
    final data = bytes('\x1b[20G\x1b[2Zx');
    final split = SessionTerminal(cols: 40, rows: 2)
      ..write(Uint8List.sublistView(data, 0, 7))
      ..write(Uint8List.sublistView(data, 7));
    expect(split.screen()[0], '${' ' * 8}x');
  });

  test('清掉跳格點（TBC）、設定跳格點（HTS）之後，Tab 與 CBT、CHT 照新的跳格點', () {
    // 清掉全部、在第 5 格設一個：Tab 從第 0 格跳到第 5 格；CBT 從第 12 格跳回第 5 格。
    final terminal = SessionTerminal(cols: 20, rows: 2)..write(bytes('\x1b[3g\x1b[6G\x1bH\r\ta\x1b[13G\x1b[Zb'));
    expect(terminal.screen()[0], '${' ' * 5}b');
  });

  test('中文佔兩格：後半格不多出空白；後面接著的字照常', () {
    final terminal = SessionTerminal(cols: 20, rows: 2)..write(bytes('中文x\x1b[2C好'));
    expect(terminal.screen().first, '中文x  好');
  });

  test('一個字被切在兩框之間也接得起來', () {
    final data = bytes('⏵⏵ accept edits on');
    final terminal = SessionTerminal(cols: 40, rows: 2)
      ..write(Uint8List.sublistView(data, 0, 2))
      ..write(Uint8List.sublistView(data, 2));
    expect(terminal.screen().first, '⏵⏵ accept edits on');
  });

  test('照 PTY 的大小排：改小之後長的一列折到下一列；看得到的列數跟著變', () {
    final terminal = SessionTerminal(cols: 10, rows: 4)..write(bytes('0123456789abc'));
    expect(terminal.screen().take(2).toList(), ['0123456789', 'abc']);
    terminal.resize(20, 2);
    expect(terminal.screen().length, 2);
  });

  test('捲回塞滿（超過 5000 列、環形緩衝繞過圈）之後改大小：照樣排得出來，最後幾行與提示符都在', () {
    // 避免打開大量輸出的終端會話在改大小時，replaceWith 留下空的格子導致終端空白。
    // 照預設的 120×40 寫滿，再改欄數（套件的 Buffer.resize 改欄數時逐列讀，讀到空的格子就丟例外）。
    final terminal = SessionTerminal();
    final out = StringBuffer();
    for (var line = 1; line <= 7000; line++) {
      out.write('line $line\r\n');
    }
    out.write(r'prompt$ ');
    terminal.write(Uint8List.fromList(utf8.encode(out.toString())));
    for (final (cols, rows) in [(62, 41), (62, 38), (40, 41), (80, 30), (120, 40)]) {
      terminal.resize(cols, rows);
      final screen = terminal.screen().join('\n');
      expect(screen, contains('line 7000'), reason: '$cols×$rows');
      expect(screen, contains(r'prompt$'), reason: '$cols×$rows');
      expect(terminal.text(), contains('line 2500'), reason: '$cols×$rows：捲回留著最近的 5000 列');
    }
    // 改完照常寫。
    terminal.write(Uint8List.fromList(utf8.encode('ls\r\nafter\r\n')));
    expect(terminal.screen().join('\n'), contains('after'));
  });

  test('全螢幕畫面（alt screen）：讀的是它，離開後回到原本的畫面', () {
    final terminal = SessionTerminal(cols: 20, rows: 2)..write(bytes('shell\r\n'));
    terminal.write(bytes('\x1b[?1049h\x1b[H> 菜单'));
    expect(terminal.fullscreen, isTrue);
    expect(terminal.screen().first, '> 菜单');
    terminal.write(bytes('\x1b[?1049l'));
    expect(terminal.fullscreen, isFalse);
    expect(terminal.screen().first, 'shell');
  });

  test('重設之後是空的畫面（從頭重播之前）', () {
    final terminal = SessionTerminal(cols: 20, rows: 2)..write(bytes('old'));
    terminal.reset();
    expect(terminal.screen(), ['', '']);
    terminal.write(bytes('new'));
    expect(terminal.screen().first, 'new');
  });

  test('讀選單用的畫面：自動折行的列接回一行，在空白處折行也不黏在一起', () {
    final terminal = SessionTerminal(cols: 10, rows: 4)..write(bytes('Switching to Fable\r\n  ❯ 1. Yes'));
    expect(terminal.screen().take(3).toList(), ['Switching', 'to Fable', '  ❯ 1. Yes']);
    expect(terminal.lines().take(2).toList(), ['Switching to Fable', '  ❯ 1. Yes']);
  });

  test('整個終端的文字：保留的歷史加上畫面，折行的接回，最後的空行去掉', () {
    final terminal = SessionTerminal(cols: 8, rows: 2)..write(bytes('first\r\nsecond line\r\nthird\r\n'));
    expect(terminal.text(), 'first\nsecond line\nthird');
  });

  test('寬字元寫在最後一欄：整個換到下一列，最後一欄留空（xterm.js 也是）；剛寫滿等著換列時照常', () {
    final terminal = SessionTerminal(cols: 5, rows: 3)..write(bytes('abcd中x'));
    expect(terminal.screen(), ['abcd', '中x', '']);
    expect(terminal.lines().first, 'abcd 中x');
    final full = SessionTerminal(cols: 5, rows: 3)..write(bytes('abcde中x'));
    expect(full.screen(), ['abcde', '中x', '']);
    expect(full.lines().first, 'abcde中x');
  });

  test('不佔格子的字（附加符號、變體選擇符）不寫進格子，後面的字不錯開；控制字元略過', () {
    final terminal = SessionTerminal(cols: 20, rows: 2)..write(bytes('e\u0301x ⚠\ufe0fy a\u0010b'));
    expect(terminal.screen().first, 'ex ⚠y ab');
  });

  test('帶前綴、結尾是 m 的序列不是 SGR（Claude Code 的 ESC[>4;2m）；切在兩段之間也認得', () {
    final terminal = SessionTerminal(cols: 20, rows: 2)..write(bytes('\x1b[>4;2mok'));
    final line = terminal.terminal.buffer.lines[0];
    expect(terminal.screen().first, 'ok');
    expect(line.getAttributes(0), 0);
    terminal
      ..write(bytes('\r\n\x1b[>4'))
      ..write(bytes(';2mno'));
    expect(terminal.screen()[1], 'no');
    expect(terminal.terminal.buffer.lines[1].getAttributes(0), 0);
  });

  test('不完整的 SGR 讓解析器丟出例外：後面的照常解析', () {
    final terminal = SessionTerminal(cols: 20, rows: 2)..write(bytes('\x1b[38mok'));
    expect(terminal.screen().first, 'ok');
  });

  test('對查詢的回答：只有新來的輸出觸發的才交出去（回放裡的歷史查詢不再回答）', () {
    final replies = <String>[];
    final terminal = SessionTerminal(cols: 20, rows: 2)..onReply = replies.add;
    terminal.write(bytes('ab\x1b[6n'));
    expect(replies, isEmpty);
    terminal.write(bytes('\x1b[6n'), live: true);
    expect(replies, ['\x1b[1;3R']);
  });

  test('游標什麼時候開始畫（xterm.js 的 isCursorInitialized）：一般的輸出不算；拿到焦點或按鍵、切換全螢幕畫面之後才畫，重設、換上影子終端都留著', () async {
    final terminal = SessionTerminal(cols: 20, rows: 3)..write(bytes('\$ ls\r\nREADME.md\r\n\$ '));
    expect(terminal.cursorShown, isFalse);
    var changes = 0;
    terminal
      ..addListener(() => changes++)
      ..showCursor();
    expect(terminal.cursorShown, isTrue);
    expect(changes, 1);
    terminal.showCursor();
    expect(changes, 1, reason: '已經在畫了不再通知');
    terminal.reset();
    expect(terminal.cursorShown, isTrue, reason: '從頭重播之前的重設不清掉');
    // 切換全螢幕畫面（進或出，47、1047、1049 都算）：xterm.js 從這時起畫游標。
    for (final mode in ['47', '1047', '1049']) {
      for (final set in ['h', 'l']) {
        final other = SessionTerminal(cols: 20, rows: 3)..write(bytes('\x1b[?$mode$set'));
        expect(other.cursorShown, isTrue, reason: '\x1b[?$mode$set');
      }
    }
    // 影子終端解析到切換全螢幕畫面：換上之後照樣畫；換上之後再切換的也算（接到這一份）。
    final shadowed = SessionTerminal(cols: 20, rows: 3)..beginShadow();
    shadowed.writeShadow(bytes('\x1b[?1049h'));
    final fresh = SessionTerminal(cols: 20, rows: 3)..beginShadow();
    expect(fresh.cursorShown, isFalse);
    // 等影子終端解析完（一段一段在零延遲的計時器裡解析）。
    await Future<void>.delayed(Duration.zero);
    shadowed.commitShadow();
    expect(shadowed.cursorShown, isTrue);
    fresh.commitShadow();
    expect(fresh.cursorShown, isFalse);
    fresh.write(bytes('\x1b[?1049h'));
    expect(fresh.cursorShown, isTrue, reason: '換上的那一份切換全螢幕畫面時記在這一份');
  });

  test('寫進輸出、改大小、重設都通知畫面', () {
    var changes = 0;
    final terminal = SessionTerminal(cols: 20, rows: 2)..addListener(() => changes++);
    terminal
      ..write(bytes('x'))
      ..resize(30, 4)
      ..reset();
    expect(changes, 3);
  });

  test('真的 Claude Code 全螢幕畫面：進了 alt screen，中文寬字對齊，輸入框的字不是底線、淡色', () {
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(Uint8List.fromList(File('test/fixtures/claude_fullscreen.raw').readAsBytesSync()), live: true);
    expect(terminal.fullscreen, isTrue);
    final screen = terminal.screen();
    // Ink 從第二列開始畫（第一列空著，tmux 裡也是）。
    expect(screen[0], isEmpty);
    expect(screen[1], contains('Claude Code v2.1.321'));
    // 提示符後面是不換行的空白（U+00A0；tmux 的 capture-pane 寫成一般的空白）。
    final prompt = screen.indexWhere((line) => line.startsWith('❯\u00a0'));
    expect(screen[prompt], '❯\u00a0你好，这是终端里的中文宽字测试 wide CJK');
    final line = terminal.terminal.buffer.lines[terminal.terminal.buffer.scrollBack + prompt];
    // 「你」在第 2 格，寬兩格；「wide」從第 33 格開始（CLI 用 ESC[34G 擺的）。
    expect(String.fromCharCode(line.getCodePoint(2)), '你');
    expect(line.getWidth(2), 2);
    expect(String.fromCharCode(line.getCodePoint(33)), 'w');
    expect(line.getAttributes(2) & (CellAttr.underline | CellAttr.faint), 0);
    // 上下的分隔線、最下面的模式列。
    expect(screen[prompt - 1], '─' * 62);
    expect(screen[prompt + 1], '─' * 62);
    expect(screen[prompt + 2], contains('auto mode on'));
    // 全螢幕畫面沒有捲回：緩衝只有畫面那幾列。
    expect(terminal.terminal.buffer.lines.length, 48);
  });
}
