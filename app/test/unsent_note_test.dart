// 送出的訊息還留在 CLI 的輸入框裡（對應網頁端 SessionView.tsx 的 unsent、watchUnsent、pressEnter 與
// `.dock-note.is-attention`）：
// - 送出 4 秒後 CLI 還空著、終端的輸入框裡確實還是這則訊息：輸入卡上方提示「这条消息还在 Claude Code 的输入框里，没有送出」，
//   右邊「按回车送出」（粗一點）與「关闭提示」；之後每 2 秒再看一次。
// - 按「按回车送出」替你按一下回車（終端的按鍵），提示先收起；送出了（輸入框空了）就不再提示。
// - 輸入框裡不是這則（CLI 收到了）不提示；斜杠命令不追；「关闭提示」之後不再出現。
// 會話畫面連一個假的會話串流（照 test/gap_note_test.dart）：送出的訊息照 [held] 決定畫回 CLI 的輸入框裡（吃掉回車）還是清空。
// 位置照網頁端量的（unsent 情境，見下面的數字）。截圖：手機、電腦，淺色、深色。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'reconnect_test.dart' show FakeApi;

const _note = '这条消息还在 Claude Code 的输入框里，没有送出';
const _message = '卡在输入框 帮我看一下登录页';

class _Space extends ServerSpace {
  _Space(String address) : super(Server(id: 'local', name: '本机', address: address, token: 't')) {
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
    fake.answer = (method, path) => path.startsWith('/sessions/s1/transcript')
        ? {
            'available': true,
            'agentSessionId': 'c1',
            'start': 0,
            'cursor': 2,
            'size': 2,
            'events': [
              {'kind': 'user', 'uuid': 'u1', 'at': 1000, 'text': '跑一下测试'},
              {'kind': 'assistant', 'uuid': 'a1', 'at': 2000, 'text': '测试都通过了。'},
            ],
          }
        : null;
  }

  final fake = FakeApi();

  @override
  Api get api => fake;
}

final _session = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '跑一下测试，看看哪里有问题',
  'agent': 'claude',
  'executable': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
});

/// 輸出訊框：0x11、8 位元組（大端）的序號、資料。
List<int> _frame(int sequence, String text) {
  final head = ByteData(9)
    ..setUint8(0, 0x11)
    ..setUint32(1, 0)
    ..setUint32(5, sequence);
  return [...head.buffer.asUint8List(), ...utf8.encode(text)];
}

/// Claude Code 的畫面（照假的 CLI：上面一句、兩條分隔線中間是輸入框、最下面一列審批模式），[input] 是輸入框裡的字。
String _cli(String input) =>
    '\x1b[H\x1b[2JClaude Code\r\n\r\n${'─' * 60}\r\n❯ $input\r\n${'─' * 60}\r\n  ⏸ manual mode on (shift+tab to cycle)';

/// 假的會話串流：登入後給輸入權、畫一次 CLI 的畫面；送來的訊息確認後照 [held] 畫回輸入框（吃掉回車）或清空；按鍵確認後
/// 回車清空輸入框。`received` 記下送來的訊息（submit）與按鍵。
Future<({HttpServer server, List<Object> received})> _serve(WidgetTester tester, {bool held = true}) async {
  final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
  final received = <Object>[];
  var sequence = 1;
  server.listen((request) async {
    final socket = await WebSocketTransformer.upgrade(request);
    socket.listen((data) {
      if (data is List<int>) {
        // 按鍵：0x01、4 位元組的編號、資料。
        final bytes = Uint8List.fromList(data);
        received.add(utf8.decode(bytes.sublist(5)));
        socket
          ..add(jsonEncode({'type': 'input_ack', 'id': ByteData.sublistView(bytes, 1, 5).getUint32(0)}))
          ..add(_frame(++sequence, _cli('')));
        return;
      }
      final message = jsonDecode(data as String) as Map<String, dynamic>;
      switch (message['type']) {
        case 'auth':
          socket
            ..add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 1}))
            ..add(_frame(1, _cli('')))
            ..add(jsonEncode({'type': 'size', 'cols': 80, 'rows': 24}))
            ..add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}))
            ..add(jsonEncode({'type': 'status', 'status': 'running'}));
        case 'submit':
          received.add(message);
          socket
            ..add(jsonEncode({'type': 'input_ack', 'id': message['id']}))
            ..add(_frame(++sequence, _cli(held ? message['text'] as String : '')));
      }
    });
  });
  return (server: server, received: received);
}

/// 等到條件成立（真的連線：讓出時間給 socket，再畫一格）。
Future<void> _until(WidgetTester tester, bool Function() test, String reason) async {
  for (var i = 0; i < 300 && !test(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(Duration.zero);
  }
  expect(test(), isTrue, reason: reason);
}

/// 讓真的連線走一會兒（訊息確認、CLI 重畫），再畫一格。
Future<void> _flush(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(Duration.zero);
  }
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

Widget _screen(ServerSpace space, {required bool touch, Brightness brightness = Brightness.light}) => MaterialApp(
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
    session: _session,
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

/// 在輸入卡打字、按「发送」，等假的會話串流收到。
Future<void> _send(WidgetTester tester, List<Object> received, String text) async {
  final field = find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));
  await tester.tap(field);
  await tester.pump();
  await tester.enterText(field, text);
  await tester.pump();
  final before = received.length;
  await tester.tap(find.bySemanticsLabel('发送'));
  await _until(tester, () => received.length > before, '假的會話串流沒收到訊息');
  await _flush(tester);
}

Finder get _noteFinder => find.ancestor(of: find.text(_note), matching: find.byType(DockNote));

void main() {
  // 測試的 binding 讓 HttpClient 一律回 400：這裡要真的連假的伺服器。
  setUpAll(() => HttpOverrides.global = null);

  testWidgets('送出 4 秒後還在 CLI 的輸入框裡：提示並附「按回车送出」，按了替你按一下回車、提示收起；送出了就不再提示', (tester) async {
    _size(tester, touch: true);
    final (:server, :received) = await _serve(tester);
    await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), touch: true));
    await _until(tester, () => find.bySemanticsLabel('发送').evaluate().isNotEmpty, '輸入卡沒畫出來');
    await _flush(tester);
    await _send(tester, received, _message);
    expect(received.whereType<Map<String, dynamic>>().single['text'], _message);
    // 剛送出時顯示「已发送」氣泡，還不到 4 秒不提示。
    expect(find.text('已发送'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 3900));
    expect(find.text(_note), findsNothing);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    // 未送出提示出現後，拿掉對應的「已发送」氣泡，只保留提示。
    expect(find.text(_note), findsOneWidget);
    expect(find.text('已发送'), findsNothing);
    expect(find.bySemanticsLabel('按回车送出'), findsOneWidget);
    expect(find.descendant(of: _noteFinder, matching: find.bySemanticsLabel('关闭提示')), findsOneWidget);
    // 按回车送出：送一個回車，提示先收起，也不把「已发送」氣泡畫回來。
    await tester.tap(find.bySemanticsLabel('按回车送出'));
    await tester.pump();
    expect(find.text(_note), findsNothing);
    expect(find.text('已发送'), findsNothing);
    await _until(tester, () => received.contains('\r'), '沒有送回車');
    await _flush(tester);
    // 4 秒後再看：輸入框空了（CLI 收到了），不再提示。
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.text(_note), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    expect(find.text(_note), findsNothing);
    await _finish(tester, server);
  });

  testWidgets('CLI 收到了（輸入框空了）不提示；斜杠命令不追；「关闭提示」之後不再出現', (tester) async {
    _size(tester, touch: false);
    final (:server, :received) = await _serve(tester, held: false);
    await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${server.port}'), touch: false));
    await _until(tester, () => find.bySemanticsLabel('发送').evaluate().isNotEmpty, '輸入卡沒畫出來');
    await _flush(tester);
    await _send(tester, received, '修好登录页');
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.text(_note), findsNothing);
    await _finish(tester, server);

    final second = await _serve(tester);
    await tester.pumpWidget(_screen(_Space('http://127.0.0.1:${second.server.port}'), touch: false));
    await _until(tester, () => find.bySemanticsLabel('发送').evaluate().isNotEmpty, '輸入卡沒畫出來');
    await _flush(tester);
    await _send(tester, second.received, '/compact');
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.text(_note), findsNothing, reason: '斜杠命令不追');
    await _send(tester, second.received, _message);
    expect(find.text('已发送'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.text(_note), findsOneWidget);
    expect(find.text('已发送'), findsNothing);
    await tester.tap(find.descendant(of: _noteFinder, matching: find.bySemanticsLabel('关闭提示')));
    await tester.pump();
    expect(find.text(_note), findsNothing);
    expect(find.text('已发送'), findsNothing);
    await tester.pump(const Duration(seconds: 6));
    expect(find.text(_note), findsNothing);
    expect(find.text('已发送'), findsNothing);
    await _finish(tester, second.server);
  });

  for (final touch in [true, false]) {
    for (final brightness in lightOnly) {
      final name = '${touch ? 'phone' : 'desktop'}_${brightness.name}';
      testWidgets('截圖：輸入卡上方的提示（$name）', (tester) async {
        _size(tester, touch: touch);
        final (:server, :received) = await _serve(tester);
        await tester.pumpWidget(
          _screen(_Space('http://127.0.0.1:${server.port}'), touch: touch, brightness: brightness),
        );
        await _until(tester, () => find.bySemanticsLabel('发送').evaluate().isNotEmpty, '輸入卡沒畫出來');
        await _flush(tester);
        await _send(tester, received, _message);
        await tester.pump(const Duration(seconds: 4));
        await tester.pump();
        expect(find.text(_note), findsOneWidget);
        expect(find.text('已发送'), findsNothing);
        // 輸入框失焦（框色過場走完），截圖跟網頁端一樣。
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump(const Duration(milliseconds: 300));
        // 縮影與膠囊的位置在上一格畫完才更新：再走一格才是最後的樣子。
        await tester.pump();
        await expectLater(find.byType(SessionScreen), matchesGoldenFile('goldens/unsent_note_$name.png'));
        await _finish(tester, server);
      });
    }
  }
}
