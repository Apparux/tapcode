// 終端較早的輸出沒有保留的提示（網頁端 SessionView 的 gap：`.dock-note.is-notice`「终端较早的输出没有保留，下面从还留着的
// 部分接着显示。」，只在看終端時，串流送來的那一刻起 8 秒後自己收起，右邊「关闭提示」）。會話串流從頭接上遇到 gap、背景補齊
// 遇到 gap（換上時看著終端就提示，不然切到終端時提示一次）都算。會話畫面連一個假的會話串流（照 test/session_chrome_test.dart）。
// 位置、大小、顏色照網頁端量的（app/tool/spec/measure.mjs 的 shell 情境加 ROOT=.dock-note；另開的測試後端讓終端吐出
// 9.7 MB，從頭接上時後端送 gap）：
// - 手機 402×874：div.dock-note.is-notice [6,657.5 390×36]，內距 5 4 5 10、間隔 10，字 [16,666.5 301.4×18]
//   11.6071/17.9911，「关闭提示」[366,662.5 26×26]，× 15 見方在 [371.5,668]。
// - 電腦 1280×860：[288,776 976×40]（左邊 272 寬的會話欄、輸入區左右 16），內距 7 6 7 12，字 [300,786.3 325×19.4]
//   12.5/19.375，「关闭提示」[1232,783 26×26]，× [1237.5,788.5 15×15]；下面接著狀態列（電腦的終端會話直接鍵入，沒有輸入卡）。
// - 底色淺色 #f3f3f5、深色 #1e1e26；字 #41414a、#c3c3c9；× #686871、#a0a0a9。
// 截圖：手機、電腦，淺色、深色（跟網頁端的 shell-phone-*.png、shell-desktop-*.png 比；電腦的參考圖左邊多一條會話欄）。
import 'dart:async' show unawaited;
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/api/stream.dart' show chatReplayTail, interactiveReplayTail;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/session_handles.dart' show SessionHandles;
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'reconnect_test.dart' show FakeApi;

const _text = '终端较早的输出没有保留，下面从还留着的部分接着显示。';

class _Space extends ServerSpace {
  _Space(String address) : super(Server(id: 'local', name: '本机', address: address, token: 't')) {
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
  }

  final fake = FakeApi();

  @override
  Api get api => fake;
}

Session _session(String agent) => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': agent == 'shell' ? 'web-app · 终端' : '修好登录页的报错',
  'agent': agent,
  'executable': agent == 'shell' ? '/bin/bash' : agent,
  'createdAt': 1,
  'status': 'running',
  if (agent != 'shell') 'cli': {'state': 'idle', 'since': 1},
});

/// 輸出訊框：0x11、8 位元組（大端）的序號、資料。
List<int> _frame(int sequence, String text) {
  final head = ByteData(9)
    ..setUint8(0, 0x11)
    ..setUint32(1, 0)
    ..setUint32(5, sequence);
  return [...head.buffer.asUint8List(), ...utf8.encode(text)];
}

/// 留下來的那一段（較早的沒有保留）：終端吐了一大段之後回到提示符。
final _replay = [
  for (var line = 99990; line <= 100000; line++) '${line.toString().padLeft(95, '0')}\r\n',
  '输出完成\r\n',
  'root@tap-host:/srv/web-app# ',
].join();

/// 假的會話串流：照後端的順序送 attached、（[gap] 判斷要不要）gap、回放、PTY 的大小、輸入權、狀態。`auths` 記下每一條連線的
/// 登入（背景補齊那一條不帶 tail，也不要輸入權）。
Future<({HttpServer server, List<Map<String, dynamic>> auths})> _serve(
  WidgetTester tester, {
  required bool Function(Map<String, dynamic> auth) gap,
  int cols = 62,
  int rows = 45,
}) async {
  final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
  final auths = <Map<String, dynamic>>[];
  server.listen((request) async {
    final socket = await WebSocketTransformer.upgrade(request);
    socket.listen((data) {
      if (data is! String) return;
      final message = jsonDecode(data) as Map<String, dynamic>;
      if (message['type'] != 'auth') return;
      final first = auths.isEmpty;
      socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'a${auths.length}', 'latest': 1}));
      if (gap(message)) {
        socket.add(jsonEncode({'type': 'gap', 'first': 1, 'latest': 1, 'message': '终端较早的输出没有保留，下面从还留着的部分接着显示'}));
      }
      socket
        ..add(_frame(1, _replay))
        ..add(jsonEncode({'type': 'size', 'cols': cols, 'rows': rows}))
        ..add(jsonEncode({'type': 'control', 'mine': first, 'occupied': true}))
        ..add(jsonEncode({'type': 'status', 'status': 'running'}));
      auths.add(message);
    });
  });
  return (server: server, auths: auths);
}

/// 等到條件成立（真的連線：讓出時間給 socket，再畫一格）。
Future<void> _until(WidgetTester tester, bool Function() test, String reason) async {
  for (var i = 0; i < 300 && !test(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(Duration.zero);
  }
  expect(test(), isTrue, reason: reason);
}

Future<void> _finish(WidgetTester tester, HttpServer server) async {
  await tester.pumpWidget(const SizedBox());
  await tester.runAsync(() => server.close(force: true));
  // 會話串流的計時（連線逾時、重連）走完。
  await tester.pump(const Duration(seconds: 11));
}

/// 手機 402×874 或電腦 1280×860（滑鼠操作），1 倍。
void _size(WidgetTester tester, {required bool touch}) {
  tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _screen(ServerSpace space, Session session, {required bool touch, Brightness brightness = Brightness.light}) =>
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => UiScale(
        touch: touch,
        child: ViewPrefs(
          data: ViewPrefsData(
            uiSize: touch ? 13 : 14,
            chatSize: touch ? 14 : 15,
            enterSends: !touch,
            keybar: touch,
            mascots: false,
          ),
          child: TapThemeScope(
            brightness: brightness,
            child: DefaultTextStyle.merge(
              style: const TextStyle(fontFamily: testSans),
              child: child!,
            ),
          ),
        ),
      ),
      home: SessionScreen(
        session: session,
        space: space,
        now: 10,
        waiting: 0,
        visible: true,
        prefs: Prefs.memory({'swipeHinted': true}),
        onMenu: touch ? () {} : null,
        onNew: touch ? () {} : null,
        onMissing: (_) {},
      ),
    );

Finder get _note => find.ancestor(of: find.text(_text), matching: find.byType(DockNote));

/// 提示的框（不含下面的外距）。
Rect _box(WidgetTester tester) => tester.getRect(find.descendant(of: _note, matching: find.byType(DecoratedBox)).first);

SessionTerminal _terminalOf(WidgetTester tester) =>
    (tester.state(find.byType(SessionScreen)) as dynamic).terminal as SessionTerminal;

void main() {
  // 測試的 binding 讓 HttpClient 一律回 400：這裡要真的連假的伺服器。
  setUpAll(() => HttpOverrides.global = null);

  for (final brightness in lightOnly) {
    testWidgets('手機的終端會話從頭接上遇到 gap：輸入區上方提示，位置與顏色照網頁端（${brightness.name}）', (tester) async {
      _size(tester, touch: true);
      final (:server, :auths) = await _serve(tester, gap: (_) => true);
      await tester.pumpWidget(
        _screen(_Space('http://127.0.0.1:${server.port}'), _session('shell'), touch: true, brightness: brightness),
      );
      await _until(tester, () => find.text(_text).evaluate().isNotEmpty, '沒有提示');
      // 手機兩排鍵帽放大至 37 高（較舊版 29.71 增高 14.57），提示條隨輸入區上移同等距離。
      final box = _box(tester);
      expect(box.left, 6);
      expect(box.width, 390);
      expect(box.height, moreOrLessEquals(36, epsilon: 0.01));
      expect(box.top, moreOrLessEquals(657.5 - 2 * (37.0 - 32 * 13 / 14), epsilon: 1));
      final text = tester.getRect(find.text(_text));
      expect(text.left, moreOrLessEquals(16, epsilon: 0.01));
      expect(text.height, moreOrLessEquals(18, epsilon: 0.5));
      expect(text.center.dy, moreOrLessEquals(box.center.dy, epsilon: 0.5));
      final close = tester.getRect(find.bySemanticsLabel('关闭提示'));
      expect(close.size, const Size(26, 26));
      expect(close.left - box.left, moreOrLessEquals(366 - 6, epsilon: 0.01));
      expect(close.top - box.top, moreOrLessEquals(5, epsilon: 0.01));
      final icon = tester.getRect(find.descendant(of: _note, matching: find.byType(TapIconView)));
      expect(icon.size, const Size(15, 15));
      final light = brightness == Brightness.light;
      final decoration = tester.widget<Container>(find.descendant(of: _note, matching: find.byType(Container)).first);
      // 官方的顏色是 OklchColor（帶著 oklch 的值）：照數值比（一般的 Color 在左邊時不相等）。
      expect((decoration.decoration! as BoxDecoration).color?.toARGB32(), light ? 0xFFF3F3F5 : 0xFF1E1E26);
      final rich = tester.widget<RichText>(find.descendant(of: _note, matching: find.byType(RichText)).first);
      expect(rich.text.style?.color?.toARGB32(), light ? 0xFF41414A : 0xFFC3C3C9);
      expect(rich.text.style?.fontSize, moreOrLessEquals(11.6071, epsilon: 0.0001));
      expect(
        tester.widget<TapIconView>(find.descendant(of: _note, matching: find.byType(TapIconView))).color.toARGB32(),
        light ? 0xFF686871 : 0xFFA0A0A9,
      );
      // 終端畫面照舊畫著留下來的那一段。
      expect(_terminalOf(tester).text(), contains('输出完成'));
      expect(auths, hasLength(1));
      await tester.pump(const Duration(milliseconds: 300));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/gap_note_phone_${brightness.name}.png'));
      await _finish(tester, server);
    });

    testWidgets('電腦的終端會話：提示的內距 7 6 7 12、高 40，「关闭提示」照 CSS 像素，下面接著狀態列（${brightness.name}）', (tester) async {
      _size(tester, touch: false);
      final (:server, :auths) = await _serve(tester, gap: (_) => true, cols: 120, rows: 46);
      await tester.pumpWidget(
        _screen(_Space('http://127.0.0.1:${server.port}'), _session('shell'), touch: false, brightness: brightness),
      );
      await _until(tester, () => find.text(_text).evaluate().isNotEmpty, '沒有提示');
      // 網頁端（左邊多一條 272 寬的會話欄）：[288,776 976×40]，字從 300、高 19.4，「关闭提示」[1232,783 26×26]，下面離
      // 視窗底 44（狀態列）。這裡沒有會話欄：輸入區左右 16，照它比相對的位置。
      final box = _box(tester);
      expect(box.left, moreOrLessEquals(16, epsilon: 0.05));
      expect(box.width, moreOrLessEquals(1280 - 32, epsilon: 0.05));
      expect(box.height, moreOrLessEquals(40, epsilon: 0.05));
      expect(860 - box.bottom, moreOrLessEquals(860 - 816, epsilon: 1));
      final text = tester.getRect(find.text(_text));
      expect(text.left - box.left, moreOrLessEquals(12, epsilon: 0.05));
      expect(text.center.dy, moreOrLessEquals(box.center.dy, epsilon: 0.5));
      final close = tester.getRect(find.bySemanticsLabel('关闭提示'));
      expect(close.width, moreOrLessEquals(26, epsilon: 0.01));
      expect(close.height, moreOrLessEquals(26, epsilon: 0.01));
      expect(box.right - close.right, moreOrLessEquals(6, epsilon: 0.05));
      expect(close.top - box.top, moreOrLessEquals(7, epsilon: 0.05));
      final icon = tester.getRect(find.descendant(of: _note, matching: find.byType(TapIconView)));
      expect(icon.width, moreOrLessEquals(15, epsilon: 0.01));
      expect(auths, hasLength(1));
      await tester.pump(const Duration(milliseconds: 300));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/gap_note_desktop_${brightness.name}.png'));
      await _finish(tester, server);
    });
  }

  testWidgets('8 秒後自己收起；「关闭提示」馬上收起', (tester) async {
    _size(tester, touch: true);
    final (:server, :auths) = await _serve(tester, gap: (_) => true);
    final space = _Space('http://127.0.0.1:${server.port}');
    await tester.pumpWidget(_screen(space, _session('shell'), touch: true));
    await _until(tester, () => find.text(_text).evaluate().isNotEmpty, '沒有提示');
    await tester.pump(const Duration(seconds: 7));
    expect(find.text(_text), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.text(_text), findsNothing);
    // 重新打開（又從頭接上、又遇到 gap）：按「关闭提示」馬上收起。
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(_screen(space, _session('shell'), touch: true));
    await _until(tester, () => auths.length == 2 && find.text(_text).evaluate().isNotEmpty, '沒有提示');
    await tester.tap(find.bySemanticsLabel('关闭提示'));
    await tester.pump();
    expect(find.text(_text), findsNothing);
    await _finish(tester, server);
  });

  testWidgets('看對話時不提示（讀的是 CLI 自己的紀錄）；8 秒內切到終端照樣提示', (tester) async {
    _size(tester, touch: true);
    final (:server, auths: _) = await _serve(tester, gap: (_) => true);
    await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), _session('claude'), touch: true));
    final terminal = _terminalOf(tester);
    await _until(tester, () => terminal.text().contains('输出完成'), '串流沒連上');
    await tester.pump();
    expect(find.byType(TerminalStage), findsNothing);
    expect(find.text(_text), findsNothing);
    await tester.pump(const Duration(seconds: 3));
    await tester.tap(find.bySemanticsLabel('终端'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(_text), findsOneWidget);
    await _finish(tester, server);
  });

  testWidgets('背景補齊的那一份有缺口：換上時看的是對話就先不提示，切到終端時提示一次，8 秒後收起', (tester) async {
    _size(tester, touch: true);
    // 會話那一條只拿 L0 最近一段（帶 chatReplayTail，後端不送 gap）；在對話頁觸發複製終端輸出時於背景從頭補齊 L2 完整回放，較早的沒有保留。
    final (:server, :auths) = await _serve(tester, gap: (auth) => !auth.containsKey('tail'));
    await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), _session('claude'), touch: true));
    final terminal = _terminalOf(tester);
    await _until(tester, () => terminal.text().contains('输出完成'), '串流沒連上');
    expect(auths.single['tail'], chatReplayTail.bytes);
    // 停在對話時按需在背景補齊 L2 完整回放、換上（看的是對話，不提示）。
    unawaited(SessionHandles.copy('s1'));
    await tester.pump();
    await _until(tester, () => auths.length == 2 && !terminal.shadowing, '背景補齊沒有換上');
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(Duration.zero);
    }
    expect(auths.last.containsKey('tail'), isFalse);
    expect(find.text(_text), findsNothing);
    // 過了很久才切到終端：照樣提示一次（換上的那一刻不算時間）。
    await tester.pump(const Duration(seconds: 20));
    await tester.tap(find.bySemanticsLabel('终端'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.text(_text), findsOneWidget);
    await tester.pump(const Duration(seconds: 8));
    await tester.pump();
    expect(find.text(_text), findsNothing);
    // 切回對話再切到終端：不再提示。
    await tester.tap(find.bySemanticsLabel('对话'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.bySemanticsLabel('终端'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.text(_text), findsNothing);
    await _finish(tester, server);
  });

  testWidgets('看著終端時背景補齊換上、有缺口：馬上提示', (tester) async {
    _size(tester, touch: true);
    final (:server, :auths) = await _serve(tester, gap: (auth) => auth['tail'] != chatReplayTail.bytes);
    await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), _session('claude'), touch: true));
    final terminal = _terminalOf(tester);
    await _until(tester, () => terminal.text().contains('输出完成'), '串流沒連上');
    // 切到終端：只拿了 L0 一段，馬上在背景補齊 L1 視窗（切過去還沒補完時先畫著最近那一段）。
    await tester.tap(find.bySemanticsLabel('终端'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(_text), findsNothing);
    await _until(tester, () => auths.length == 2 && !terminal.shadowing, '背景補齊沒有換上');
    expect(auths.last['tail'], interactiveReplayTail.bytes);
    await _until(tester, () => find.text(_text).evaluate().isNotEmpty, '換上之後沒有提示');
    await _finish(tester, server);
  });
}
