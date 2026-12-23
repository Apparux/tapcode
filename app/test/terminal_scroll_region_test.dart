// 非全螢幕 TUI 先搬動底部區域，再於上方輸出歷史；移動後每列仍須屬於緩衝，否則下一次插入會丟失輸出。
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/state/session_terminal.dart';

import 'login_test.dart' show phone, wrap;
import 'terminal_mobile_motion_test.dart' show MotionHarness, position;

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

String inlineScrollUpdate(int number) =>
    '\x1b[?2026h\x1b[4;6r\x1b[6;1H\n'
    '\x1b[1;3r\x1b[3;1H\rhistory $number\r\n'
    '\x1b[r\x1b[6;1Hprompt>\x1b[?2026l';

SessionTerminal inlineScrollTerminal({int cols = 60}) =>
    SessionTerminal(cols: cols, rows: 6)..write(_bytes([for (var i = 0; i < 180; i++) inlineScrollUpdate(i)].join()));

void _attached(SessionTerminal terminal) {
  final lines = terminal.terminal.buffer.lines;
  expect(lines.toList().toSet(), hasLength(lines.length));
  for (var i = 0; i < lines.length; i++) {
    expect(lines[i].attached, isTrue, reason: '第 $i 列仍須屬於緩衝');
    expect(lines[i].index, i);
  }
}

void main() {
  final movements = <String, String>{
    'LF': '\x1b[4;6r\x1b[6;1H\n',
    'IND': '\x1b[4;6r\x1b[6;1H\x1bD',
    'NEL': '\x1b[4;6r\x1b[6;1H\x1bE',
    'RI': '\x1b[4;6r\x1b[4;1H\x1bM',
    'SU': '\x1b[4;6r\x1b[S',
    'SD': '\x1b[4;6r\x1b[T',
    'DL': '\x1b[4;6r\x1b[4;1H\x1b[M',
    'wrap': '\x1b[4;6r\x1b[6;1H${'x' * 25}',
    'REP': '\x1b[4;6r\x1b[6;1Hx\x1b[25b',
  };
  for (final entry in movements.entries) {
    test('${entry.key} 搬列後保留列歸屬，上方輸出可加入歷史', () {
      final terminal = SessionTerminal(cols: 10, rows: 6)
        ..write(_bytes([for (var i = 0; i < 6; i++) 'row $i'].join('\r\n')));
      addTearDown(terminal.dispose);
      terminal.write(_bytes(entry.value));
      _attached(terminal);
      terminal.write(_bytes('\x1b[1;3r\x1b[3;1H\n'));
      expect(terminal.terminal.buffer.scrollBack, 1);
      expect(terminal.text(), contains('row 0'));
      _attached(terminal);
    });
  }

  test('全螢幕 TUI 搬列可繼續輸出，但不建立主畫面歷史', () {
    final terminal = SessionTerminal(cols: 10, rows: 6);
    addTearDown(terminal.dispose);
    terminal.write(_bytes('\x1b[?1049h${'line\r\n' * 30}'));
    expect(terminal.terminal.isUsingAltBuffer, isTrue);
    expect(terminal.terminal.buffer.scrollBack, 0);
    _attached(terminal);
    terminal.write(_bytes('\x1b[?1049l${inlineScrollUpdate(1)}'));
    expect(terminal.terminal.isUsingAltBuffer, isFalse);
    expect(terminal.terminal.buffer.scrollBack, greaterThan(0));
  });

  test('影子回放也保留非全螢幕 TUI 的歷史列', () async {
    final terminal = SessionTerminal(cols: 60, rows: 6);
    addTearDown(terminal.dispose);
    terminal.beginShadow();
    terminal.writeShadow(_bytes([for (var i = 0; i < 100; i++) inlineScrollUpdate(i)].join()));
    while (!terminal.shadowSettled) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    terminal.commitShadow();
    expect(terminal.terminal.buffer.scrollBack, 100);
    expect(terminal.text(), contains('history 0'));
    expect(terminal.text(), contains('history 99'));
    _attached(terminal);
  });

  test('歷史達到上限並繞回緩衝後，分區重畫仍可加入新列與更改尺寸', () {
    final terminal = SessionTerminal(cols: 60, rows: 6);
    addTearDown(terminal.dispose);
    for (var i = 0; i < 6000; i++) {
      terminal.write(_bytes(inlineScrollUpdate(i)));
    }
    expect(terminal.terminal.buffer.lines.length, 5000);
    expect(terminal.text(), contains('history 5999'));
    _attached(terminal);
    terminal.resize(40, 12);
    terminal.write(_bytes(inlineScrollUpdate(6000)));
    expect(terminal.text(), contains('history 6000'));
    _attached(terminal);
  });

  test('明確的清除歷史序列仍照終端協定清除歷史', () {
    final terminal = inlineScrollTerminal();
    addTearDown(terminal.dispose);
    expect(terminal.terminal.buffer.scrollBack, greaterThan(0));
    terminal.write(_bytes('\x1b[3J'));
    expect(terminal.terminal.buffer.scrollBack, 0);
    expect(terminal.text(), isNot(contains('history 0')));
    terminal.write(_bytes(inlineScrollUpdate(180)));
    expect(terminal.terminal.buffer.scrollBack, 1);
    expect(terminal.text(), contains('history 180'));
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    for (final cols in [60, 120]) {
      testWidgets('$platform ${cols == 60 ? '網格' : '閱讀版'}：單指捲動非全螢幕歷史，持續重畫不拉回尾端', (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        await phone(tester);
        final terminal = inlineScrollTerminal(cols: cols);
        final sent = <String>[];
        await tester.pumpWidget(wrap(MotionHarness(terminal: terminal, onInput: sent.add), Brightness.light));
        await tester.pumpAndSettle();
        final scroll = position(tester);
        final before = scroll.pixels;
        expect(terminal.terminal.isUsingAltBuffer, isFalse);
        expect(terminal.terminal.buffer.scrollBack, 180);
        expect(scroll.maxScrollExtent, greaterThan(1000));
        await tester.dragFrom(const Offset(160, 240), const Offset(0, 160));
        await tester.pumpAndSettle();
        expect(scroll.pixels, lessThan(before - 60));
        expect(sent, isEmpty, reason: '非全螢幕單指拖動只讀本機歷史，不送 CLI 滾輪');
        final held = scroll.pixels;
        for (var i = 180; i < 190; i++) {
          terminal.write(_bytes(inlineScrollUpdate(i)));
          await tester.pump(const Duration(milliseconds: 130));
          expect(scroll.pixels, closeTo(held, 1));
        }
        expect(find.bySemanticsLabel('回到最新输出（有新输出）'), findsOneWidget);
        await tester.tap(find.bySemanticsLabel('回到最新输出（有新输出）'));
        await tester.pumpAndSettle();
        expect(scroll.pixels, closeTo(scroll.maxScrollExtent, 0.5));
        await tester.pumpWidget(const SizedBox());
        terminal.dispose();
      });
    }
  }
}
