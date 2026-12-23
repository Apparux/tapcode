// 閱讀版固定使用電腦的 PTY 大小；鍵盤只改可視高度，不能把停底誤判成使用者正在閱讀歷史。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

class _Harness extends StatefulWidget {
  const _Harness({required this.terminal, required this.keyboard});

  final SessionTerminal terminal;
  final ValueNotifier<double> keyboard;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  final focus = FocusNode();

  @override
  void dispose() {
    focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<double>(
    valueListenable: widget.keyboard,
    builder: (context, keyboard, _) => Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: 390,
        height: 649.5 - keyboard,
        child: TerminalStage(
          terminal: widget.terminal,
          size: (cols: 85, rows: 54),
          fontSize: 12,
          agent: 'codex',
          mine: true,
          direct: false,
          connecting: false,
          focusNode: focus,
          onFit: (_, _) {},
          onReader: (_) {},
          onInput: (_, {typed = false}) {},
        ),
      ),
    ),
  );
}

typedef _Sample = ({double pixels, double max, double viewport, bool scrolling});

_Sample _sample(ScrollPosition position) => (
  pixels: position.pixels,
  max: position.maxScrollExtent,
  viewport: position.viewportDimension,
  scrolling: position.isScrollingNotifier.value,
);

bool _hasPhysics<T extends ScrollPhysics>(ScrollPhysics physics) =>
    physics is T || (physics.parent != null && _hasPhysics<T>(physics.parent!));

void main() {
  final fixture = jsonDecode(File('test/fixtures/codex_redraw.json').readAsStringSync()) as Map<String, dynamic>;
  final frames = (fixture['frames'] as List).cast<Map<String, dynamic>>();

  SessionTerminal terminal() {
    final value = SessionTerminal(cols: 85, rows: 54);
    for (final frame in frames.take(6)) {
      value.write(base64Decode(frame['data'] as String));
    }
    return value;
  }

  Future<ScrollPosition> mount(
    WidgetTester tester,
    SessionTerminal terminal,
    ValueNotifier<double> keyboard,
    TargetPlatform platform,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: platform),
        builder: (context, child) => UiScale(
          touch: true,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: _Harness(terminal: terminal, keyboard: keyboard),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final scrollable = tester.state<ScrollableState>(
      find.descendant(of: find.byType(TerminalStage), matching: find.byType(Scrollable)).first,
    );
    final position = scrollable.position;
    expect(
      platform == TargetPlatform.iOS
          ? _hasPhysics<BouncingScrollPhysics>(position.physics)
          : _hasPhysics<ClampingScrollPhysics>(position.physics),
      isTrue,
      reason: '停底修正仍須使用平台原本的捲動物理',
    );
    expect(position.pixels, closeTo(position.maxScrollExtent, 0.01));
    return position;
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    for (final history in [false, true]) {
      testWidgets('閱讀版 $platform ${history ? '歷史' : '底部'}：鍵盤0→300→0的當格位置穩定，完整同步重畫後延續原狀態', (tester) async {
        final term = terminal();
        final keyboard = ValueNotifier(0.0);
        try {
          final position = await mount(tester, term, keyboard, platform);
          if (history) {
            position.jumpTo(position.maxScrollExtent / 4);
            await tester.pump();
          }
          final initial = _sample(position);
          final samples = <(String, _Sample)>[];
          for (final height in [80.0, 180.0, 300.0, 180.0, 80.0, 0.0]) {
            keyboard.value = height;
            await tester.pump(const Duration(milliseconds: 16));
            samples.add(('keyboard:$height/frame', _sample(position)));
            await tester.pump(const Duration(milliseconds: 16));
            samples.add(('keyboard:$height/next', _sample(position)));
            if (height == 300) {
              // 第二次真實重畫一次提交，避免把鍵盤尺寸問題與分框同步問題混在一起。
              for (final frame in frames.skip(6)) {
                term.write(base64Decode(frame['data'] as String));
              }
              await tester.pump(const Duration(milliseconds: 128));
              await tester.pump(const Duration(milliseconds: 16));
              samples.add(('keyboard:$height/sync', _sample(position)));
            }
          }
          for (var index = 0; index < 20; index++) {
            await tester.pump(const Duration(milliseconds: 16));
            samples.add(('settled:$index', _sample(position)));
          }
          debugPrintSynchronously(
            '$platform history:$history initial:$initial '
            'keyboard:${samples.where((entry) => entry.$1.startsWith('keyboard:300'))} settled:${samples.last}',
          );
          expect(
            samples.every((entry) {
              final sample = entry.$2;
              return !sample.scrolling && (sample.pixels - (history ? initial.pixels : sample.max)).abs() < 0.05;
            }),
            isTrue,
            reason: '鍵盤尺寸變更必須當格維持停底或歷史位置，不能依賴後續輸出：$samples',
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          term.dispose();
          keyboard.dispose();
        }
      });
    }

    testWidgets('閱讀版 $platform：手指正在底部拖曳時，鍵盤尺寸更正不強制跟底', (tester) async {
      final term = terminal();
      final keyboard = ValueNotifier(0.0);
      try {
        final position = await mount(tester, term, keyboard, platform);
        final gesture = await tester.startGesture(tester.getCenter(find.byType(TerminalStage)));
        await gesture.moveBy(const Offset(0, 20));
        await tester.pump();
        expect(position.isScrollingNotifier.value, isTrue);
        final before = _sample(position);
        keyboard.value = 300;
        await tester.pump(const Duration(milliseconds: 16));
        final after = _sample(position);
        expect(after.pixels, closeTo(before.pixels, 0.05));
        expect(after.max - after.pixels, greaterThan(250));
        await gesture.up();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        term.dispose();
        keyboard.dispose();
      }
    });

    testWidgets('閱讀版 $platform：內容新增變長時在同一次排版直接停底，不先閃第一行再跳下', (tester) async {
      final term = terminal();
      final keyboard = ValueNotifier(0.0);
      try {
        final position = await mount(tester, term, keyboard, platform);
        keyboard.value = 260;
        await tester.pump(const Duration(milliseconds: 16));
        final before = _sample(position);
        expect(before.pixels, closeTo(before.max, 0.05));
        // 寫入大量新行（超過 120ms 節流視窗），重排當格即應貼齊新底部。
        term.write(utf8.encode(List.generate(30, (i) => 'extra_line_$i\r\n').join()));
        await tester.pump(const Duration(milliseconds: 130));
        final immediate = _sample(position);
        expect(immediate.max, greaterThan(before.max));
        expect(immediate.pixels, closeTo(immediate.max, 0.05), reason: '重排當格即應停底，不應等待下一幀：$immediate');
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        term.dispose();
        keyboard.dispose();
      }
    });
  }
}
