// 會話畫面裡接上收尾列「更多」與像素寵物的那幾處（pages/session/session_screen.dart）：
// - 「从这里分叉」（網頁端 SessionView 的 fork）：照 forkPlan 另開一個會話（帶 forkOf 與最後的設定），改名成「<標題> · 分叉」，
//   開好了換過去；CLI 在工作、在等你時先寫「正在回复，这一轮做完再分叉」。
// - 電腦開著鍵帽時，寵物蹲在鍵帽列（最寬 640）的右上角，量位置照鍵帽列（網頁端的 `.keybar-perch`，`.keybar` 是它的
//   offsetParent）；以前蹲在整個輸入區的右上角。網頁端量的（measure.mjs 的 shell 情境 `PREFS={"keybar":true}`）：鍵帽列
//   [288,750 640×66]、寵物 [864,728 38×24]（右邊離鍵帽列右緣 26、腳踩進 2）。
// 會話串流連一個假的 WebSocket 伺服器（照 test/session_chrome_test.dart），登入後就給輸入權。
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/key_bar.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/pet.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

/// 記下送出的內容（POST、PATCH 的 body）。
class _Recording extends FakeApi {
  final bodies = <(String, String, Object?)>[];

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) {
    bodies.add(('POST', path, body));
    return super.post<T>(path, body, wait);
  }

  @override
  Future<T> patch<T>(String path, [Object? body]) async {
    bodies.add(('PATCH', path, body));
    requests.add(('PATCH', path));
    return jsonDecode(jsonEncode(const {'ok': true})) as T;
  }
}

class _Space extends ServerSpace {
  _Space(String address, this.fake) : super(Server(id: 'local', name: '本机', address: address, token: 't')) {
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
  }

  final _Recording fake;

  @override
  Api get api => fake;
}

/// 假的會話串流：登入後就給輸入權。`granted` 是給了幾次。
Future<({HttpServer server, List<int> granted})> _serve(WidgetTester tester) async {
  final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
  final granted = <int>[];
  server.listen((request) async {
    final socket = await WebSocketTransformer.upgrade(request);
    socket.listen((data) {
      if (data is! String) return;
      final message = jsonDecode(data) as Map<String, dynamic>;
      if (message['type'] != 'auth') return;
      socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 0}));
      socket.add(jsonEncode({'type': 'size', 'cols': 144, 'rows': 52}));
      socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
      granted.add(1);
    });
  });
  return (server: server, granted: granted);
}

Future<void> _connect(WidgetTester tester, List<int> granted) async {
  for (var i = 0; i < 300 && granted.isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
  expect(granted, isNotEmpty, reason: '串流沒連上');
  for (var i = 0; i < 10; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
}

Future<void> _finish(WidgetTester tester, HttpServer server) async {
  await tester.pumpWidget(const SizedBox());
  await tester.runAsync(() => server.close(force: true));
  await tester.pump(const Duration(seconds: 11));
}

Widget _screen(
  ServerSpace space,
  Session session, {
  required bool touch,
  bool keybar = false,
  ValueChanged<Session>? onLaunched,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: touch,
    child: ViewPrefs(
      data: ViewPrefsData(uiSize: touch ? 13 : 14, chatSize: touch ? 14 : 15, enterSends: !touch, keybar: keybar),
      child: TapThemeScope(
        brightness: Brightness.light,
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
    onMissing: (_) {},
    onLaunched: onLaunched,
  ),
);

/// 一輪做完的對話（Claude Code，對上了 CLI 的對話 c1）。
Object? _transcript(String method, String path) => path.startsWith('/sessions/s1/transcript')
    ? {
        'available': true,
        'agentSessionId': 'c1',
        'start': 0,
        'cursor': 3,
        'size': 3,
        'events': [
          {'kind': 'user', 'uuid': 'u1', 'at': 1000, 'text': '跑一下测试，看看哪里有问题'},
          {'kind': 'assistant', 'uuid': 'a1', 'at': 3000, 'text': '测试都通过了。', 'model': 'claude-opus-5-5'},
          {'kind': 'turn', 'at': 3100, 'ms': 2100, 'cost': 0.0088},
        ],
      }
    : null;

void main() {
  // 測試的 binding 讓 HttpClient 一律回 400：這裡要真的連假的伺服器。
  setUpAll(() => HttpOverrides.global = null);

  testWidgets('从这里分叉：照分叉的參數另開一個會話（帶 forkOf），改名成「<標題> · 分叉」，開好了換過去', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (:server, :granted) = await _serve(tester);
    final fake = _Recording()
      ..answer = (method, path) =>
          _transcript(method, path) ??
          (method == 'POST' && path == '/sessions'
              ? {'id': 's2', 'projectId': 'p1', 'title': '', 'agent': 'claude', 'createdAt': 2, 'status': 'running'}
              : null);
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '',
      'name': '修好登录',
      'agent': 'claude',
      'args': ['--model', 'opus'],
      'createdAt': 1,
      'status': 'running',
      'agentSessionId': 'c1',
      'cli': {'state': 'idle', 'since': 1},
    });
    final launched = <String>[];
    await withClock(Clock.fixed(DateTime(2026, 11, 14, 12)), () async {
      await tester.pumpWidget(
        _screen(
          _Space('http://127.0.0.1:${server.port}', fake),
          session,
          touch: false,
          onLaunched: (created) => launched.add(created.id),
        ),
      );
      await _connect(tester, granted);
    });
    await tester.tap(find.bySemanticsLabel('更多操作：从这里分叉、回到这一轮之前'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.bySemanticsLabel('从这里分叉'));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final created = fake.bodies.where((body) => body.$1 == 'POST' && body.$2 == '/sessions').single.$3! as Map;
    expect(created['projectId'], 'p1');
    expect(created['agent'], 'claude');
    expect(created['forkOf'], 's1');
    final args = (created['args'] as List).cast<String>();
    expect(args.take(4), ['--resume', 'c1', '--model', 'opus']);
    expect(args, contains('--fork-session'));
    final rename = fake.bodies.where((body) => body.$1 == 'PATCH').single;
    expect(rename.$2, '/sessions/s2');
    expect(rename.$3, {'name': '修好登录 · 分叉'});
    expect(launched, ['s2']);
    await _finish(tester, server);
  });

  testWidgets('从这里分叉：CLI 正在工作時先不分叉，寫「正在回复，这一轮做完再分叉」', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (:server, :granted) = await _serve(tester);
    final fake = _Recording()..answer = _transcript;
    final space = _Space('http://127.0.0.1:${server.port}', fake);
    Session snapshot(String cliState) => Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '',
      'agent': 'claude',
      'createdAt': 1,
      'status': 'running',
      'agentSessionId': 'c1',
      'cli': {'state': cliState, 'since': 1},
    });
    // 進行中時 conversation.dart 刻意隱藏尾端收尾列；先在 idle 打開「⋯」選單，期間 CLI 轉為 busy 再點分叉，
    // 驗證 _fork 守衛攔截並顯示提示（同時驗證 busy 下尾端收尾列不再露出）。
    await tester.pumpWidget(_screen(space, snapshot('idle'), touch: false));
    await _connect(tester, granted);
    final more = find.bySemanticsLabel(RegExp('^更多操作：从这里分叉'));
    await tester.tap(more.first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(_screen(space, snapshot('busy'), touch: false));
    await tester.pump();
    expect(more, findsNothing);
    await tester.tap(find.bySemanticsLabel('从这里分叉'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(fake.bodies.where((body) => body.$2 == '/sessions'), isEmpty);
    expect(find.text('正在回复，这一轮做完再分叉'), findsOneWidget);
    await _finish(tester, server);
  });

  testWidgets('電腦開著鍵帽：寵物蹲在鍵帽列（640 寬）的右上角，不是整個輸入區的右上角', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (:server, :granted) = await _serve(tester);
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': 'web-app · 终端',
      'agent': 'shell',
      'executable': '/bin/bash',
      'createdAt': 1,
      'status': 'running',
    });
    await tester.pumpWidget(
      _screen(_Space('http://127.0.0.1:${server.port}', _Recording()), session, touch: false, keybar: true),
    );
    await _connect(tester, granted);
    final keys = tester.getRect(find.byType(KeyBar));
    expect(keys.width, closeTo(640, 0.1));
    final pet = tester.widget<Pet>(find.byType(Pet));
    final target = find.byWidgetPredicate((widget) => widget is CompositedTransformTarget && widget.link == pet.link);
    expect(target, findsOneWidget);
    // 跟著鍵帽列的右上角（網頁端 `.keybar-perch` 的 right: 26 從這裡往左量）。
    expect(tester.getTopLeft(target).dx, closeTo(keys.right, 0.1));
    expect(tester.getTopLeft(target).dy, closeTo(keys.top, 0.1));
    // 走路的範圍、膠囊在哪照鍵帽列量。
    final host = pet.host.currentContext!.findRenderObject()! as RenderBox;
    expect(host.size.width * 14 / 13, closeTo(640, 0.1));
    await _finish(tester, server);
  });
}
