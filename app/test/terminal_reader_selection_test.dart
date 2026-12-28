// 閱讀版的選取：只建出看得到的那幾列，選取仍記在內容上。選好之後捲走、拖選途中捲動、有新輸出、前面的列被移除、CLI 就地重畫，
// 複製到的都是當初選的那些字，畫面上的底色也標在同樣的字上。
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kDoubleTapMinTime, kLongPressTimeout, kSecondaryMouseButton;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show wrap;
import 'pages_fakes.dart' show phone1x;
import 'terminal_view_test.dart' show bytes, stage;

String _line(int i) => 'line $i: alpha$i beta$i';
List<String> _lines(int from, int to) => [for (var i = from; i <= to; i++) _line(i)];

class _Reader {
  _Reader(this.tester, this.terminal, this.stage);

  final WidgetTester tester;
  final SessionTerminal terminal;
  final GlobalKey<TerminalStageState> stage;

  ScrollPosition get scroll => tester
      .state<ScrollableState>(find.descendant(of: find.byType(TerminalStage), matching: find.byType(Scrollable)).first)
      .position;

  Rect get view =>
      tester.getRect(find.descendant(of: find.byType(TerminalStage), matching: find.byType(CustomScrollView)));

  /// 建出來的每一列字，由上到下。
  List<RenderParagraph> get rows => [
    for (final element in find.bySubtype<RichText>(skipOffstage: false).evaluate())
      if (element.renderObject case final RenderParagraph row when '${row.runtimeType}' == '_ReaderParagraph') row,
  ]..sort((a, b) => a.localToGlobal(Offset.zero).dy.compareTo(b.localToGlobal(Offset.zero).dy));

  static String textOf(RenderParagraph row) => row.text.toPlainText();

  RenderParagraph row(String text) => rows.singleWhere((row) => textOf(row) == text);

  /// [text] 那一列第 [offset] 個字左緣的中間。
  Offset at(String text, int offset) {
    final paragraph = row(text);
    final last = offset == text.length;
    final box = paragraph
        .getBoxesForSelection(
          TextSelection(baseOffset: last ? offset - 1 : offset, extentOffset: last ? offset : offset + 1),
        )
        .first
        .toRect();
    return paragraph.localToGlobal(
      last ? box.centerRight + const Offset(0.4, 0) : box.centerLeft + const Offset(0.4, 0),
    );
  }

  /// 畫面上標了底色的字，由上到下（一列一段）。
  List<String> get painted => [
    for (final row in rows)
      for (final selection in row.selections)
        if (!selection.isCollapsed) selection.textInside(textOf(row)),
  ];

  String get selected => stage.currentState!.selectedText;

  /// 按快捷鍵複製，讀剪貼簿；沒有寫進剪貼簿時是 null。
  Future<String?> copy() async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    final modifier = defaultTargetPlatform == TargetPlatform.macOS
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(modifier);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(modifier);
    await tester.pump();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null);
    return copied;
  }

  Future<void> scrollTo(double pixels) async {
    scroll.jumpTo(pixels.clamp(0, scroll.maxScrollExtent));
    await tester.pump();
    await tester.pump();
  }

  /// 把 [text] 那一列捲到畫面中間。
  Future<void> show(String text) async {
    while (true) {
      final found = rows.where((row) => textOf(row) == text).firstOrNull;
      if (found != null) {
        final top = found.localToGlobal(Offset.zero).dy;
        await scrollTo(scroll.pixels + top - view.center.dy);
        return;
      }
      final before = scroll.pixels;
      await scrollTo(before - 800);
      if (scroll.pixels == before) fail('找不到「$text」');
    }
  }

  /// 滑鼠按著從 [from] 拖到 [to]，不放開。
  Future<TestGesture> press(Offset from, Offset to) async {
    final drag = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
    await tester.pump();
    for (var step = 1; step <= 4; step++) {
      await drag.moveTo(Offset.lerp(from, to, step / 4)!);
      await tester.pump();
    }
    return drag;
  }

  Future<void> drop(TestGesture drag) async {
    await drag.up();
    await drag.removePointer();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> select(Offset from, Offset to) async => drop(await press(from, to));

  /// CLI 又輸出了 [text]，等閱讀版排好（最快 120 毫秒一次）。
  Future<void> output(String text) async {
    terminal.write(bytes(text));
    await settle();
  }

  Future<void> settle() async {
    await tester.pump(const Duration(milliseconds: 130));
    await tester.pump();
    await tester.pump();
  }
}

/// 打開閱讀版：終端 120 欄，畫面只有 402 寬。
Future<_Reader> _open(WidgetTester tester, String text, {bool touch = false}) async {
  if (touch) {
    await phone1x(tester);
  } else {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }
  final terminal = SessionTerminal(cols: 120, rows: 40, maxLines: 2000)..write(bytes(text));
  final focus = FocusNode();
  final key = GlobalKey<TerminalStageState>();
  addTearDown(terminal.dispose);
  addTearDown(focus.dispose);
  addTearDown(() => tester.pumpWidget(const SizedBox()));
  await tester.pumpWidget(
    wrap(
      UiScale(
        touch: touch,
        child: stage(key: key, terminal: terminal, size: (cols: 120, rows: 40), focus: focus),
      ),
      Brightness.light,
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  final reader = _Reader(tester, terminal, key);
  expect(reader.rows, isNotEmpty);
  return reader;
}

void main() {
  final history = _lines(0, 1499).join('\r\n');

  group('選好之後捲動', () {
    for (final (name, from, to) in [('往下拖', 1031, 1039), ('往上拖', 1039, 1031)]) {
      testWidgets('$name選九行，捲走再複製是同樣的字，捲回來底色標在原處', (tester) async {
        final reader = await _open(tester, history);
        await reader.show(_line(1035));
        final (first, last) = (_line(1031), _line(1039));
        final (head, tail) = (reader.at(first, 5), reader.at(last, 10));
        await reader.select(from < to ? head : tail, from < to ? tail : head);
        final expected = [first.substring(5), ..._lines(1032, 1038), last.substring(0, 10)];
        expect(await reader.copy(), expected.join('\n'));
        expect(reader.painted, expected);
        final home = reader.scroll.pixels;
        for (final away in [home + 3000, home - 3000, reader.scroll.maxScrollExtent, 0.0]) {
          await reader.scrollTo(away);
          expect(reader.rows.map(_Reader.textOf), isNot(contains(_line(1035))));
          expect(reader.painted, isEmpty);
          expect(await reader.copy(), expected.join('\n'));
        }
        // 捲到只剩後半段：看得到的那幾列照樣標示。
        await reader.scrollTo(home);
        expect(reader.painted, expected);
        expect(await reader.copy(), expected.join('\n'));
        expect(reader.rows.length, lessThan(200));
      });
    }

    testWidgets('雙擊選詞、三擊選行，捲走再複製', (tester) async {
      final reader = await _open(tester, history);
      Future<void> click(Offset at, int times) async {
        for (var i = 0; i < times; i++) {
          final tap = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
          await tester.pump();
          await tap.up();
          await tap.removePointer();
          await tester.pump(kDoubleTapMinTime);
        }
        await tester.pump(const Duration(milliseconds: 400));
      }

      for (final (times, expected) in [(2, 'alpha1035'), (3, _line(1035))]) {
        await reader.show(_line(1035));
        await click(reader.at(_line(1035), 13), times);
        expect(reader.painted, [expected]);
        await reader.scrollTo(reader.scroll.pixels + 3000);
        expect(reader.painted, isEmpty);
        expect(await reader.copy(), expected);
      }
    }, variant: const TargetPlatformVariant({TargetPlatform.macOS, TargetPlatform.linux}));

    testWidgets('手機長按選字並往下延伸，捲走再複製', (tester) async {
      final reader = await _open(tester, history, touch: true);
      await reader.show(_line(1035));
      final finger = await tester.startGesture(reader.at(_line(1035), 13));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
      expect(reader.selected, 'alpha1035');
      await finger.moveTo(reader.at(_line(1036), 13));
      await tester.pump();
      await finger.moveTo(reader.at(_line(1038), 13));
      await tester.pump();
      await finger.up();
      await tester.pump(const Duration(milliseconds: 300));
      final expected = ['alpha1035 beta1035', ..._lines(1036, 1037), 'line 1038: alpha1038'];
      expect(reader.selected, expected.join('\n'));
      expect(reader.painted, expected);
      final home = reader.scroll.pixels;
      // 快滑一小段：選到的行還在畫面上，底色與複製的字都不變。
      final flick = await tester.startGesture(reader.view.center);
      for (var step = 1; step <= 6; step++) {
        await flick.moveBy(const Offset(0, 15));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pump(const Duration(milliseconds: 200));
      await flick.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(reader.scroll.pixels, isNot(home));
      expect(reader.painted, expected);
      expect(await reader.copy(), expected.join('\n'));
      await reader.scrollTo(home);
      // 手指滑走三千多像素。
      for (var i = 0; i < 10; i++) {
        final swipe = await tester.startGesture(reader.view.center + const Offset(0, 200));
        for (var step = 1; step <= 5; step++) {
          await swipe.moveBy(const Offset(0, -80));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await tester.pump(const Duration(milliseconds: 200));
        await swipe.up();
        await tester.pump();
      }
      expect(reader.scroll.pixels, greaterThan(home + 3000));
      expect(reader.painted, isEmpty);
      expect(await reader.copy(), expected.join('\n'));
      await reader.scrollTo(home);
      expect(reader.painted, expected);
    });

    testWidgets('全選後捲動與複製，建出來的列數不變多', (tester) async {
      final reader = await _open(tester, history);
      // 點一下讓選字區拿到焦點，快捷鍵才送到這裡。
      await reader.select(reader.view.center, reader.view.center + const Offset(40, 0));
      tester
          .state<SelectionAreaState>(find.byType(SelectionArea))
          .selectableRegion
          .selectAll(SelectionChangedCause.toolbar);
      await tester.pump();
      for (final to in [0.0, 5000.0, reader.scroll.maxScrollExtent]) {
        await reader.scrollTo(to);
        expect(reader.rows.length, lessThan(200));
        expect(reader.painted, reader.rows.map(_Reader.textOf));
        expect(await reader.copy(), _lines(700, 1499).join('\n'));
      }
    });

    testWidgets('空行複製成空行、折行接成同一行、框線照原樣', (tester) async {
      final long = List.generate(40, (i) => 'word$i').join(' ');
      final reader = await _open(
        tester,
        [..._lines(0, 499), 'head', '', long, '── box ──', '', 'tail', ..._lines(500, 999)].join('\r\n'),
      );
      await reader.show('── box ──');
      await reader.select(reader.at('head', 2), reader.at('tail', 3));
      final expected = ['ad', '', long, '── box ──', '', 'tai'].join('\n');
      expect(await reader.copy(), expected);
      await reader.scrollTo(reader.scroll.pixels - 3000);
      expect(await reader.copy(), expected);
    });

    testWidgets('從行尾右邊的空白、兩行之間、最後一行下方開始拖', (tester) async {
      final reader = await _open(tester, _lines(0, 20).join('\r\n'));
      final to = reader.at(_line(6), 8);
      final row = reader.row(_line(10));
      final top = row.localToGlobal(Offset.zero).dy;
      final right = reader.at(_line(10), _line(10).length).dx;
      final below = reader.at(_line(20), 0).dy;
      String upTo(int last, [int? end]) =>
          [_line(6).substring(8), ..._lines(7, last - 1), _line(last).substring(0, end)].join('\n');
      for (final (from, expected) in [
        (Offset(right + 60, reader.at(_line(10), 0).dy), upTo(10)),
        (Offset(reader.view.right - 2, reader.at(_line(10), 0).dy), upTo(10)),
        (Offset(reader.at(_line(10), 12).dx, top + 0.2), upTo(10, 12)),
        (Offset(reader.at(_line(9), 12).dx, top - 0.2), upTo(9, 12)),
        (Offset(reader.view.left + 1, below + 20), upTo(20)),
        (Offset(right + 60, below + 150), upTo(20)),
      ]) {
        await reader.select(from, to);
        expect(reader.selected, expected, reason: '$from');
        await reader.select(to, from);
        expect(reader.selected, expected, reason: '拖到 $from');
      }
    });

    testWidgets('按右鍵的「复制」包含捲出畫面的那幾行', (tester) async {
      final reader = await _open(tester, history);
      await reader.show(_line(1000));
      await reader.select(reader.at(_line(1000), 0), reader.at(_line(1015), 8));
      final expected = [..._lines(1000, 1014), _line(1015).substring(0, 8)].join('\n');
      await reader.scrollTo(reader.scroll.pixels + 1700);
      await reader.scrollTo(reader.scroll.pixels - 1300);
      expect(reader.painted, isNotEmpty);
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final right = await tester.startGesture(
        reader.view.center,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await right.up();
      await right.removePointer();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();
      expect(copied, expected);
    });
  });

  group('按住拖選途中捲動', () {
    for (final down in [true, false]) {
      testWidgets('往${down ? '下' : '上'}捲 2400 像素，起點到指標之間一行不少', (tester) async {
        final reader = await _open(tester, history);
        final anchor = _line(down ? 1031 : 1300);
        await reader.show(anchor);
        final start = reader.at(anchor, 5);
        final edge = Offset(reader.view.left + 100, reader.view.center.dy + (down ? 120 : -120));
        final drag = await reader.press(start, edge);
        for (var i = 0; i < 24; i++) {
          reader.scroll.jumpTo(reader.scroll.pixels + (down ? 100 : -100));
          await tester.pump(const Duration(milliseconds: 16));
          await drag.moveTo(edge + Offset(0, i.isEven ? 1 : 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        // 指標底下的那一列。
        final under = reader.rows.lastWhere((row) => row.localToGlobal(Offset.zero).dy <= edge.dy);
        final number = int.parse(RegExp(r'line (\d+)').firstMatch(_Reader.textOf(under))![1]!);
        expect((number - (down ? 1031 : 1300)).abs(), greaterThan(140));
        void check() {
          final lines = reader.selected.split('\n');
          if (down) {
            expect(lines.first, anchor.substring(5));
            expect(lines.sublist(1, lines.length - 1), _lines(1032, number - 1));
            expect(_line(number), startsWith(lines.last));
          } else {
            expect(lines.last, anchor.substring(0, 5));
            expect(lines.sublist(1, lines.length - 1), _lines(number + 1, 1299));
            expect(_line(number), endsWith(lines.first));
          }
        }

        check();
        await reader.drop(drag);
        check();
        expect(reader.rows.length, lessThan(200));
      });
    }

    testWidgets('按住停在上緣、下緣附近：自動捲動並一直選下去', (tester) async {
      final reader = await _open(tester, history);
      await reader.show(_line(1100));
      for (final down in [true, false]) {
        final anchor = _line(1100);
        final edge = down ? reader.view.bottomCenter - const Offset(0, 6) : reader.view.topCenter + const Offset(0, 6);
        final before = reader.scroll.pixels;
        final drag = await reader.press(reader.at(anchor, 5), edge);
        for (var i = 0; i < 120; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect((reader.scroll.pixels - before) * (down ? 1 : -1), greaterThan(300));
        await reader.drop(drag);
        final stopped = reader.scroll.pixels;
        await tester.pump(const Duration(seconds: 1));
        expect(reader.scroll.pixels, stopped);
        final lines = reader.selected.split('\n');
        expect(lines.length, greaterThan(40));
        expect(down ? lines.first : lines.last, down ? anchor.substring(5) : anchor.substring(0, 5));
        final (from, to) = down ? (1101, 1100 + lines.length - 2) : (1101 - lines.length + 1, 1099);
        expect(lines.sublist(1, lines.length - 1), _lines(from, to));
        await reader.show(anchor);
      }
    });

    testWidgets('按住時一直有新輸出：起點仍是原來的字', (tester) async {
      final reader = await _open(tester, history);
      final anchor = _line(1490);
      final drag = await reader.press(reader.at(anchor, 5), reader.at(_line(1494), 8));
      expect(reader.selected.split('\n').first, anchor.substring(5));
      for (var i = 1500; i < 1530; i++) {
        await reader.output('\r\n${_line(i)}');
      }
      final lines = reader.selected.split('\n');
      expect(lines.first, anchor.substring(5));
      expect(lines.length, greaterThan(30));
      expect(lines.sublist(1, lines.length - 1), _lines(1491, 1490 + lines.length - 2));
      await reader.drop(drag);
    });
  });

  for (final (at, more) in [(702, 10), (1000, 320)]) {
    testWidgets('按住時起點那一行被移除（一次多了 $more 行）：從還在的第一行算起', (tester) async {
      final reader = await _open(tester, history);
      await reader.scrollTo(0);
      if (at > 720) await reader.scrollTo(reader.rows.first.size.height * (at - 720));
      final drag = await reader.press(reader.at(_line(at), 5), reader.at(_line(at + 10), 8));
      await reader.output('\r\n${_lines(1500, 1499 + more).join('\r\n')}');
      final lines = reader.selected.split('\n');
      expect(lines.length, greaterThan(5));
      expect(lines.sublist(0, lines.length - 1), _lines(700 + more, 700 + more + lines.length - 2));
      await reader.drop(drag);
      expect(reader.selected, lines.join('\n'));
    });
  }

  group('選取後有新輸出', () {
    testWidgets('仍是原來的字，底色跟著移動', (tester) async {
      final reader = await _open(tester, history);
      await reader.select(reader.at(_line(1480), 5), reader.at(_line(1484), 10));
      final expected = [_line(1480).substring(5), ..._lines(1481, 1483), _line(1484).substring(0, 10)];
      for (var i = 1500; i < 1510; i++) {
        await reader.output('\r\n${_line(i)}');
        expect(reader.selected, expected.join('\n'));
        expect(reader.painted, expected);
      }
      expect(await reader.copy(), expected.join('\n'));
    });

    testWidgets('選取的一部分被移除：剩下的照原樣，不換成別的行；全部被移除就沒有選取', (tester) async {
      final reader = await _open(tester, history);
      await reader.scrollTo(0);
      await reader.select(reader.at(_line(702), 5), reader.at(_line(709), 10));
      final tail = _line(709).substring(0, 10);
      expect(reader.selected, [_line(702).substring(5), ..._lines(703, 708), tail].join('\n'));
      // 移除到 702 為止：第一行不見，其餘照舊。
      await reader.output('\r\n${_lines(1500, 1502).join('\r\n')}');
      expect(reader.selected, [..._lines(703, 708), tail].join('\n'));
      await reader.scrollTo(0);
      expect(reader.painted, [..._lines(703, 708), tail]);
      await reader.output('\r\n${_lines(1503, 1507).join('\r\n')}');
      expect(await reader.copy(), [_line(708), tail].join('\n'));
      await reader.output('\r\n${_lines(1508, 1540).join('\r\n')}');
      expect(reader.selected, isEmpty);
      expect(reader.painted, isEmpty);
      expect(await reader.copy(), isNull);
    });

    testWidgets('折成好幾列的一行先被移除前半段：選到的字照樣對得上', (tester) async {
      // 每一行佔終端 3 列（120 欄），閱讀版從第 400 列開始：第 134 行是第一個完整的一行。
      String long(int i) => 'row$i ${'abcdefghij$i' * 30}'.substring(0, 300);
      final reader = await _open(tester, [for (var i = 0; i < 400; i++) long(i)].join('\r\n'));
      await reader.scrollTo(0);
      await reader.select(reader.at(long(134), 150), reader.at(long(136), 20));
      final rest = [long(135), long(136).substring(0, 20)];
      expect(reader.selected, [long(134).substring(150), ...rest].join('\n'));
      await reader.output('\r\n1\r\n2\r\n3');
      expect(reader.selected, [long(134).substring(150), ...rest].join('\n'));
      await reader.output('\r\n4');
      expect(reader.selected, [long(134).substring(240), ...rest].join('\n'));
      await reader.output('\r\n5');
      expect(reader.selected, rest.join('\n'));
    });

    testWidgets('最後一行接著長：只含當初選的字；全選後的新行不算在內', (tester) async {
      final reader = await _open(tester, history);
      await reader.select(reader.at(_line(1498), 0), reader.at(_line(1499), _line(1499).length));
      expect(reader.selected, _lines(1498, 1499).join('\n'));
      await reader.output(' more words');
      expect(reader.selected, _lines(1498, 1499).join('\n'));
      expect(reader.painted, _lines(1498, 1499));
      tester
          .state<SelectionAreaState>(find.byType(SelectionArea))
          .selectableRegion
          .selectAll(SelectionChangedCause.toolbar);
      await tester.pump();
      await reader.output('\r\nnew');
      expect(reader.selected, [..._lines(701, 1498), '${_line(1499)} more words'].join('\n'));
    });

    testWidgets('CLI 就地重畫底部那一塊：字往下移時選取跟著移，改寫掉的那一行不換成別的字', (tester) async {
      String frame(int seconds) =>
          ['step one', 'step two', '', 'step three', '* working ${seconds}s', '> '].join('\r\n');
      final reader = await _open(tester, '$history\r\n${frame(1)}');
      String redraw(String above, int seconds) =>
          '\x1b[5A\r${[for (var i = 0; i < 6; i++) '\x1b[2K'].join('\x1b[1B')}\x1b[5A\r$above${frame(seconds)}';
      await reader.select(reader.at('step one', 5), reader.at('step three', 6));
      const expected = ['one', 'step two', ' ', 'step t'];
      expect(reader.painted, expected);
      for (var i = 2; i < 6; i++) {
        // 上方插進新的一行：同一列終端現在是別的字。
        await reader.output(redraw('done $i\r\n', i));
        expect(await reader.copy(), 'one\nstep two\n\nstep t');
        expect(reader.painted, expected);
      }
      await reader.select(reader.at('step three', 5), reader.at('* working 5s', 9));
      expect(reader.selected, 'three\n* working');
      await reader.output(redraw('', 6));
      expect(reader.selected, 'three');
      // 只選了會改寫的那一行：改寫之後原來的字已經不在。
      await reader.select(reader.at('* working 6s', 2), reader.at('* working 6s', 9));
      expect(reader.selected, 'working');
      await reader.output(redraw('', 7));
      expect(reader.selected, isEmpty);
    });

    testWidgets('從會改寫的那一行開始拖：拖選途中重畫，起點留在那一行', (tester) async {
      String frame(int seconds) => ['step one', 'step two', '* working ${seconds}s', '> '].join('\r\n');
      final reader = await _open(tester, '$history\r\n${frame(1)}');
      final drag = await reader.press(reader.at('* working 1s', 9), reader.at('step one', 5));
      expect(reader.selected, 'one\nstep two\n* working');
      await reader.output('\x1b[3A\r\x1b[J${frame(2)}');
      expect(reader.selected, 'one\nstep two\n* working');
      await drag.moveTo(reader.at('step two', 5));
      await tester.pump();
      expect(reader.selected, 'two\n* working');
      await reader.drop(drag);
    });

    testWidgets('背景補齊完整的內容後整份換上、終端改變大小：仍是原來的字', (tester) async {
      final reader = await _open(tester, _lines(900, 1499).join('\r\n'));
      await reader.show(_line(1400));
      await reader.select(reader.at(_line(1398), 5), reader.at(_line(1402), 10));
      final expected = [_line(1398).substring(5), ..._lines(1399, 1401), _line(1402).substring(0, 10)];
      reader.terminal
        ..beginShadow(maxLines: 2000)
        ..writeShadow(bytes(_lines(0, 1503).join('\r\n')));
      while (!reader.terminal.shadowSettled) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      reader.terminal.commitShadow();
      await reader.settle();
      expect(reader.selected, expected.join('\n'));
      await reader.show(_line(1400));
      expect(reader.painted, expected);
      reader.terminal.resize(100, 30);
      await reader.settle();
      expect(await reader.copy(), expected.join('\n'));
    });

    testWidgets('換到全螢幕畫面：原來的字不在了，沒有選取', (tester) async {
      final reader = await _open(tester, history);
      await reader.select(reader.at(_line(1480), 5), reader.at(_line(1484), 10));
      await reader.output('\x1b[?1049h\x1b[Hfull screen app\r\nstatus');
      expect(reader.selected, isEmpty);
      expect(reader.painted, isEmpty);
    });
  });
}
