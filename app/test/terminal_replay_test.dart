// 回放照 PTY 的大小解析：後端接上時先送回放、最後才送 PTY 的大小（server/src/stream.rs），會話串流
// 把回放攢著、大小到了先通知（會話畫面照它改終端），再交出去（api/stream.dart）；終端還沒收到大小時不照這台塞得下的大小改。
// 以前照這台的寬度（手機 62 欄）或預設的 120 欄解析：電腦以 144 欄在用全螢幕畫面（alt screen）的 Claude Code，手機打開時
// 整個畫面亂掉，要等 CLI 重畫。這裡用真的會話畫面連一個假的會話串流（照 test/session_chrome_test.dart）：
// - bash 改大小時重畫提示符的回放（跟 test/fixtures/reflow_cases.json 的 shell-history-fit-first 同一份），看解析時終端的
//   大小與留下的提示符。
// - 電腦以 144×52 在用的 Claude Code 全螢幕畫面（照 test/fixtures/claude_fullscreen.raw 的寫法），手機打開、切到終端，
//   畫面照 CLI 畫的排；在背景補齊的那一條也照它收到的大小解析，換上之後一樣。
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
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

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

/// bash 在 PTY 一窄一寬改了好幾次大小時寫出的提示符（回到行首、往上清掉原本佔的列，再寫一次）。
String _history() {
  final cases = jsonDecode(File('test/fixtures/reflow_cases.json').readAsStringSync()) as List<dynamic>;
  final item = cases.cast<Map<String, dynamic>>().firstWhere((item) => item['name'] == 'shell-history-fit-first');
  return (item['steps'] as List<dynamic>).cast<Map<String, dynamic>>().first['write'] as String;
}

/// 分隔線：寫滿 144 欄。
final _rule = '─' * 144;

/// 對話的第 [index] 行：比手機寬、比電腦窄（照 144 欄不折，照 62 欄折成兩三列）。
String _step(int index) =>
    '● step ${index.toString().padLeft(2, '0')}: ${'read src/login.ts and check the sign-in flow; ' * 3}'.substring(
      0,
      120,
    );

/// 電腦以 144×52 在用的 Claude Code 全螢幕畫面，照 test/fixtures/claude_fullscreen.raw（真的 2.1.321 錄的）的寫法：切到
/// alt screen、清畫面，標題用相對移動擺，對話一行一行寫（往右兩格），下面的分隔線、輸入框、模式列用絕對位置擺，游標停在
/// 輸入框裡。
String _fullscreen() {
  final out = StringBuffer()
    ..write('\x1b[?1049h\x1b[2J\x1b[H\x1b[?25l')
    ..write('\x1b[H\r\x1b[11C\x1b[1B\x1b[1mClaude Code\x1b[24G\x1b[22m\x1b[38;5;246mv2.1.321')
    ..write('\r\x1b[11C\x1b[1BOpus 5.5 with xhigh effort · Claude API')
    ..write('\r\x1b[11C\x1b[1B/srv/web-app\x1b[39m')
    ..write('\x1b[6;1H');
  for (var index = 1; index <= 30; index++) {
    out.write('\x1b[2C${_step(index)}\r\n');
  }
  out
    ..write('\x1b[47;1H\x1b[38;5;244m$_rule')
    ..write('\r\x1b[1B\x1b[39m❯ 修好登录页的报错')
    ..write('\r\x1b[1B\x1b[38;5;244m$_rule')
    ..write('\r\x1b[2C\x1b[1B\x1b[38;5;220m⏵⏵ auto mode on\x1b[38;5;246m (shift+tab to cycle)\x1b[39m')
    ..write('\x1b[48;12H\x1b[?25h');
  return out.toString();
}

/// 144×52 的全螢幕畫面照 CLI 畫的排（[_fullscreen]）：每一列的字。
List<String> _expected() => [
  '',
  '${' ' * 11}Claude Code v2.1.321',
  '${' ' * 11}Opus 5.5 with xhigh effort · Claude API',
  '${' ' * 11}/srv/web-app',
  '',
  for (var index = 1; index <= 30; index++) '  ${_step(index)}',
  for (var row = 35; row < 46; row++) '',
  _rule,
  '❯ 修好登录页的报错',
  _rule,
  '  ⏵⏵ auto mode on (shift+tab to cycle)',
  '',
  '',
];

/// 輸出訊框：0x11、8 位元組（大端）的序號、資料（api/stream.dart 的 decodeOutput）。
List<int> _frame(int sequence, List<int> data) {
  final head = ByteData(9)
    ..setUint8(0, 0x11)
    ..setUint32(1, 0)
    ..setUint32(5, sequence);
  return [...head.buffer.asUint8List(), ...data];
}

/// 假的會話串流：照後端的順序送 attached、回放、PTY 的大小（144×52，電腦開著終端畫面）、輸入權、狀態。`auths` 記下每一條
/// 連線的登入（背景補齊那一條不帶 tail）。
Future<({HttpServer server, List<Map<String, dynamic>> auths})> _serve(WidgetTester tester, String replay) async {
  final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
  final auths = <Map<String, dynamic>>[];
  server.listen((request) async {
    final socket = await WebSocketTransformer.upgrade(request);
    socket.listen((data) {
      if (data is! String) return;
      final message = jsonDecode(data) as Map<String, dynamic>;
      if (message['type'] != 'auth') return;
      socket
        ..add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'a${auths.length}', 'latest': 1}))
        ..add(_frame(1, utf8.encode(replay)))
        ..add(jsonEncode({'type': 'size', 'cols': 144, 'rows': 52}))
        ..add(jsonEncode({'type': 'control', 'mine': auths.isEmpty, 'occupied': true}))
        ..add(jsonEncode({'type': 'status', 'status': 'running'}));
      auths.add(message);
    });
  });
  return (server: server, auths: auths);
}

/// 等到條件成立（真的連線：讓出時間給 socket，再畫一格）。用 pump(Duration.zero)：不帶時間的 pump() 不跑零延遲的計時器
/// （影子終端一段一段解析）。
Future<void> _until(WidgetTester tester, bool Function() test, String reason) async {
  for (var i = 0; i < 300 && !test(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(Duration.zero);
  }
  expect(test(), isTrue, reason: reason);
}

Widget _screen(ServerSpace space, Session session) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: true,
    child: ViewPrefs(
      data: const ViewPrefsData(uiSize: 13, chatSize: 14, enterSends: false, keybar: true, mascots: false),
      child: TapThemeScope(brightness: Brightness.light, child: child!),
    ),
  ),
  home: SessionScreen(
    session: session,
    space: space,
    now: 10,
    waiting: 0,
    visible: true,
    prefs: Prefs.memory({'swipeHinted': true}),
    onMenu: () {},
    onNew: () {},
    onMissing: (_) {},
  ),
);

/// 會話畫面那一份跟 PTY 同大小的終端。
SessionTerminal _terminalOf(WidgetTester tester) =>
    (tester.state(find.byType(SessionScreen)) as dynamic).terminal as SessionTerminal;

void main() {
  // 測試的 binding 讓 HttpClient 一律回 400：這裡要真的連假的伺服器。
  setUpAll(() => HttpOverrides.global = null);

  testWidgets('回放照 PTY 的大小解析：還沒收到大小時終端不照這台塞得下的大小改，大小到了先改好再寫回放', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (:server, :auths) = await _serve(tester, _history());
    final space = _Space('http://127.0.0.1:${server.port}');
    await tester.pumpWidget(_screen(space, _session('shell')));
    await tester.pump();
    // 第一格畫完量出這台塞得下 62 欄，這時還沒連上：終端照舊是預設的大小（以前照 62 欄改，回放照手機的寬度解析）。
    final terminal = tester.widget<TerminalStage>(find.byType(TerminalStage)).terminal;
    expect((terminal.cols, terminal.rows), (120, 40));
    // 第一次寫進輸出時終端的大小。
    ({int cols, int rows})? parsedAt;
    terminal.addListener(() {
      if (parsedAt == null && terminal.text().isNotEmpty) parsedAt = (cols: terminal.cols, rows: terminal.rows);
    });
    await _until(tester, () => auths.isNotEmpty && parsedAt != null, '串流沒連上');
    expect(parsedAt, (cols: 144, rows: 52), reason: '回放照 PTY 的大小解析');
    expect((terminal.cols, terminal.rows), (144, 52));
    // 照 144 欄解析：每一次重畫都清掉提示符原本那一列再寫（窄的那幾次多往上清一列，上面沒有東西），只留最後的提示符。
    // （照手機的 62 欄解析時，寬的那幾次只清掉折出來的後半，留下 11 列提示符的前半；照預設的 120 欄時一樣只剩最後一列。）
    final prompts = terminal.text().split('\n').where((line) => line.startsWith('user@tap-host-')).toList();
    expect(prompts, ['user@tap-host-0123456789abcdef:/srv/web-app/packages/frontend/src#']);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => server.close(force: true));
    await tester.pump(const Duration(seconds: 11));
  });

  test('以前照手機的寬度（62 欄）或預設的 120 欄解析電腦 144 欄的全螢幕畫面：整個亂掉（照 PTY 的大小才對）', () {
    final bytes = Uint8List.fromList(utf8.encode(_fullscreen()));
    final right = SessionTerminal(cols: 144, rows: 52)..write(bytes);
    expect(right.fullscreen, isTrue);
    expect(right.screen(), _expected());
    for (final (cols, rows) in [(62, 52), (120, 40)]) {
      final wrong = SessionTerminal(cols: cols, rows: rows)..write(bytes);
      // 改成 PTY 的大小也救不回來（全螢幕畫面不重排，要等 CLI 重畫）。
      wrong.resize(144, 52);
      final screen = wrong.screen();
      expect(screen, isNot(_expected()), reason: '$cols×$rows');
      expect(screen.where((line) => line == _rule), isEmpty, reason: '$cols×$rows 的分隔線斷成好幾截');
      expect(screen.any((line) => line.contains('Claude Code v2.1.321')), isFalse, reason: '$cols×$rows 的標題捲出畫面');
    }
  });

  testWidgets('電腦以 144 欄在用全螢幕畫面的 Claude Code：手機打開、切到終端時畫面照 CLI 畫的排，背景補齊換上之後也一樣', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (:server, :auths) = await _serve(tester, _fullscreen());
    final space = _Space('http://127.0.0.1:${server.port}');
    await tester.pumpWidget(_screen(space, _session('claude')));
    await tester.pump();
    final terminal = _terminalOf(tester);
    await _until(tester, () => terminal.fullscreen, '串流沒連上');
    // 手機只看對話：只拿 L0 最近一段（帶 chatReplayTail），回放照 PTY 的大小解析。
    expect(auths.first['tail'], chatReplayTail.bytes);
    expect((terminal.cols, terminal.rows), (144, 52));
    expect(terminal.screen(), _expected());
    // 切到終端：終端看得到（比手機寬很多，用閱讀版），畫面照 CLI 畫的排，不用等 CLI 重畫。
    await tester.tap(find.bySemanticsLabel('终端'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(TerminalStage), findsOneWidget);
    expect(tester.widget<TerminalStage>(find.byType(TerminalStage)).terminal, same(terminal));
    expect(terminal.screen(), _expected());
    // 只拿了 L0 對話尾段、現在要看終端：在背景另開一條升至 L1 互動視窗（interactiveReplayTail），那一條自己的回放也照它收到的 PTY 大小解析，換上之後一樣。
    await _until(tester, () => auths.length == 2 && !terminal.shadowing, '背景補齊沒有換上');
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(Duration.zero);
    }
    expect(auths.last['tail'], interactiveReplayTail.bytes);
    expect(auths.last['tailLines'], interactiveReplayTail.lines);
    expect((terminal.cols, terminal.rows), (144, 52));
    expect(terminal.screen(), _expected());
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => server.close(force: true));
    await tester.pump(const Duration(seconds: 11));
  });
}
