// 手機上在終端網格裡選字、拷貝與貼上（pages/session/terminal_touch.dart）：長按選詞（路徑、折行的網址、中文
// 整段）、按著拖動以詞延伸、拖把手以格調整、選單的「复制」「粘贴」「复制输出」、「粘贴」照括號粘貼的規矩送、點終端只收起
// 不叫出鍵盤、點外面收起、直向捲動不選字且捲動時選單收起；閱讀版的選單也有「粘贴」「复制输出」。剪貼簿是平台通道上
// 假的那一份，不碰真的剪貼簿。手機 402 寬、Inconsolata 12px：一格 6×13（terminal_fit.dart 的 cellSizeOf）。
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/terminal_fit.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/theme/theme.dart';

import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone;
import 'terminal_mobile_motion_test.dart' show position;
import 'terminal_view_test.dart' show bytes, stage;

final _cell = cellSizeOf(12, 1.1, 3);

/// 選單的字照語系（App 是 zh-SG）：測試也照 App 給語系，「复制」「粘贴」才是中文。
Widget _host(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  locale: const Locale('zh', 'SG'),
  supportedLocales: const [Locale('zh', 'SG')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: ThemeData(fontFamily: testSans),
  home: TapThemeScope(brightness: Brightness.light, child: child),
);

/// 假的剪貼簿：記下放進去的字，讀出 [text]。
class _Clipboard {
  final copied = <String>[];
  String? text;
}

_Clipboard _clipboard(WidgetTester tester, {String? text}) {
  final clipboard = _Clipboard()..text = text;
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    switch (call.method) {
      case 'Clipboard.setData':
        clipboard.copied.add((call.arguments as Map)['text'] as String);
      case 'Clipboard.hasStrings':
        return {'value': clipboard.text != null};
      case 'Clipboard.getData':
        return clipboard.text == null ? null : {'text': clipboard.text};
    }
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return clipboard;
}

Rect _grid(WidgetTester tester) =>
    tester.getRect(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_TerminalGrid'));

/// 第 [row] 列（畫面上看得到的第幾列）第 [column] 格的中間。
Offset _at(WidgetTester tester, int column, int row) =>
    _grid(tester).topLeft + Offset((column + .5) * _cell.width, (row + .5) * _cell.height);

/// 長按（600 毫秒），按著依序移到 [moves]，再放開。
Future<void> _longPress(WidgetTester tester, Offset at, {List<Offset> moves = const []}) async {
  final gesture = await tester.startGesture(at);
  await tester.pump(const Duration(milliseconds: 600));
  for (final move in moves) {
    await gesture.moveTo(move);
    await tester.pump();
  }
  await gesture.up();
  await tester.pump();
  // 剪貼簿有沒有字是非同步問的。
  await tester.pump();
}

/// 選取兩端的把手（iOS 樣子的那一種）。
final _handles = find.byWidgetPredicate(
  (widget) => widget is CustomPaint && widget.painter.runtimeType.toString().contains('SelectionHandle'),
);

/// 拖動把手（超過拖動的門檻，分幾段移動）。
Future<void> _dragHandle(WidgetTester tester, Finder handle, Offset by) async {
  final start = tester.getCenter(handle);
  final gesture = await tester.startGesture(start);
  for (var step = 1; step <= 6; step++) {
    await gesture.moveTo(start + by * (step / 6));
    await tester.pump();
  }
  await gesture.up();
  await tester.pump();
  await tester.pump();
}

void main() {
  testWidgets('長按選起手指下的路徑，放開後兩端有把手、浮出「复制」「粘贴」「复制输出」；复制放進剪貼簿、閃「已复制」並收起', (tester) async {
    await phone(tester);
    final clipboard = _clipboard(tester, text: 'echo pasted');
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(bytes('${'\r\n' * 10}\$ ls /srv/web-app/src\r\nfoo bar\r\n'));
    var outputs = 0;
    await tester.pumpWidget(_host(stage(terminal: terminal, onCopyOutput: () => outputs++)));
    await tester.pump();
    expect(_handles, findsNothing);
    await _longPress(tester, _at(tester, 8, 10));
    expect(_handles, findsNWidgets(2));
    expect(find.text('复制'), findsOneWidget);
    expect(find.text('粘贴'), findsOneWidget);
    expect(find.text('复制输出'), findsOneWidget);
    // 選單在選取的上方（手指附近），不是從底部彈出。
    final menu = tester.getRect(find.text('复制'));
    expect(menu.bottom, lessThan(_at(tester, 8, 10).dy));
    expect(menu.bottom, greaterThan(_at(tester, 8, 10).dy - 80));
    await tester.tap(find.text('复制'));
    await tester.pump();
    expect(clipboard.copied, ['/srv/web-app/src']);
    expect(find.text('已复制'), findsOneWidget);
    expect(_handles, findsNothing);
    expect(find.text('复制'), findsNothing);
    expect(outputs, 0);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('按著拖動以詞延伸；拖把手以格調整；折行的網址、中文路徑整段選起來', (tester) async {
    await phone(tester);
    final clipboard = _clipboard(tester);
    final url = 'https://example.com/${'a' * 50}';
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(bytes('alpha beta gamma delta epsilon\r\nsee $url end\r\n中文路径/资料 ok\r\n'));
    await tester.pumpWidget(_host(stage(terminal: terminal, onCopyOutput: () {})));
    await tester.pump();
    Future<String> copy() async {
      await tester.tap(find.text('复制'));
      await tester.pump();
      return clipboard.copied.removeLast();
    }

    // 「alpha」按著拖到「beta」：以詞為單位延伸。
    await _longPress(tester, _at(tester, 2, 0), moves: [_at(tester, 5, 0), _at(tester, 7, 0)]);
    expect(_handles, findsNWidgets(2));
    // 右邊的把手往右拖 8 格：以格調整，停在「delta」的 d 後面。
    await _dragHandle(tester, _handles.last, Offset(8 * _cell.width, 0));
    expect(find.text('复制'), findsOneWidget);
    expect(await copy(), 'alpha beta gamma d');
    // 折到下一列的網址整段選起來（拷貝時不插入換行）。
    await _longPress(tester, _at(tester, 10, 1));
    expect(await copy(), url);
    // 中文與斜線一起是一個詞；寬字的第二格也算在裡面。
    await _longPress(tester, _at(tester, 3, 3));
    expect(await copy(), '中文路径/资料');
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('「粘贴」照括號粘貼的規矩送進終端、換行換成回車，不叫出鍵盤；長按空白處只有「粘贴」「复制输出」；別台拿著輸入權時沒有「粘贴」', (tester) async {
    await phone(tester);
    _clipboard(tester, text: 'git status\nls -la');
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes('\$ \x1b[?2004h'));
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final sent = <String>[];
    Future<void> mount({required bool mine}) async {
      await tester.pumpWidget(
        _host(
          stage(
            terminal: terminal,
            focus: focus,
            mine: mine,
            onCopyOutput: () {},
            onInput: (data, {typed = false}) => sent.add(data),
          ),
        ),
      );
      await tester.pump();
    }

    await mount(mine: true);
    await _longPress(tester, _at(tester, 30, 10));
    expect(_handles, findsNothing);
    expect(find.text('复制'), findsNothing);
    expect(find.text('复制输出'), findsOneWidget);
    await tester.tap(find.text('粘贴'));
    await tester.pump();
    expect(sent, ['\x1b[200~git status\rls -la\x1b[201~']);
    expect(focus.hasFocus, isFalse);
    expect(find.text('粘贴'), findsNothing);
    // CLI 沒開括號粘貼：照原樣送（換行照樣換成回車）。
    terminal.write(bytes('\x1b[?2004l'));
    await _longPress(tester, _at(tester, 30, 10));
    await tester.tap(find.text('粘贴'));
    await tester.pump();
    expect(sent.last, 'git status\rls -la');
    sent.clear();
    await mount(mine: false);
    await _longPress(tester, _at(tester, 30, 10));
    expect(find.text('复制输出'), findsOneWidget);
    expect(find.text('粘贴'), findsNothing);
    expect(sent, isEmpty);
  });

  testWidgets('有選取時點終端只收起、不叫出鍵盤，再點才叫出（直接鍵入）；點終端外面也收起', (tester) async {
    await phone(tester);
    _clipboard(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes('\$ make test\r\n'));
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(_host(stage(terminal: terminal, focus: focus, direct: true, onCopyOutput: () {})));
    await tester.pump();
    await _longPress(tester, _at(tester, 3, 0));
    expect(_handles, findsNWidgets(2));
    expect(focus.hasFocus, isFalse);
    await tester.tapAt(_at(tester, 20, 5));
    await tester.pump();
    expect(_handles, findsNothing);
    expect(find.text('复制'), findsNothing);
    expect(focus.hasFocus, isFalse);
    await tester.tapAt(_at(tester, 20, 5));
    await tester.pump();
    expect(focus.hasFocus, isTrue);
    // 鍵盤打開時長按選字：焦點留在終端（鍵盤不收起）；點終端外面收起選取。
    await _longPress(tester, _at(tester, 3, 0));
    expect(_handles, findsNWidgets(2));
    expect(focus.hasFocus, isTrue);
    await tester.tapAt(const Offset(200, 800));
    await tester.pump();
    expect(_handles, findsNothing);
    expect(find.text('复制'), findsNothing);
  });

  testWidgets('直向拖動照常捲動、不選字；捲動時選單收起，停下再出現', (tester) async {
    await phone(tester);
    _clipboard(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48)
      ..write(bytes(List.generate(200, (index) => 'line $index alpha beta\r\n').join()));
    await tester.pumpWidget(_host(stage(terminal: terminal, onCopyOutput: () {})));
    await tester.pumpAndSettle();
    final scroll = position(tester);
    expect(scroll.pixels, closeTo(scroll.maxScrollExtent, 1));
    // 快速上下拖：捲動，沒有選字、沒有選單。
    await tester.dragFrom(_at(tester, 20, 20), const Offset(0, 200));
    await tester.pumpAndSettle();
    expect(scroll.pixels, lessThan(scroll.maxScrollExtent - 150));
    expect(_handles, findsNothing);
    expect(find.text('复制输出'), findsNothing);
    // 選了字再捲動：拖動中選單收起，停下後再出現；選取跟著字走。
    await _longPress(tester, _at(tester, 12, 20));
    expect(find.text('复制'), findsOneWidget);
    final before = tester.getCenter(_handles.first);
    final drag = await tester.startGesture(_at(tester, 30, 30));
    for (var step = 1; step <= 5; step++) {
      await drag.moveTo(_at(tester, 30, 30) + Offset(0, step * 10.0));
      await tester.pump();
    }
    expect(find.text('复制'), findsNothing);
    await drag.up();
    await tester.pumpAndSettle();
    expect(find.text('复制'), findsOneWidget);
    expect(tester.getCenter(_handles.first).dy, greaterThan(before.dy + 20));
  });

  testWidgets('閱讀版：觸控選字的選單另有「粘贴」「复制输出」', (tester) async {
    await phone(tester);
    _clipboard(tester, text: 'pwd');
    final terminal = SessionTerminal(cols: 120, rows: 40)..write(bytes('\$ echo reader-mode\r\n'));
    final sent = <String>[];
    var outputs = 0;
    await tester.pumpWidget(
      _host(
        stage(
          terminal: terminal,
          size: (cols: 120, rows: 40),
          onCopyOutput: () => outputs++,
          onInput: (data, {typed = false}) => sent.add(data),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(SelectionArea), findsOneWidget);
    await tester.longPress(find.textContaining('reader-mode', findRichText: true));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('复制'), findsOneWidget);
    await tester.tap(find.text('粘贴'));
    await tester.pump();
    expect(sent, ['pwd']);
    await tester.longPress(find.textContaining('reader-mode', findRichText: true));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('复制输出'));
    await tester.pump();
    expect(outputs, 1);
  });

  testWidgets('跨列選取中間列維持整列反白，拖把手到行尾空白時反白右緣與把手一致；觸控版面外接滑鼠仍可拖動捲動', (tester) async {
    await phone(tester);
    _clipboard(tester);
    final stageKey = GlobalKey<TerminalStageState>();
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes('first row\r\nmid\r\nlast row\r\n'));
    addTearDown(terminal.dispose);
    await tester.pumpWidget(_host(stage(key: stageKey, terminal: terminal, onCopyOutput: () {})));
    await tester.pumpAndSettle();

    final grid = _grid(tester);
    // 長按第 0 列的 'first' 並拖到第 2 列的 'last'（0..4）：選取橫跨 3 列。
    await _longPress(tester, _at(tester, 2, 0), moves: [_at(tester, 2, 2)]);
    expect(_handles, findsNWidgets(2));
    var rects = stageKey.currentState!.debugSelectionRects();
    expect(rects, hasLength(3));
    // 中間列（'mid' 只有 3 字元）在觸控選字下維持整列 62 欄反白。
    expect(rects[1].width, closeTo(62 * _cell.width, 1.0));

    // 將右把手往右拖 12 格進入 'last row' 右側的行尾空白處（停在第 16 欄）：反白右緣隨把手同步延伸，不停在文字尾端脫節。
    await _dragHandle(tester, _handles.last, Offset(12 * _cell.width, 0));
    rects = stageKey.currentState!.debugSelectionRects();
    expect(rects.last.right, closeTo(grid.left + (4 + 12) * _cell.width, 1.5));

    // 點一下收起選取後，寫入多列歷史並驗證在觸控版面（如平板外接滑鼠）用滑鼠拖動網格仍可翻閱歷史。
    await tester.tapAt(_at(tester, 20, 10));
    await tester.pump();
    terminal.write(bytes(List.generate(120, (i) => 'history $i\r\n').join()));
    await tester.pumpAndSettle();
    final scroll = position(tester);
    final bottom = scroll.pixels;
    expect(bottom, greaterThan(200));
    final mouseDrag = await tester.startGesture(_at(tester, 20, 10), kind: PointerDeviceKind.mouse);
    for (var step = 1; step <= 6; step++) {
      await mouseDrag.moveTo(_at(tester, 20, 10) + Offset(0, step * 25.0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await mouseDrag.up();
    await mouseDrag.removePointer();
    await tester.pumpAndSettle();
    expect(scroll.pixels, lessThan(bottom - 80));
  });
}
