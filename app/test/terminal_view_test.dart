// 終端畫面（pages/session/terminal_view.dart）：照網頁端 shell 情境量到的大小（手機 402 寬，`.stage` 649.5 高：
// `.terminal` 378×633.5，塞得下 62×48，一格 6×13）、閱讀版（另一台用 120 列在看）、回到最新输出、長按、直接鍵入
// （鍵盤打的字、組字、退格、送出鍵、實體鍵盤）、游標什麼時候畫、框線與方塊自己畫（1 倍、3 倍都是對齊像素的實線）、閱讀版的
// 分隔線照網頁端的寬度排。截圖跟網頁端的參考圖（app/tool/spec/measure.mjs shell）比，1 倍畫（跟 Flutter 網頁版、網頁端的
// 參考圖同一個像素密度）；真的 Claude Code 全螢幕畫面用 test/fixtures/claude_fullscreen.raw。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show phone, wrap;
import 'pages_fakes.dart' show phone1x;

const shot = ValueKey('terminal-shot');

Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// 量測用的內容（跟網頁端預覽的 demo.sh 一樣）：60 列捲回、樣式、16 色與 256 色、真彩色、中文、框線、方塊與符號。
String demo() {
  final out = StringBuffer();
  for (var index = 1; index <= 60; index++) {
    out.write('line $index: the quick brown fox jumps over the lazy dog\r\n');
  }
  out.write(
    '\x1b[1mbold\x1b[0m \x1b[2mdim\x1b[0m \x1b[3mitalic\x1b[0m \x1b[4munderline\x1b[0m \x1b[7minverse\x1b[0m '
    '\x1b[9mstrike\x1b[0m\r\n',
  );
  for (final group in [
    [for (var c = 30; c <= 37; c++) '\x1b[${c}mc$c\x1b[0m'],
    [for (var c = 90; c <= 97; c++) '\x1b[${c}mc$c\x1b[0m'],
    [for (var c = 40; c <= 47; c++) '\x1b[${c}mb$c\x1b[0m'],
    [for (var c = 1; c <= 7; c++) '\x1b[1;3${c}mB3$c\x1b[0m'],
  ]) {
    out.write('${group.join(' ')} \r\n');
  }
  out
    ..write('\x1b[38;5;208m256色208\x1b[0m \x1b[38;2;255;105;180m真彩色粉\x1b[0m \x1b[48;5;24m 底色24 \x1b[0m\r\n')
    ..write('中文寬字：你好，世界！终端里的汉字对齐测试。ABC\r\n')
    ..write('╭──────────────╮\r\n│ 框线 box     │\r\n╰──────────────╯\r\n')
    ..write('█▀▄ ░▒▓ ● ✔ → …\r\n')
    ..write('\x1b[38;2;153;153;153m> \x1b[0m\x1b[1mPrompt line\x1b[0m\r\n')
    ..write('root@host:/srv/web-app# ');
  return out.toString();
}

/// 網頁端手機的 `.stage`：402 寬、649.5 高（頂欄 44 之下、輸入區之上）。
Widget stage({
  required SessionTerminal terminal,
  ({int cols, int rows})? size = (cols: 62, rows: 48),
  FocusNode? focus,
  bool mine = true,
  bool direct = false,
  bool connecting = false,
  int fontSize = 12,
  String agent = 'shell',
  void Function(int cols, int rows)? onFit,
  ValueChanged<bool>? onReader,
  void Function(String data, {bool typed})? onInput,
  VoidCallback? onCopyOutput,
  VoidCallback? onDirect,
  GlobalKey<TerminalStageState>? key,
}) => Align(
  alignment: Alignment.topLeft,
  child: RepaintBoundary(
    key: shot,
    child: SizedBox(
      width: 402,
      height: 649.5,
      child: TerminalStage(
        key: key,
        terminal: terminal,
        size: size,
        fontSize: fontSize,
        agent: agent,
        mine: mine,
        direct: direct,
        connecting: connecting,
        focusNode: focus ?? FocusNode(),
        onFit: onFit ?? (_, _) {},
        onReader: onReader ?? (_) {},
        onInput: onInput ?? (data, {typed = false}) {},
        onCopyOutput: onCopyOutput,
        onDirect: onDirect,
        onPinch: (_) {},
      ),
    ),
  ),
);

/// 終端那一塊截成 [ratio] 倍的圖，讀某一點（裝置像素）的顏色。
Future<Color Function(int x, int y)> capture(WidgetTester tester, double ratio) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(shot));
  final (width, data) = (await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: ratio);
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final width = image.width;
    image.dispose();
    return (width, data!);
  }))!;
  return (x, y) {
    final offset = (y * width + x) * 4;
    return Color.fromARGB(
      data.getUint8(offset + 3),
      data.getUint8(offset),
      data.getUint8(offset + 1),
      data.getUint8(offset + 2),
    );
  };
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('終端畫面（${brightness.name}）：捲回停在最下面、顏色、中文、框線，網格 62×48', (tester) async {
      await phone1x(tester);
      final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes(demo()));
      final fits = <(int, int)>[];
      await tester.pumpWidget(
        wrap(stage(agent: 'claude', terminal: terminal, onFit: (cols, rows) => fits.add((cols, rows))), brightness),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(fits, [(62, 48)]);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/terminal_${brightness.name}.png'));
    });
  }

  testWidgets('字型換了（Flutter 網頁版向後端要的後備字型到了）：快取的段落丟掉重排，「❯」「⏸」不會一直空白', (tester) async {
    await phone(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes('❯ 修好登录页\r\n⏸ plan mode on\r\n'));
    await tester.pumpWidget(wrap(stage(terminal: terminal), Brightness.light));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final built = debugTerminalParagraphs;
    expect(built, greaterThan(0));
    // 引擎說字型換了（網頁版的後備字型下載好、登記了）：下一格丟掉快取，看得到的每一段重排。
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/system',
      SystemChannels.system.codec.encodeMessage(const <String, dynamic>{'type': 'fontsChange'}),
      (_) {},
    );
    await tester.pump();
    await tester.pump();
    expect(debugTerminalParagraphs, greaterThan(built));
  });

  testWidgets('真的 Claude Code 全螢幕畫面（62×48）：框線、256 色、中文寬字、反白的游標', (tester) async {
    await phone1x(tester);
    final raw = File('test/fixtures/claude_fullscreen.raw').readAsBytesSync();
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(Uint8List.fromList(raw));
    await tester.pumpWidget(wrap(stage(terminal: terminal, agent: 'claude'), Brightness.dark));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await expectLater(find.byKey(shot), matchesGoldenFile('goldens/terminal_claude.png'));
  });

  testWidgets('閱讀版：另一台用 120 列在看，照本機寬度重新換行，上方說明', (tester) async {
    await phone1x(tester);
    final terminal = SessionTerminal(cols: 120, rows: 40)..write(bytes(demo()));
    final readers = <bool>[];
    await tester.pumpWidget(
      wrap(stage(terminal: terminal, size: (cols: 120, rows: 40), onReader: readers.add), Brightness.light),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(readers, [true]);
    expect(find.text('电脑正在用 120 列全宽终端，这里按本机宽度重新换行显示'), findsOneWidget);
    expect(find.textContaining('中文寬字：你好', findRichText: true), findsOneWidget);
    await expectLater(find.byKey(shot), matchesGoldenFile('goldens/terminal_reader_light.png'));
    // 說明停約 4 秒後淡出（6 秒的動畫）。
    await tester.pump(const Duration(seconds: 7));
    final fade = tester.widget<FadeTransition>(
      find.ancestor(of: find.textContaining('电脑正在用'), matching: find.byType(FadeTransition)).first,
    );
    expect(fade.opacity.value, 0);
  });

  testWidgets('手機的閱讀版：長按選一個詞，拷貝得到那個詞（選取直接登記在接換行的那一層）', (tester) async {
    await phone(tester);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    final terminal = SessionTerminal(cols: 120, rows: 40)..write(bytes(demo()));
    await tester.pumpWidget(wrap(stage(terminal: terminal, size: (cols: 120, rows: 40)), Brightness.light));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final line = tester.getRect(find.textContaining('line 59: the', findRichText: true));
    await tester.longPressAt(Offset(line.left + 3, line.center.dy));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(copied, 'line');
  });

  testWidgets('電腦的閱讀版：滑鼠拖選字，⌘C（Mac 以外 Ctrl+C，不送出 ^C）拷貝，列與列之間接上換行；打的字照樣送進終端；只按一下算點了終端', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    final terminal = SessionTerminal(cols: 120, rows: 40)..write(bytes(demo()));
    final focus = FocusNode();
    final elsewhere = FocusNode();
    var direct = 0;
    final sent = <String>[];
    await tester.pumpWidget(
      wrap(
        UiScale(
          touch: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Focus(focusNode: elsewhere, child: const SizedBox(width: 10, height: 10)),
              stage(
                terminal: terminal,
                size: (cols: 120, rows: 40),
                focus: focus,
                direct: true,
                onDirect: () => direct++,
                onInput: (data, {typed = false}) => sent.add(data),
              ),
            ],
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('电脑正在用 120 列全宽终端，这里按本机宽度重新换行显示'), findsOneWidget);
    elsewhere.requestFocus();
    await tester.pump();
    // 從第 59 行的開頭拖到第 60 行的最後。
    final first = tester.getRect(find.textContaining('line 59: the', findRichText: true));
    final second = tester.getRect(find.textContaining('line 60: the', findRichText: true));
    // 像真的滑鼠一樣一段一段移過去（每一段畫一格）。
    final drag = await tester.startGesture(Offset(first.left + 1, first.center.dy), kind: PointerDeviceKind.mouse);
    await tester.pump();
    for (final to in [
      Offset(first.left + 40, first.center.dy),
      Offset(first.center.dx, second.top + 2),
      Offset(second.right - 1, second.center.dy),
    ]) {
      await drag.moveTo(to);
      await tester.pump();
    }
    await drag.up();
    await drag.removePointer();
    await tester.pump();
    // 拖動不算點了終端：焦點在選字那一層（在終端裡面，終端還算有焦點），沒有另外切到直接鍵入。
    expect(direct, 0);
    expect(focus.hasPrimaryFocus, isFalse);
    expect(focus.hasFocus, isTrue);
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    final modifier = mac ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(modifier);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(modifier);
    await tester.pump();
    expect(sent, isEmpty);
    expect(copied, startsWith('line 59: the quick brown fox'));
    expect(copied, contains('dog\nline 60: the quick brown fox'));
    // 只按一下（沒拖動）：跟點終端一樣，直接鍵入、焦點放回終端。
    await tester.tapAt(Offset(second.left + 20, second.center.dy), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(direct, 1);
    expect(focus.hasPrimaryFocus, isTrue);
    // 回到終端之後 Ctrl+C 照舊送 ^C。
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(sent, ['\x03']);
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS, TargetPlatform.linux}));

  testWidgets('游標照 xterm.js：一般的 shell 輸出、沒拿到過焦點時不畫；直接鍵入拿到焦點是一條線，焦點離開之後是空心的一格', (tester) async {
    await phone1x(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes('root@host:/srv/web-app# '));
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final cursor = TapColors.light.termCursor;
    await tester.pumpWidget(wrap(stage(terminal: terminal, focus: focus), Brightness.light));
    await tester.pump();
    RenderObject grid() => tester.allRenderObjects.firstWhere((item) => '${item.runtimeType}' == '_RenderTerminalGrid');
    expect(terminal.cursorShown, isFalse);
    expect(grid(), isNot(paints..rect(color: cursor)), reason: '網頁端看一般的 shell 時沒有游標');
    // 直接鍵入、焦點進終端：一條線（一閃一閃，剛拿到焦點時亮著）。
    await tester.pumpWidget(wrap(stage(terminal: terminal, focus: focus, direct: true), Brightness.light));
    focus.requestFocus();
    // 焦點換了的那一格通知終端與畫面，下一格才照新的樣子畫。
    await tester.pump();
    await tester.pump();
    expect(terminal.cursorShown, isTrue);
    expect(grid(), paints..rect(rect: const Rect.fromLTWH(24 * 6, 0, 1, 13), color: cursor));
    // 焦點離開：空心的一格（xterm.js 的 cursorInactiveStyle outline）。
    focus.unfocus();
    await tester.pump();
    await tester.pump();
    expect(grid(), paints..rect(color: cursor, style: PaintingStyle.stroke));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('「直接键入」在同一次點擊裡切換、要焦點（焦點比 enabled 早到）：照樣畫出一條線，不必先按一個鍵', (tester) async {
    // 會話畫面按「直接键入」時同時切換與請求焦點，避免焦點通知早到而尚未允許輸入導致游標不出現。
    await phone1x(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes('root@host:/srv/web-app# '));
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final cursor = TapColors.light.termCursor;
    await tester.pumpWidget(wrap(stage(terminal: terminal, focus: focus), Brightness.light));
    await tester.pump();
    RenderObject grid() => tester.allRenderObjects.firstWhere((item) => '${item.runtimeType}' == '_RenderTerminalGrid');
    focus.requestFocus();
    await tester.pumpWidget(wrap(stage(terminal: terminal, focus: focus, direct: true), Brightness.light));
    await tester.pump();
    await tester.pump();
    expect(terminal.cursorShown, isTrue);
    expect(grid(), paints..rect(rect: const Rect.fromLTWH(24 * 6, 0, 1, 13), color: cursor));
    await tester.pumpWidget(const SizedBox());
  });

  group('框線與方塊自己畫（網頁端 xterm.js 的 customGlyphs）', () {
    const box =
        '╭────────────────────╮\r\n│                    │\r\n╰────────────────────╯\r\n━━━━━━━━━━══════════\r\n░░▒▒▓▓\r\n';
    for (final ratio in [1.0, 3.0]) {
      testWidgets('${ratio.toInt()} 倍：「─」是一條對齊像素的實線（1 個 CSS 像素），格與格之間沒有接縫；「│」上下接得上；「━」3 個像素', (tester) async {
        tester.view.physicalSize = Size(402 * ratio, 874 * ratio);
        tester.view.devicePixelRatio = ratio;
        addTearDown(tester.view.reset);
        final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes(box));
        await tester.pumpWidget(wrap(stage(terminal: terminal), Brightness.light));
        await tester.pump();
        final at = await capture(tester, ratio);
        final line = TapColors.light.termFg;
        final background = TapColors.light.termBg;
        final r = ratio.toInt();
        // 線心在 [center]（邏輯像素）、寬 [width] 個裝置像素的線從第幾個裝置像素開始（照線寬對齊，跟 xterm.js 一樣）。
        int start(double center, int width) => (center * ratio - width / 2).round();
        // 網格從 (15, 13) 開始（`.stage` 6、框 1、卡片內距 8 與 6），一格 6×13。
        // 第一列的「─」：線心在 13 + 6.5，從第 1 格的左緣（21）到第 20 格的右緣（141）一整段同一個顏色。
        final dash = start(19.5, r);
        for (var x = 21 * r; x < 141 * r; x++) {
          for (var y = dash; y < dash + r; y++) {
            expect(at(x, y), line, reason: '「─」($x, $y)');
          }
          expect(at(x, dash - 1), background, reason: '「─」上面一列 ($x)');
          expect(at(x, dash + r), background, reason: '「─」下面一列 ($x)');
        }
        // 第二列的「│」：線心在 15 + 3，上下整格都是線，接到上一列「╭」的直段。
        final bar = start(18, r);
        for (var y = 26 * r; y < 39 * r; y++) {
          for (var x = bar; x < bar + r; x++) {
            expect(at(x, y), line, reason: '「│」($x, $y)');
          }
          expect(at(bar - 1, y), background, reason: '「│」左邊 ($y)');
          expect(at(bar + r, y), background, reason: '「│」右邊 ($y)');
        }
        expect(at(bar, 25 * r), line, reason: '「╭」的直段接到下一列的「│」');
        // 第五列的陰影：照 xterm.js 的點陣，一點一個裝置像素；任何 4×4 個裝置像素裡亮 2、4、12 個（░▒▓）。
        for (final (col, lit) in [(0, 2), (2, 4), (4, 12)]) {
          final x0 = (15 + col * 6) * r + 1;
          final y0 = 65 * r + 2;
          var count = 0;
          for (var y = y0; y < y0 + 4; y++) {
            for (var x = x0; x < x0 + 4; x++) {
              if (at(x, y) == line) count++;
            }
          }
          expect(count, lit, reason: '第 $col 格的陰影');
        }
        // 第四列的「━」：3 個 CSS 像素，線心在 13 + 39 + 6.5。
        final heavy = start(58.5, 3 * r);
        for (var x = 15 * r; x < 75 * r; x++) {
          for (var y = heavy; y < heavy + 3 * r; y++) {
            expect(at(x, y), line, reason: '「━」($x, $y)');
          }
          expect(at(x, heavy - 1), background);
          expect(at(x, heavy + 3 * r), background);
        }
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('一整段的「─」併成一個長方形畫；框線、方塊每一個都畫得出來（不是照字型）', (tester) async {
      await phone1x(tester);
      final all = StringBuffer();
      for (var code = 0x2500; code <= 0x259f; code++) {
        all.writeCharCode(code);
        if ((code - 0x2500) % 40 == 39) all.write('\r\n');
      }
      final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes('${'─' * 60}\r\n$all'));
      await tester.pumpWidget(wrap(stage(terminal: terminal), Brightness.light));
      await tester.pump();
      final grid = tester.allRenderObjects.firstWhere((item) => '${item.runtimeType}' == '_RenderTerminalGrid');
      // 第一列 60 格「─」：一個從 0 到 360 的長方形（裝置像素對齊），沒有一格一格的段落。
      expect(
        grid,
        paints..path(
          includes: const [Offset(1, 6.5), Offset(359, 6.5)],
          excludes: const [Offset(1, 5.5), Offset(361, 6.5)],
        ),
      );
      // 框線、方塊都沒有排成字：畫面上的字只有空白。
      final before = debugTerminalParagraphs;
      final painted = SessionTerminal(cols: 62, rows: 48)..write(bytes(all.toString()));
      await tester.pumpWidget(wrap(stage(terminal: painted, key: GlobalKey()), Brightness.light));
      await tester.pump();
      expect(debugTerminalParagraphs, before, reason: '框線、方塊不排段落');
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('閱讀版的分隔線照網頁端的寬度排：網頁端的 Inconsolata 沒有框線，照後備的等寬字（0.6 個字寬）排，60 個「─」排成一整行加一小段', (tester) async {
    await phone1x(tester);
    final terminal = SessionTerminal(cols: 120, rows: 40)..write(bytes('${'─' * 60}\r\nhello\r\n'));
    await tester.pumpWidget(wrap(stage(terminal: terminal, size: (cols: 120, rows: 40)), Brightness.light));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText() == '─' * 60),
    );
    final lines = paragraph.getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 60));
    // 網頁端量到的（12px 時「─」7.2 寬，一行 378 擺得下 52 個）：374.5、57.6。
    expect(lines, hasLength(2));
    expect(lines.first.right - lines.first.left, closeTo(52 * 7.2, 0.5));
    expect(lines.last.right - lines.last.left, closeTo(8 * 7.2, 0.5));
    expect(lines.last.top, greaterThan(lines.first.top));
    // 線照終端一樣自己畫：字本身透明，在字的高度正中畫一條對齊像素的實線（照字型畫時「─」比一格寬，接縫一亮一暗像虛線）。
    // 上方的說明蓋在第一列上，等它淡出（6 秒）再截。
    await tester.pump(const Duration(seconds: 7));
    final at = await capture(tester, 1);
    final origin = paragraph.localToGlobal(Offset.zero) - tester.getTopLeft(find.byKey(shot));
    for (final box in lines) {
      final row = (origin.dy + (box.top + box.bottom) / 2 - 0.5).round();
      for (var x = (origin.dx + box.left).ceil(); x < (origin.dx + box.right).floor(); x++) {
        expect(at(x, row), TapColors.light.termFg, reason: '分隔線 ($x, $row)');
        expect(at(x, row - 1), TapColors.light.termBg, reason: '分隔線上面 ($x)');
        expect(at(x, row + 1), TapColors.light.termBg, reason: '分隔線下面 ($x)');
      }
    }
    // 拷貝得到原本的字（字只是畫成透明）。
    expect(paragraph.text.toPlainText(), '─' * 60);
    // 一般的字照 Inconsolata（6 寬）。
    final hello = tester.renderObject<RenderParagraph>(
      find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText() == 'hello'),
    );
    final word = hello.getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 5)).single;
    expect(word.right - word.left, closeTo(30, 0.5));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('捲上去出現「回到最新输出」，有新輸出時亮點；點了回到最下面', (tester) async {
    await phone(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes(demo()));
    final key = GlobalKey<TerminalStageState>();
    await tester.pumpWidget(wrap(stage(terminal: terminal, key: key), Brightness.light));
    await tester.pump();
    final semantics = tester.ensureSemantics();
    // 在最下面時藏著（點不到，也不在無障礙樹裡）。
    expect(find.bySemanticsLabel('回到最新输出'), findsNothing);
    expect(tester.widget<AnimatedOpacity>(_jump()).opacity, 0);
    await tester.drag(find.byType(TerminalStage), const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(tester.widget<AnimatedOpacity>(_jump()).opacity, 1);
    expect(find.bySemanticsLabel('回到最新输出'), findsOneWidget);
    terminal.write(bytes('more\r\n'));
    await tester.pump();
    expect(find.bySemanticsLabel('回到最新输出（有新输出）'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('回到最新输出（有新输出）'));
    await tester.pumpAndSettle();
    expect(tester.widget<AnimatedOpacity>(_jump()).opacity, 0);
    semantics.dispose();
  });

  testWidgets('長按空白處浮出選單，「复制输出」打開那一頁；正在連上時寫「正在连接会话…」', (tester) async {
    await phone(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48);
    var pressed = 0;
    await tester.pumpWidget(
      wrap(stage(terminal: terminal, connecting: true, onCopyOutput: () => pressed++), Brightness.light),
    );
    await tester.pump();
    expect(find.text('正在连接会话…'), findsOneWidget);
    await tester.longPress(find.byType(TerminalStage));
    await tester.pump();
    expect(pressed, 0);
    await tester.tap(find.text('复制输出'));
    await tester.pump();
    expect(pressed, 1);
    expect(find.text('复制输出'), findsNothing);
  });

  testWidgets('直接鍵入：打的字照原樣送出，組字中不送，退格送 DEL，送出鍵送回車，實體鍵盤的方向鍵', (tester) async {
    await phone(tester);
    final terminal = SessionTerminal(cols: 62, rows: 48)..write(bytes('\$ '));
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final sent = <(String, bool)>[];
    await tester.pumpWidget(
      wrap(
        stage(
          terminal: terminal,
          focus: focus,
          direct: true,
          onInput: (data, {typed = false}) => sent.add((data, typed)),
        ),
        Brightness.light,
      ),
    );
    focus.requestFocus();
    await tester.pump();
    expect(tester.testTextInput.isVisible, isTrue);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: '​​ls', selection: TextSelection.collapsed(offset: 4)),
    );
    await tester.pump();
    // 拼音組字中：不送，畫在游標處；選好字才送出那幾個字。
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '​​ni',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange(start: 2, end: 4),
      ),
    );
    await tester.pump();
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: '​​你', selection: TextSelection.collapsed(offset: 3)),
    );
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: '​', selection: TextSelection.collapsed(offset: 1)),
    );
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(sent, [('ls', true), ('你', true), ('\x7f', false), ('\r', false), ('\x1b[A', false)]);
    // 不是直接鍵入（或輸入權不在這台）時沒有鍵盤。
    await tester.pumpWidget(wrap(stage(terminal: terminal, focus: focus, direct: false), Brightness.light));
    await tester.pump();
    expect(tester.testTextInput.isVisible, isFalse);
  });

  test('實體鍵盤的按鍵照 xterm 的序列：修飾鍵、應用程式的游標模式、Ctrl+字母', () {
    expect(hardwareKey(LogicalKeyboardKey.arrowLeft), '\x1b[D');
    expect(hardwareKey(LogicalKeyboardKey.arrowLeft, applicationCursor: true), '\x1bOD');
    expect(hardwareKey(LogicalKeyboardKey.arrowRight, ctrl: true), '\x1b[1;5C');
    expect(hardwareKey(LogicalKeyboardKey.home), '\x1b[H');
    expect(hardwareKey(LogicalKeyboardKey.pageDown), '\x1b[6~');
    expect(hardwareKey(LogicalKeyboardKey.delete), '\x1b[3~');
    expect(hardwareKey(LogicalKeyboardKey.tab, shift: true), '\x1b[Z');
    expect(hardwareKey(LogicalKeyboardKey.enter, alt: true), '\x1b\r');
    expect(hardwareKey(LogicalKeyboardKey.backspace), '\x7f');
    expect(hardwareKey(LogicalKeyboardKey.keyC, ctrl: true), '\x03');
    expect(hardwareKey(LogicalKeyboardKey.keyC), isNull);
  });
}

Finder _jump() => find.descendant(of: find.byType(TerminalStage), matching: find.byType(AnimatedOpacity)).last;
