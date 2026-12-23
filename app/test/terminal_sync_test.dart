// 同步更新以一張完整畫面交付，不能讓鍵盤重排或游標閃爍讀到 Codex 清畫面的中間狀態。
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/state/session_terminal.dart';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

void main() {
  test('分框同步更新結束前，畫面與讀選單的內容維持完整舊畫面', () {
    final terminal = SessionTerminal(cols: 20, rows: 4)..write(_bytes('previous screen'));
    addTearDown(terminal.dispose);
    var changed = 0;
    terminal.addListener(() => changed++);
    final before = terminal.screen();
    terminal.write(_bytes('\x1b[?2026h\x1b[H\x1b[J'));
    expect(terminal.screen(), before);
    expect(terminal.terminal.buffer.lines[0].getText(), contains('previous screen'));
    expect(changed, 0);
    terminal.write(_bytes('next screen'));
    expect(terminal.screen(), before);
    terminal.write(_bytes('\x1b[?2026l'));
    expect(terminal.screen().first, 'next screen');
    expect(changed, 1);
  });

  test('同步標記與中文任意分框，完成後才交付新畫面', () {
    final update = _bytes('\x1b[?2026h\x1b[H\x1b[J中文 next\x1b[?2026l');
    for (var split = 1; split < update.length; split++) {
      final terminal = SessionTerminal(cols: 20, rows: 4)..write(_bytes('previous'));
      terminal.write(Uint8List.sublistView(update, 0, split));
      expect(terminal.screen().first, 'previous', reason: '訊框切在位元組 $split');
      terminal.write(Uint8List.sublistView(update, split));
      expect(terminal.screen().first, '中文 next', reason: '訊框切在位元組 $split');
      terminal.dispose();
    }
  });

  test('同一框的普通輸出與多次同步更新保留順序，重複開始不當成巢狀更新', () {
    final terminal = SessionTerminal(cols: 30, rows: 4);
    addTearDown(terminal.dispose);
    terminal.write(_bytes('first\x1b[?25;2026h\rsecond\x1b[?2026h\x1b[?2026l third\x1b[?2026h fourth'));
    expect(terminal.screen().first, 'second third');
    terminal.write(_bytes('\x1b[?2026l'));
    expect(terminal.screen().first, 'second third fourth');
    expect(terminal.terminal.cursorVisibleMode, isTrue);
  });

  test('回放跨到即時輸出，查詢照原訊框來源決定是否回覆', () {
    final terminal = SessionTerminal(cols: 20, rows: 4);
    addTearDown(terminal.dispose);
    final replies = <String>[];
    final inputs = <String>[];
    terminal.onReply = replies.add;
    terminal.onInput = inputs.add;
    terminal.write(_bytes('\x1b[?2026h\x1b[6n'));
    terminal.write(_bytes('live\x1b[6n\x1b[?2026l'), live: true);
    expect(replies, ['\x1b[1;5R']);
    expect(inputs, isEmpty);
  });

  testWidgets('缺少結束標記最多等一秒，逾時查詢仍是終端回覆', (tester) async {
    final terminal = SessionTerminal(cols: 20, rows: 4)..write(_bytes('old'));
    addTearDown(terminal.dispose);
    final replies = <String>[];
    final inputs = <String>[];
    terminal.onReply = replies.add;
    terminal.onInput = inputs.add;
    terminal.write(_bytes('\x1b[?2026h\x1b[H\x1b[Jnew\x1b[6n'), live: true);
    await tester.pump(const Duration(milliseconds: 999));
    expect(terminal.screen().first, 'old');
    await tester.pump(const Duration(milliseconds: 1));
    expect(terminal.screen().first, 'new');
    expect(replies, ['\x1b[1;4R']);
    expect(inputs, isEmpty);
    terminal.write(_bytes(' tail'));
    expect(terminal.screen().first, 'new tail');
  });

  testWidgets('重設與釋放取消待更新內容及計時器', (tester) async {
    final terminal = SessionTerminal(cols: 20, rows: 4);
    terminal.write(_bytes('\x1b[?2026hstale'));
    terminal.reset();
    terminal.write(_bytes('fresh'));
    await tester.pump(const Duration(seconds: 2));
    expect(terminal.screen().first, 'fresh');
    terminal.write(_bytes('\x1b[?2026hstale'));
    terminal.dispose();
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  test('同步輸出跨到改大小時，先依原欄數解析再重排', () {
    final terminal = SessionTerminal(cols: 5, rows: 4);
    addTearDown(terminal.dispose);
    terminal.write(_bytes('\x1b[?2026habcdefghij'));
    terminal.resize(10, 4);
    terminal.write(_bytes('\x1b[?2026l'));
    expect(terminal.text(), 'abcdefghij');
  });

  testWidgets('影子終端換上時保留尚未完成的同步更新', (tester) async {
    final terminal = SessionTerminal(cols: 20, rows: 4)..write(_bytes('visible'));
    addTearDown(terminal.dispose);
    terminal.beginShadow();
    terminal.writeShadow(_bytes('previous\x1b[?2026h\x1b[H\x1b[Jnext'));
    await tester.pump(const Duration(milliseconds: 1));
    expect(terminal.shadowSettled, isTrue);
    terminal.commitShadow();
    expect(terminal.screen().first, 'previous');
    terminal.write(_bytes('\x1b[?2026l'));
    expect(terminal.screen().first, 'next');
  });

  test('缺少結束標記且輸出超過上限時也會交付，不會無限累積', () {
    final terminal = SessionTerminal(cols: 20, rows: 4);
    addTearDown(terminal.dispose);
    terminal.write(_bytes('\x1b[?2026h${' ' * (1024 * 1024)}done'));
    expect(terminal.text(), endsWith('done'));
  });

  testWidgets('影子更新跨到眼前 PTY 改大小，先依舊欄數完成解析再換上', (tester) async {
    final terminal = SessionTerminal(cols: 5, rows: 4)..write(_bytes('old'));
    addTearDown(terminal.dispose);
    terminal.beginShadow();
    terminal.writeShadow(_bytes('\x1b[?2026habcdeFG'));
    await tester.pump(const Duration(milliseconds: 1));
    terminal.resize(10, 4);
    terminal.commitShadow();
    expect(terminal.text(), 'abcdeFG');
    terminal.write(_bytes('\x1b[?2026l'));
    expect(terminal.text(), 'abcdeFG');
  });
}
