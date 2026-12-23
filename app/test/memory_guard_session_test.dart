// 記憶體保護會話端對端測試（獨立檔案，避免 `HttpOverrides.global` 影響 test/memory_guard_test.dart 的合併編譯執行）。
// 驗證補讀、短橫線事件更新同事故不重複與不倒退、點「将说明加入草稿」填入輸入框且串流零次 submit。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/backend_info.dart';
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/pages/session/memory_guard_card.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/workspace.dart' show WorkspacePage;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/session_requests.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'settings_test.dart' show FakeApi, FakeWorkspace, fakeInfo;
import 'test_now.dart';

int get _now => testNow;

class _SessionSpace extends ServerSpace {
  _SessionSpace(String address, this.fake, {required BackendInfo info})
    : super(Server(id: 'local', name: '本机', address: address, token: 't')) {
    projects = const [Project(id: 'p1', name: 'Tap-Code', path: '/srv/tap')];
    this.info = info;
  }

  final FakeApi fake;

  @override
  Api get api => fake;
}

Session _demoSession() => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '数据分析脚本排查',
  'name': '数据分析脚本排查',
  'topic': '数据分析脚本排查',
  'agent': 'claude',
  'executable': '/usr/local/bin/claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
});

Future<({HttpServer server, List<int> granted, List<Map<String, dynamic>> submits})> _serveStream(
  WidgetTester tester,
) async {
  final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
  final granted = <int>[];
  final submits = <Map<String, dynamic>>[];
  server.listen((request) async {
    final socket = await WebSocketTransformer.upgrade(request);
    socket.listen((data) {
      if (data is! String) return;
      final message = jsonDecode(data) as Map<String, dynamic>;
      if (message['type'] == 'auth') {
        socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 0}));
        socket.add(jsonEncode({'type': 'size', 'cols': 120, 'rows': 36}));
        socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
        socket.add(jsonEncode({'type': 'status', 'status': 'running'}));
        granted.add(1);
        return;
      }
      if (message['type'] == 'submit') {
        submits.add(message);
      }
    });
  });
  return (server: server, granted: granted, submits: submits);
}

void main() {
  testWidgets('SessionScreen 端對端：同事故更新不倒退，點将说明加入草稿填入輸入框且串流零次 submit', (tester) async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevOverrides);
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final (:server, :granted, :submits) = await _serveStream(tester);
    final api = FakeApi()
      ..extra = (method, path, body) {
        if (method == 'GET' && path == '/sessions/s1/memory-guard') {
          return {
            'incidents': [
              {
                'incidentId': 'inc-e2e',
                'sessionId': 's1',
                'sessionTitle': '数据分析脚本排查',
                'at': _now - 10000,
                'updatedAt': _now - 9000,
                'outcome': 'signaled',
                'processName': 'python3',
                'rssBytes': 1.6 * 1024 * 1024 * 1024,
                'triggerReason': 'low_available',
                'availableBytes': 320 * 1024 * 1024,
                'thresholdBytes': 475 * 1024 * 1024,
                'action': 'term_sent',
              },
            ],
          };
        }
        if (method == 'GET' && path == '/sessions/s1/transcript') {
          return {'available': true, 'agentSessionId': 'c1', 'start': 0, 'cursor': 0, 'more': false, 'events': []};
        }
        if (method == 'GET' && path == '/sessions/s1/commands') return {'commands': []};
        if (method == 'GET' && path == '/sessions/s1/git') return {'repo': false};
        return null;
      };

    final info = BackendInfo.fromJson(fakeInfo(capabilities: {'memoryGuard': true}));
    final space = _SessionSpace('http://127.0.0.1:${server.port}', api, info: info);
    final prefs = Prefs.memory();
    addTearDown(() async {
      space.dispose();
      prefs.dispose();
      await server.close(force: true);
    });

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
        builder: (context, body) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: body!),
        ),
        home: SessionScreen(
          session: _demoSession(),
          space: space,
          now: _now,
          waiting: 0,
          visible: true,
          onMenu: () {},
          onMissing: (_) {},
          prefs: prefs,
        ),
      ),
    );

    // 輪詢等待串流完成登入且卡片取得輸入權（上限 3 秒，避免固定短等待造成偶發失敗）。
    var ready = false;
    for (var i = 0; i < 300; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
      if (granted.isNotEmpty && find.byType(MemoryGuardCard).evaluate().isNotEmpty) {
        final card = tester.widget<MemoryGuardCard>(find.byType(MemoryGuardCard));
        if (card.online && card.canInput) {
          ready = true;
          break;
        }
      }
    }
    expect(ready, isTrue, reason: '等待串流在線並取得輸入權逾時');

    // 1. 補讀到 signaled 並顯示卡片，展開詳情。
    expect(find.byType(MemoryGuardCard), findsOneWidget);
    expect(find.text('已请求结束 python3，尚未确认退出。'), findsOneWidget);
    await tester.tap(find.text('查看详情'));
    await tester.pump();
    expect(find.text('收起详情'), findsOneWidget);

    // 2. 收到短橫線事件更新為 killed：同一張卡、不重複、展開狀態保留。
    space.applyMemoryGuardEvent({
      'type': 'memory-guard',
      'incident': {
        'incidentId': 'inc-e2e',
        'sessionId': 's1',
        'at': _now - 10000,
        'updatedAt': _now - 2000,
        'outcome': 'killed',
        'processName': 'python3',
        'rssBytes': 1.6 * 1024 * 1024 * 1024,
        'action': 'term_exited',
      },
    });
    await tester.pump();
    expect(find.byType(MemoryGuardCard), findsOneWidget);
    expect(find.text('内存不足，已结束 python3（当时占用 1.6 GB）。会话仍在运行。'), findsOneWidget);
    expect(find.text('收起详情'), findsOneWidget);

    // 3. 收到舊快照 signaled：不倒退回 signaled。
    space.applyMemoryGuardEvent({
      'type': 'memory-guard-incidents',
      'incidents': [
        {
          'incidentId': 'inc-e2e',
          'sessionId': 's1',
          'at': _now - 10000,
          'updatedAt': _now - 8000,
          'outcome': 'signaled',
          'processName': 'python3',
        },
      ],
    });
    await tester.pump();
    expect(find.text('内存不足，已结束 python3（当时占用 1.6 GB）。会话仍在运行。'), findsOneWidget);

    // 4. 點「将说明加入草稿」：真正填入輸入框，且串流未送出任何 submit。
    await tester.tap(find.text('将说明加入草稿'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final editable = tester.state<EditableTextState>(
      find.descendant(of: find.byType(Composer), matching: find.byType(EditableText)),
    );
    expect(editable.textEditingValue.text, contains('[内存保护说明] 内存不足，已结束 python3'));
    expect(submits, isEmpty);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('WorkspacePage 頁內提示：其他會話收到事故彈出提示、同會話不提示、同事故不重複與點擊跳轉至卡片', (tester) async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevOverrides);
    addTearDown(SessionRequests.instance.reset);
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final (:server, granted: _, submits: _) = await _serveStream(tester);
    final api = FakeApi()
      ..extra = (method, path, body) {
        if (method == 'GET' && RegExp(r'^/sessions/[^/]+/memory-guard$').hasMatch(path)) {
          return {'incidents': const <Object?>[]};
        }
        if (method == 'GET' && RegExp(r'^/sessions/[^/]+/transcript$').hasMatch(path)) {
          return {'available': true, 'agentSessionId': 'c1', 'start': 0, 'cursor': 0, 'more': false, 'events': []};
        }
        if (method == 'GET' && RegExp(r'^/sessions/[^/]+/commands$').hasMatch(path)) return {'commands': []};
        if (method == 'GET' && RegExp(r'^/sessions/[^/]+/git$').hasMatch(path)) return {'repo': false};
        return null;
      };

    final servers = Servers(MemoryStore());
    final workspace = _ToastWorkspace(
      servers,
      address: 'http://127.0.0.1:${server.port}',
      mine: api,
      info: BackendInfo.fromJson(fakeInfo(capabilities: {'memoryGuard': true})),
    );
    final s1 = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '主任务会话',
      'name': '主任务会话',
      'agent': 'claude',
      'executable': '/usr/local/bin/claude',
      'createdAt': 2,
      'status': 'running',
      'cli': {'state': 'idle', 'since': 2},
    });
    final s2 = Session.fromJson({
      'id': 's2',
      'projectId': 'p1',
      'title': '数据分析脚本',
      'name': '数据分析脚本',
      'agent': 'claude',
      'executable': '/usr/local/bin/claude',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'idle', 'since': 1},
    });
    workspace.space
      ..projects = const [Project(id: 'p1', name: 'Tap-Code', path: '/srv/tap')]
      ..sessions = [s1, s2];

    final prefs = Prefs.memory()..lastSession = 's1';
    addTearDown(() async {
      workspace.dispose();
      prefs.dispose();
      await server.close(force: true);
    });

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
        builder: (context, body) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: body!),
        ),
        home: WorkspacePage(workspace: workspace, prefs: prefs),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 1. 正在看 s1 時收到 s1 的即時事故：不彈出頁內提示（卡片已在對話內）。
    workspace.space.applyMemoryGuardEvent({
      'type': 'memory-guard',
      'incident': {
        'incidentId': 'inc-s1',
        'sessionId': 's1',
        'sessionTitle': '主任务会话',
        'at': _now - 5000,
        'outcome': 'killed',
        'processName': 'node',
      },
    });
    await tester.pump();
    expect(find.byKey(const ValueKey('memory-guard-toast:inc-s1')), findsNothing);

    // 2. 收到初始快照 memory-guard-incidents（歷史事故）：不彈出頁內提示。
    workspace.space.applyMemoryGuardEvent({
      'type': 'memory-guard-incidents',
      'incidents': [
        {
          'incidentId': 'inc-snap',
          'sessionId': 's2',
          'sessionTitle': '数据分析脚本',
          'at': _now - 60000,
          'outcome': 'killed',
          'processName': 'ruby',
        },
      ],
    });
    await tester.pump();
    expect(find.byKey(const ValueKey('memory-guard-toast:inc-snap')), findsNothing);

    // 3. 其他會話 s2 收到即時 signaled 事故：彈出頁內提示，重複 signaled 不再彈第二張。
    workspace.space.applyMemoryGuardEvent({
      'type': 'memory-guard',
      'incident': {
        'incidentId': 'inc-s2',
        'sessionId': 's2',
        'sessionTitle': '数据分析脚本',
        'at': _now - 3000,
        'outcome': 'signaled',
        'processName': 'python3',
      },
    });
    await tester.pump();
    expect(find.byKey(const ValueKey('memory-guard-toast:inc-s2')), findsOneWidget);
    expect(find.text('内存保护 · 数据分析脚本'), findsOneWidget);
    expect(find.text('已请求结束 python3，尚未确认退出。'), findsOneWidget);

    workspace.space.applyMemoryGuardEvent({
      'type': 'memory-guard',
      'incident': {
        'incidentId': 'inc-s2',
        'sessionId': 's2',
        'sessionTitle': '数据分析脚本',
        'at': _now - 3000,
        'updatedAt': _now - 2000,
        'outcome': 'signaled',
        'processName': 'python3',
        'action': 'kill_sent',
      },
    });
    await tester.pump();
    expect(find.byKey(const ValueKey('memory-guard-toast:inc-s2')), findsOneWidget);

    // 關掉第一張提示，推進到終態 killed -> 再提示一次。
    await tester.pump(const Duration(milliseconds: 250));
    final closeBtn = find.descendant(
      of: find.byKey(const ValueKey('memory-guard-toast:inc-s2')),
      matching: find.byWidgetPredicate((w) => w is Semantics && w.properties.label == '关闭提示'),
    );
    await tester.tap(closeBtn);
    await tester.pump();
    expect(find.byKey(const ValueKey('memory-guard-toast:inc-s2')), findsNothing);

    workspace.space.applyMemoryGuardEvent({
      'type': 'memory-guard',
      'incident': {
        'incidentId': 'inc-s2',
        'sessionId': 's2',
        'sessionTitle': '数据分析脚本',
        'at': _now - 3000,
        'updatedAt': _now - 500,
        'outcome': 'killed',
        'processName': 'python3',
        'rssBytes': 1.6 * 1024 * 1024 * 1024,
        'action': 'term_exited',
      },
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('memory-guard-toast:inc-s2')), findsOneWidget);
    expect(find.text('内存不足，已结束 python3（当时占用 1.6 GB）。会话仍在运行。'), findsOneWidget);

    // 4. 點擊「查看」跳轉至 s2 並消費捲動至該事故卡片。
    await tester.tap(find.text('查看'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byKey(const ValueKey('memory-guard-toast:inc-s2')), findsNothing);
    expect(prefs.lastSession, 's2');
    expect(SessionRequests.instance.memoryGuardOf('s2'), isNull);
    expect(
      find.descendant(of: find.byType(MemoryGuardCard), matching: find.text('内存不足，已结束 python3（当时占用 1.6 GB）。会话仍在运行。')),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });
}

class _ToastWorkspace extends FakeWorkspace {
  _ToastWorkspace(super.servers, {required String address, required this.mine, required BackendInfo info}) {
    space
      ..server = Server(id: 'local', name: '本机', address: address, token: 't')
      ..info = info
      ..onMemoryGuardLive = emitMemoryGuardLive;
  }

  final FakeApi mine;

  @override
  FakeApi get api => mine;

  @override
  List<Session> get sessions => space.sessions;

  @override
  bool get settled => true;
}
