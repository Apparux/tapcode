// 正式頁同時啟用雙指縮放、捲動與 CLI 滾輪；PTY 回音刻意延遲，覆蓋真實手機的尺寸變化。
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_terminal.dart';

import 'login_test.dart' show phone, wrap;

Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));

class MotionHarness extends StatefulWidget {
  const MotionHarness({
    super.key,
    required this.terminal,
    this.width = 402,
    this.height = 649.5,
    this.font = 12,
    this.mine = true,
    this.onInput,
    this.onPinch,
  });
  final SessionTerminal terminal;
  final double width;
  final double height;
  final int font;
  final bool mine;
  final ValueChanged<String>? onInput;
  final ValueChanged<int>? onPinch;
  @override
  State<MotionHarness> createState() => _MotionHarnessState();
}

class _MotionHarnessState extends State<MotionHarness> {
  final focus = FocusNode();
  @override
  void dispose() {
    focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.topLeft,
    child: SizedBox(
      width: widget.width,
      height: widget.height,
      child: TerminalStage(
        terminal: widget.terminal,
        size: (cols: widget.terminal.cols, rows: widget.terminal.rows),
        fontSize: widget.font,
        agent: 'codex',
        mine: widget.mine,
        direct: false,
        connecting: false,
        focusNode: focus,
        onFit: (_, _) {},
        onReader: (_) {},
        onInput: (data, {typed = false}) => widget.onInput?.call(data),
        onPinch: widget.onPinch ?? (_) {},
        onCopyOutput: () {},
      ),
    ),
  );
}

ScrollPosition position(WidgetTester tester) => tester
    .state<ScrollableState>(find.descendant(of: find.byType(TerminalStage), matching: find.byType(Scrollable)).first)
    .position;

void main() {
  testWidgets('遠端PTY縮回手機寬度時先保留進行中的閱讀版拖動，再交接歷史位置與回到底部入口', (tester) async {
    await phone(tester);
    final terminal = SessionTerminal(cols: 120, rows: 48)
      ..write(bytes(List.generate(200, (i) => 'line $i alpha beta\r\n').join()));
    Future<void> mount() async {
      await tester.pumpWidget(wrap(MotionHarness(terminal: terminal), Brightness.light));
      await tester.pump();
    }

    await mount();
    await tester.pumpAndSettle();
    final reader = position(tester);
    final drag = await tester.startGesture(const Offset(160, 260));
    await drag.moveTo(const Offset(160, 340));
    await tester.pump();
    terminal.resize(62, 48);
    await mount();
    await tester.pump(const Duration(milliseconds: 100));
    expect(position(tester), same(reader));
    await drag.moveTo(const Offset(160, 400));
    await tester.pump();
    expect(reader.maxScrollExtent - reader.pixels, greaterThan(40));
    await drag.up();
    await tester.pumpAndSettle();
    expect(position(tester), isNot(same(reader)));
    expect(position(tester).maxScrollExtent - position(tester).pixels, greaterThan(20));
    expect(find.bySemanticsLabel('回到最新输出'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('回到最新输出'));
    await tester.pumpAndSettle();
    expect(position(tester).pixels, closeTo(position(tester).maxScrollExtent, .5));
    await tester.pumpWidget(const SizedBox());
    terminal.dispose();
  });

  testWidgets('背景補齊較早的回放時，保留正在閱讀位置距離尾端的距離', (tester) async {
    await phone(tester);
    String history(int start) => [for (var i = start; i < 200; i++) 'line $i abc\r\n'].join();
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes(history(80)));
    await tester.pumpWidget(wrap(MotionHarness(terminal: terminal), Brightness.light));
    await tester.pumpAndSettle();
    final scroll = position(tester);
    scroll.jumpTo(scroll.maxScrollExtent - 300);
    await tester.pump();
    final gap = scroll.maxScrollExtent - scroll.pixels;
    terminal.beginShadow();
    terminal.writeShadow(bytes(history(0)));
    for (var i = 0; i < 30 && !terminal.shadowSettled; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(terminal.shadowSettled, isTrue);
    terminal.commitShadow();
    await tester.pump();
    expect(scroll.maxScrollExtent - scroll.pixels, closeTo(gap, 1));
    await tester.pumpWidget(const SizedBox());
    terminal.dispose();
  });

  testWidgets('預先存在全螢幕滑鼠模式，單指拖動送出CLI滾輪；控制權變化無須等待新輸出', (tester) async {
    await phone(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes('\x1b[?1049h\x1b[?1000h\x1b[?1006hhello'));
    final sent = <String>[];
    Future<void> mount(bool mine) async {
      await tester.pumpWidget(wrap(MotionHarness(terminal: terminal, mine: mine, onInput: sent.add), Brightness.light));
      await tester.pump();
    }

    await mount(false);
    await tester.dragFrom(const Offset(150, 450), const Offset(0, -200));
    await tester.pumpAndSettle();
    expect(sent, isEmpty);
    await mount(true);
    await tester.dragFrom(const Offset(150, 450), const Offset(0, -200));
    await tester.pumpAndSettle();
    expect(sent.where((data) => data.startsWith('\x1b[<65;')), isNotEmpty);
    sent.clear();
    await mount(false);
    await tester.dragFrom(const Offset(150, 250), const Offset(0, 150));
    await tester.pumpAndSettle();
    expect(sent, isEmpty);
    await tester.pumpWidget(const SizedBox());
    terminal.dispose();
  });

  testWidgets('縮放與長按同時啟用時，單指可讀歷史，雙指只在放手後更改字號', (tester) async {
    await phone(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(bytes(List.generate(200, (i) => 'line $i alpha beta\r\n').join()));
    final sizes = <int>[];
    await tester.pumpWidget(wrap(MotionHarness(terminal: terminal, onPinch: sizes.add), Brightness.light));
    await tester.pumpAndSettle();
    final scroll = position(tester);
    final bottom = scroll.pixels;
    await tester.dragFrom(const Offset(150, 300), const Offset(0, 160));
    await tester.pumpAndSettle();
    expect(scroll.pixels, lessThan(bottom - 60));
    expect(sizes, isEmpty);
    final a = await tester.startGesture(const Offset(100, 350), pointer: 4);
    final b = await tester.startGesture(const Offset(200, 350), pointer: 5);
    await tester.pump();
    await a.moveTo(const Offset(70, 350));
    await b.moveTo(const Offset(230, 350));
    await tester.pump();
    expect(sizes, isEmpty);
    await a.up();
    await b.up();
    await tester.pumpAndSettle();
    expect(sizes, isNotEmpty);
    expect(sizes.last, greaterThan(12));
    await tester.pumpWidget(const SizedBox());
    terminal.dispose();
  });

  testWidgets('寬度變更且PTY晚96ms回覆，不切閱讀版、不重建網格或把歷史拉到底', (tester) async {
    await phone(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(bytes(List.generate(200, (i) => 'line $i abc\r\n').join()));
    Future<void> mount(double width) async {
      await tester.pumpWidget(wrap(MotionHarness(terminal: terminal, width: width), Brightness.light));
      await tester.pump();
    }

    await mount(402);
    await tester.pumpAndSettle();
    final scroll = position(tester);
    scroll.jumpTo(scroll.maxScrollExtent / 2);
    await tester.pump();
    final grid = tester.renderObject(
      find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_TerminalGrid'),
    );
    final before = scroll.pixels;
    await mount(360);
    await tester.pump(const Duration(milliseconds: 96));
    expect(position(tester), same(scroll));
    expect(
      tester.renderObject(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_TerminalGrid')),
      same(grid),
    );
    expect(find.byType(SingleChildScrollView), findsNothing);
    expect(scroll.pixels, closeTo(before, 1));
    terminal.resize(55, 48);
    await mount(360);
    await tester.pump(const Duration(milliseconds: 250));
    expect(position(tester), same(scroll));
    expect(find.byType(SingleChildScrollView), findsNothing);
    expect(scroll.pixels, lessThan(scroll.maxScrollExtent - 100));
    await tester.pumpWidget(const SizedBox());
    terminal.dispose();
  });

  testWidgets('PTY只剩20列但本機視口變高，視口立即使用本機高度而非舊PTY高度', (tester) async {
    await phone(tester);
    final terminal = SessionTerminal(cols: 62, rows: 20)..write(bytes(List.generate(200, (i) => 'line $i\r\n').join()));
    await tester.pumpWidget(wrap(MotionHarness(terminal: terminal, height: 649.5), Brightness.light));
    await tester.pumpAndSettle();
    final scroll = position(tester);
    expect(scroll.viewportDimension, greaterThan(600));
    expect(scroll.pixels, closeTo(scroll.maxScrollExtent, .5));
    terminal.resize(62, 48);
    await tester.pumpAndSettle();
    expect(scroll.viewportDimension, greaterThan(600));
    expect(scroll.pixels, closeTo(scroll.maxScrollExtent, .5));
    await tester.pumpWidget(const SizedBox());
    terminal.dispose();
  });

  testWidgets('略寬PTY的縮放比從1變小再回到1，保持網格物件與歷史位置', (tester) async {
    await phone(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(bytes(List.generate(200, (i) => 'line $i abc\r\n').join()));
    Future<void> mount() async {
      await tester.pumpWidget(wrap(MotionHarness(terminal: terminal), Brightness.light));
      await tester.pump();
    }

    await mount();
    await tester.pumpAndSettle();
    final scroll = position(tester);
    scroll.jumpTo(scroll.maxScrollExtent / 2);
    await tester.pump();
    final finder = find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_TerminalGrid');
    final grid = tester.renderObject(finder);
    terminal.resize(64, 48);
    await mount();
    expect(tester.renderObject(finder), same(grid));
    expect(position(tester), same(scroll));
    expect(scroll.pixels, lessThan(scroll.maxScrollExtent - 100));
    terminal.resize(62, 48);
    await mount();
    expect(tester.renderObject(finder), same(grid));
    expect(scroll.pixels, lessThan(scroll.maxScrollExtent - 100));
    await tester.pumpWidget(const SizedBox());
    terminal.dispose();
  });

  testWidgets('閱讀版有新輸出時，從底部緩慢拖動不被拉回', (tester) async {
    await phone(tester);
    final terminal = SessionTerminal(cols: 120, rows: 48)
      ..write(bytes(List.generate(160, (i) => 'line $i alpha beta gamma\r\n').join()));
    await tester.pumpWidget(wrap(MotionHarness(terminal: terminal), Brightness.light));
    await tester.pumpAndSettle();
    final scroll = position(tester);
    final original = scroll.pixels;
    final drag = await tester.startGesture(const Offset(160, 300));
    for (var i = 1; i <= 8; i++) {
      await drag.moveTo(Offset(160, 300 + i * 12));
      terminal.write(bytes('new $i\r\n'));
      await tester.pump(const Duration(milliseconds: 130));
    }
    expect(scroll.pixels, lessThan(original - 30));
    await drag.up();
    await tester.pumpAndSettle();
    expect(scroll.maxScrollExtent - scroll.pixels, greaterThan(30));
    await tester.pumpWidget(const SizedBox());
    terminal.dispose();
  });
}
