// 終端網格的尺寸回饋：iOS 的回彈物理不能在鍵盤收合後持續使用舊邊界做彈跳。
// 只建立 TerminalStage，PTY 尺寸以可調延遲回送，隔離 SessionScreen 的鍵帽、狀態列與安全區。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

class _Harness extends StatefulWidget {
  const _Harness({super.key, required this.terminal, required this.keyboard, required this.echoDelay});

  final SessionTerminal terminal;
  final ValueNotifier<double> keyboard;
  final Duration? echoDelay;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  final focus = FocusNode();
  final timers = <Timer>[];
  final messages = <String>[];
  ({int cols, int rows}) size = (cols: 62, rows: 48);

  void fit(int cols, int rows) {
    messages.add('fit:$cols,$rows');
    final delay = widget.echoDelay;
    if (delay == null) return;
    timers.add(
      Timer(delay, () {
        if (!mounted) return;
        messages.add('size:$cols,$rows');
        widget.terminal.resize(cols, rows);
        setState(() => size = (cols: cols, rows: rows));
      }),
    );
  }

  @override
  void dispose() {
    for (final timer in timers) {
      timer.cancel();
    }
    focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<double>(
    valueListenable: widget.keyboard,
    builder: (context, keyboard, _) => Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: 402,
        height: 649.5 - keyboard,
        child: TerminalStage(
          terminal: widget.terminal,
          size: size,
          fontSize: 12,
          agent: 'shell',
          mine: true,
          direct: false,
          connecting: false,
          focusNode: focus,
          onFit: fit,
          onReader: (_) {},
          onInput: (_, {typed = false}) {},
        ),
      ),
    ),
  );
}

typedef _Sample = ({double pixels, double min, double max, double viewport, bool scrolling, String activity});

_Sample _sample(ScrollPosition position) {
  // 活動型別是這個回歸要查的狀態，確認沒有留在舊尺寸的彈跳活動。
  // ignore: invalid_use_of_protected_member
  final activity = position.activity.runtimeType.toString();
  return (
    pixels: position.pixels,
    min: position.minScrollExtent,
    max: position.maxScrollExtent,
    viewport: position.viewportDimension,
    scrolling: position.isScrollingNotifier.value,
    activity: activity,
  );
}

Future<List<_Sample>> _frames(
  WidgetTester tester,
  ScrollPosition position,
  int count, {
  SessionTerminal? redraw,
  String output = '\x1b[0m',
}) async {
  final samples = <_Sample>[];
  for (var frame = 0; frame < count; frame++) {
    redraw?.write(Uint8List.fromList(utf8.encode(output)));
    await tester.pump(const Duration(milliseconds: 16));
    samples.add(_sample(position));
  }
  return samples;
}

void _stable(List<_Sample> samples, {required String reason}) {
  final last = samples.last;
  expect(samples.every((sample) => (sample.pixels - last.pixels).abs() < 0.05), isTrue, reason: '$reason：$samples');
  expect(samples.every((sample) => sample.min == last.min && sample.max == last.max), isTrue, reason: reason);
  expect(
    samples.every((sample) => !sample.scrolling && sample.activity == 'IdleScrollActivity'),
    isTrue,
    reason: '$reason：$samples',
  );
  expect(last.pixels, inInclusiveRange(last.min - 0.05, last.max + 0.05), reason: reason);
}

void main() {
  for (final alternate in [false, true]) {
    for (final delay in <Duration?>[null, Duration.zero, const Duration(milliseconds: 96)]) {
      for (final (reading, output) in [
        (false, null),
        (true, null),
        (false, '\x1b[0m'),
        (true, '\x1b[0m'),
        (false, '\r\n'),
        (true, '\r\n'),
      ]) {
        final label =
            '${alternate ? '全螢幕' : '捲回'}、${delay == null ? '固定PTY' : 'PTY延遲${delay.inMilliseconds}ms'}、${reading ? '閱讀歷史' : '底部'}、${output == null
                ? '無新輸出'
                : output == '\r\n'
                ? '逐格換行'
                : '逐格SGR'}';
        testWidgets('$label：鍵盤高度0→300→0後網格位置與活動保持穩定', (tester) async {
          tester.view.physicalSize = const Size(402, 874);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final terminal = SessionTerminal(cols: 62, rows: 48);
          final text =
              '${alternate ? '\x1b[?1049h' : ''}${List.generate(200, (index) => 'line_$index alpha beta gamma\r\n').join()}';
          terminal.write(Uint8List.fromList(utf8.encode(text)));
          final keyboard = ValueNotifier(0.0);
          final key = GlobalKey<_HarnessState>();
          try {
            await tester.pumpWidget(
              MaterialApp(
                theme: ThemeData(platform: TargetPlatform.iOS),
                builder: (context, child) => UiScale(
                  touch: true,
                  size: 13,
                  child: TapThemeScope(brightness: Brightness.light, child: child!),
                ),
                home: _Harness(key: key, terminal: terminal, keyboard: keyboard, echoDelay: delay),
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 200));
            final scrollable = tester.state<ScrollableState>(
              find.descendant(of: find.byType(TerminalStage), matching: find.byType(Scrollable)).first,
            );
            final position = scrollable.position;
            expect(position.physics, isA<BouncingScrollPhysics>());
            if (reading && position.maxScrollExtent > 100) {
              position.jumpTo(position.maxScrollExtent / 2);
              await tester.pump();
            }
            final initial = _sample(position);
            final transitions = <_Sample>[];
            for (final height in [80.0, 180.0, 300.0, 180.0, 80.0, 0.0]) {
              keyboard.value = height;
              transitions.addAll(await _frames(tester, position, 1));
            }
            final follow = await _frames(
              tester,
              position,
              120,
              redraw: output == null ? null : terminal,
              output: output ?? '',
            );
            final settled = await _frames(
              tester,
              position,
              30,
              redraw: output == null ? null : terminal,
              output: output ?? '',
            );
            final deltas = [
              for (final index in [0, 1, 5, 15, 30, 60, 119]) follow[index].pixels - follow[index].max,
            ];
            debugPrintSynchronously(
              '$label initial=$initial transitions=$transitions settled=${settled.first}→${settled.last} deltas=$deltas messages=${key.currentState!.messages}',
            );
            if (!reading || initial.max == 0) {
              expect(
                transitions.every((sample) => !sample.scrolling),
                isTrue,
                reason: '純尺寸變更不應啟動使用舊位置的彈跳：$transitions',
              );
              expect(transitions.every((sample) => (sample.pixels - sample.max).abs() < 0.05), isTrue);
              expect(
                settled.every((sample) => (sample.pixels - sample.max).abs() < 0.05),
                isTrue,
                reason: '底部保持跟隨新輸出：$deltas',
              );
            } else {
              expect(
                settled.every((sample) => (sample.pixels - initial.pixels).abs() < 0.05),
                isTrue,
                reason: '閱讀歷史不能被尺寸變更或新輸出帶到底部',
              );
            }
            if (output == '\r\n') {
              expect(settled.every((sample) => !sample.scrolling && sample.activity == 'IdleScrollActivity'), isTrue);
            } else {
              _stable(settled, reason: label);
            }
            expect(tester.takeException(), isNull);
          } finally {
            await tester.pumpWidget(const SizedBox());
            await tester.pump(const Duration(seconds: 1));
            keyboard.dispose();
            terminal.dispose();
          }
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
      }
    }
  }
  testWidgets('真正的慣性捲動遇到鍵盤尺寸變更時繼續移動，最後回到有效邊界', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(Uint8List.fromList(utf8.encode(List.generate(200, (index) => 'line_$index\r\n').join())));
    final keyboard = ValueNotifier(0.0);
    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.iOS),
          builder: (context, child) => UiScale(
            touch: true,
            size: 13,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: _Harness(terminal: terminal, keyboard: keyboard, echoDelay: null),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      final finder = find.descendant(of: find.byType(TerminalStage), matching: find.byType(Scrollable)).first;
      final position = tester.state<ScrollableState>(finder).position;
      await tester.fling(finder, const Offset(0, 220), 1000);
      await tester.pump(const Duration(milliseconds: 16));
      final before = _sample(position);
      expect(before.scrolling, isTrue);
      expect(before.activity, 'BallisticScrollActivity');
      keyboard.value = 150;
      final during = await _frames(tester, position, 10);
      expect(during.last.pixels, lessThan(before.pixels), reason: '使用者的慣性仍向歷史方向移動');
      expect(during.last.scrolling, isTrue, reason: '尺寸修正不能中止使用者的慣性');
      keyboard.value = 0;
      await _frames(tester, position, 120);
      _stable(await _frames(tester, position, 30), reason: '慣性結束後保持穩定');
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      keyboard.dispose();
      terminal.dispose();
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('主緩衝尾部有空白列時喚醒鍵盤與 PTY 縮小，不捲入空白也不在 resize 後跳動', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // 僅寫入 32 行（游標在第 32 行），PTY 為 48 列（底部有 15 行空白列）。
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(Uint8List.fromList(utf8.encode(List.generate(32, (index) => 'msg_$index\r\n').join())));
    final keyboard = ValueNotifier(0.0);
    final key = GlobalKey<_HarnessState>();
    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.iOS),
          builder: (context, child) => UiScale(
            touch: true,
            size: 13,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: _Harness(key: key, terminal: terminal, keyboard: keyboard, echoDelay: const Duration(milliseconds: 80)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      final scrollable = tester.state<ScrollableState>(
        find.descendant(of: find.byType(TerminalStage), matching: find.byType(Scrollable)).first,
      );
      final position = scrollable.position;
      expect(position.maxScrollExtent, 0);
      expect(position.pixels, 0);

      // 鍵盤動畫多幀升起至 300：高度變化期間防抖，不向後端狂發中間列數。
      for (final height in [60.0, 140.0, 220.0, 300.0]) {
        keyboard.value = height;
        await tester.pump(const Duration(milliseconds: 16));
      }
      final beforeResize = _sample(position);
      expect(beforeResize.pixels, closeTo(beforeResize.max, 0.05));
      expect(key.currentState!.messages.where((m) => m.startsWith('fit:')).length, 1, reason: '鍵盤動畫途中不應連發 fit');

      // 等防抖（220ms）與模擬 PTY 延遲（80ms）結束後，畫面捲動範圍與位置不得因移除尾空列而跳變。
      await _frames(tester, position, 25);
      final afterResize = _sample(position);
      expect(key.currentState!.messages.where((m) => m.startsWith('fit:')).length, 2, reason: '停穩後只送出一次最終 fit');
      expect(afterResize.max, closeTo(beforeResize.max, 0.05), reason: '移除尾空列前後有效捲動範圍必須一致');
      expect(afterResize.pixels, closeTo(beforeResize.pixels, 0.05), reason: '文字不得先頂到第一行再跳回鍵盤上方');
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      keyboard.dispose();
      terminal.dispose();
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('主緩衝內容不滿半屏時喚醒鍵盤，位置全程維持 0 不捲走', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(Uint8List.fromList(utf8.encode(List.generate(10, (index) => 'short_$index\r\n').join())));
    final keyboard = ValueNotifier(0.0);
    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.iOS),
          builder: (context, child) => UiScale(
            touch: true,
            size: 13,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: _Harness(terminal: terminal, keyboard: keyboard, echoDelay: const Duration(milliseconds: 80)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      final position = tester
          .state<ScrollableState>(
            find.descendant(of: find.byType(TerminalStage), matching: find.byType(Scrollable)).first,
          )
          .position;
      keyboard.value = 300;
      final samples = await _frames(tester, position, 30);
      expect(samples.every((s) => s.pixels == 0 && s.max == 0), isTrue, reason: '少於視口高度的內容開鍵盤後不應捲動：$samples');
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      keyboard.dispose();
      terminal.dispose();
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  test('全螢幕高度縮小時暫保留底部有效列，不瞬間跳回第一行', () {
    final terminal = SessionTerminal(cols: 40, rows: 48);
    addTearDown(terminal.dispose);
    final body = [for (var i = 0; i < 48; i++) 'row_$i'].join('\r\n');
    terminal.write(Uint8List.fromList(utf8.encode('\x1b[?1049h$body')));
    expect(terminal.screen().first, 'row_0');
    expect(terminal.screen().last, 'row_47');
    terminal.resize(40, 21);
    final screen = terminal.screen();
    expect(screen.length, 21);
    expect(screen.first, 'row_27');
    expect(screen.last, 'row_47');
  });
}
