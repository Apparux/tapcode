// 真實 Codex 輸出的兩次同步重畫：保留 ANSI 與傳輸分框，私人文字以等寬字元遮蔽。
// 閱讀版每 120ms 重排；交易內的清屏與半成品不能讓已顯示的內容、捲動位置改變。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

const _boundary = ValueKey('codex-redraw-shot');

typedef _Snapshot = ({String text, double pixels, double maximum, double viewport, double? lastTop});

_Snapshot _snapshot(WidgetTester tester) {
  final stage = find.byType(TerminalStage);
  final scrollableFinder = find.descendant(of: stage, matching: find.byType(Scrollable)).first;
  final scrollable = tester.state<ScrollableState>(scrollableFinder);
  final position = scrollable.position;
  final texts = find.descendant(of: scrollableFinder, matching: find.byWidgetPredicate((widget) => widget is RichText));
  final text = tester.widgetList<RichText>(texts).map((widget) => widget.text.toPlainText()).join('\n');
  return (
    text: text,
    pixels: position.pixels,
    maximum: position.maxScrollExtent,
    viewport: position.viewportDimension,
    lastTop: texts.evaluate().isEmpty ? null : tester.getTopLeft(texts.last).dy,
  );
}

String _metrics(_Snapshot sample) =>
    'text:${sample.text.length} pixels:${sample.pixels} maximum:${sample.maximum} viewport:${sample.viewport} lastTop:${sample.lastTop}';

Future<void> _capture(WidgetTester tester, String name) async {
  final directory = Platform.environment['TAP_CODE_REDRAW_SHOTS'];
  if (directory == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(_boundary));
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    await Directory(directory).create(recursive: true);
    await File('$directory/$name.png').writeAsBytes(data!.buffer.asUint8List());
  });
}

void main() {
  final fixture = jsonDecode(File('test/fixtures/codex_redraw.json').readAsStringSync()) as Map<String, dynamic>;
  final cols = fixture['cols'] as int;
  final rows = fixture['rows'] as int;
  final frames = (fixture['frames'] as List).cast<Map<String, dynamic>>();

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    for (final brightness in Brightness.values) {
      testWidgets('Codex 真實分框重畫 $platform ${brightness.name}：閱讀版在同步更新完成前保留完整畫面與停底位置', (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final terminal = SessionTerminal(cols: cols, rows: rows);
        final focus = FocusNode();
        final readers = <bool>[];
        // 68519–68523 是第一次完整重畫；68524 是畫面外的游標查詢。
        for (final frame in frames.take(6)) {
          terminal.write(base64Decode(frame['data'] as String));
        }
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: platform),
            builder: (context, child) => UiScale(
              touch: true,
              child: TapThemeScope(brightness: brightness, child: child!),
            ),
            home: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 390,
                height: 500,
                child: RepaintBoundary(
                  key: _boundary,
                  child: TerminalStage(
                    terminal: terminal,
                    size: (cols: cols, rows: rows),
                    fontSize: 12,
                    agent: 'codex',
                    mine: true,
                    direct: false,
                    connecting: false,
                    focusNode: focus,
                    onFit: (_, _) {},
                    onReader: readers.add,
                    onInput: (_, {typed = false}) {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        final before = _snapshot(tester);
        final screen = terminal.screen().join('\n');
        expect(before.maximum, greaterThan(0));
        expect(before.pixels, closeTo(before.maximum, 0.01));
        expect(readers, [true]);
        final name = '${platform.name}_${brightness.name}';
        await _capture(tester, '${name}_before');

        final samples = <(int, _Snapshot, bool)>[];
        // 真實交易拆成開始＋清屏、隱藏游標、內容前段、內容末段＋結束。
        // 每框留足閱讀版重排時間，以驗證中間態即使遇到畫格也不能外露。
        for (final frame in frames.skip(6).take(3)) {
          terminal.write(base64Decode(frame['data'] as String));
          await tester.pump(const Duration(milliseconds: 128));
          await tester.pump(const Duration(milliseconds: 16));
          samples.add((frame['sequence'] as int, _snapshot(tester), terminal.screen().join('\n') == screen));
        }
        final details = [
          'before ${_metrics(before)}',
          for (final (sequence, sample, sameScreen) in samples) '$sequence ${_metrics(sample)} sameScreen:$sameScreen',
        ].join('\n');
        await _capture(tester, '${name}_during');

        terminal.write(base64Decode(frames[9]['data'] as String));
        await tester.pump(const Duration(milliseconds: 128));
        final completed = _snapshot(tester);
        await tester.pump(const Duration(milliseconds: 16));
        final after = _snapshot(tester);
        await _capture(tester, '${name}_after');
        expect(after.text, isNot(before.text));
        expect(terminal.screen().join('\n'), isNot(screen));
        expect(after.maximum, greaterThan(0));
        expect(after.pixels, closeTo(after.maximum, 0.01));
        expect(
          samples.every((entry) {
            final (_, sample, sameScreen) = entry;
            return sameScreen &&
                sample.text == before.text &&
                sample.lastTop == before.lastTop &&
                (sample.pixels - before.pixels).abs() < 0.01 &&
                (sample.maximum - before.maximum).abs() < 0.01;
          }),
          isTrue,
          reason: details,
        );
        expect(after.lastTop, closeTo(completed.lastTop!, 0.01), reason: '完成框後不得隔一畫格再移動相同內容');

        await tester.pumpWidget(const SizedBox());
        terminal.dispose();
        focus.dispose();
      });
    }
  }
}
