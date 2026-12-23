// WebSocket 推送替代輪詢測試：
// 驗證 resources（概覽/詳情按需訂閱與降級）、servers（工作區與快照）、update 與 parsers 推送模式。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart' show Session;
import 'package:tap_code/logic/cli_menu.dart';
import 'package:tap_code/logic/servers.dart';
import 'package:tap_code/pages/compare_sheet.dart';
import 'package:tap_code/pages/machine_sheet.dart';
import 'package:tap_code/pages/session/pull_request.dart';
import 'package:tap_code/pages/settings/account_switch.dart';
import 'package:tap_code/pages/settings/agent_install.dart';
import 'package:tap_code/pages/settings/agent_scope.dart';
import 'package:tap_code/pages/settings/agent_version.dart';
import 'package:tap_code/pages/settings/logs_page.dart';
import 'package:tap_code/pages/settings/notify_channels.dart';
import 'package:tap_code/pages/settings/server_settings.dart';
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/pages/settings/update_page.dart';
import 'package:tap_code/state/cli_menu_controller.dart';
import 'package:tap_code/state/notice_feeds.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';

import 'login_test.dart' show phone;
import 'pages_fakes.dart';
import 'settings_test.dart' show FakeApi, FakeSpace;

class _PushableSpace extends FakeSpace {
  _PushableSpace(super.api);

  final sent = <Map<String, Object?>>[];
  final _pushListeners = <void Function(Map<String, dynamic>)>[];

  @override
  void listen(void Function(Map<String, dynamic> message) listener) => _pushListeners.add(listener);

  @override
  void unlisten(void Function(Map<String, dynamic> message) listener) => _pushListeners.remove(listener);

  @override
  void send(Map<String, Object?> message) => sent.add(message);

  void emit(Map<String, dynamic> message) {
    for (final listener in [..._pushListeners]) {
      listener(message);
    }
  }
}

class _IsolatedWorkspace extends Workspace {
  _IsolatedWorkspace() : super(Servers(MemoryStore()));

  final api = FakeApi();
  late final space = _PushableSpace(api);

  @override
  List<ServerSpace> get spaces => [space];

  @override
  List<ServerSpace> get relays => const [];

  @override
  List<Session> get sessions => const [];

  @override
  Future<void> reloadServers() async {}
}

Future<void> _until(bool Function() ready) async {
  for (var i = 0; i < 200 && !ready(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  expect(ready(), isTrue);
}

class _CountingApi extends Api {
  _CountingApi(this.onGet) : super('http://127.0.0.1:9', 'token');

  final Object? Function(String path) onGet;
  final requests = <String>[];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    requests.add('GET $path');
    return onGet(path) as T;
  }
}

/// 「版本与更新」切到「执行内核」標籤頁。
Future<void> openCoreTab(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('update-tab:core')));
  await tester.pumpAndSettle();
}

void main() {
  test('事件連線推送 resources、servers、update 與 parsers 並接管輪詢', () async {
    final savedOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    final backend = await HttpServer.bind('127.0.0.1', 0);
    final httpPaths = <String>[];
    final wsReceived = <Map<String, dynamic>>[];
    WebSocket? hostSocket;

    backend.listen((request) async {
      final path = request.uri.path;
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        final socket = await WebSocketTransformer.upgrade(request);
        if (path == '/api/v1/events') hostSocket = socket;
        socket.listen((raw) {
          final msg = jsonDecode(raw as String) as Map<String, dynamic>;
          wsReceived.add(msg);
          if (msg['type'] == 'auth') {
            socket.add(jsonEncode({'type': 'sessions', 'sessions': const []}));
            socket.add(
              jsonEncode({
                'type': 'servers',
                'servers': [
                  {'id': 'srv1', 'name': '构建机', 'url': 'http://127.0.0.1:9/', 'state': 'disconnected'},
                  {
                    'id': 'pair1',
                    'name': '配对中',
                    'url': 'http://127.0.0.1:8/',
                    'state': 'pairing',
                    'pairing': {'check': '1234', 'expiresAt': 9999999999999},
                  },
                ],
              }),
            );
            socket.add(
              jsonEncode({
                'type': 'update',
                'summary': {
                  'available': true,
                  'version': '0.1.0-preview.10',
                  'latest': {'version': '0.1.0-preview.11', 'newer': true, 'size': 2048},
                  'download': {'state': 'idle'},
                  'job': null,
                  'migrate': false,
                },
              }),
            );
            socket.add(
              jsonEncode({
                'type': 'parsers',
                'parsers': [
                  {
                    'agent': 'claude',
                    'version': 7,
                    'at': 123456,
                    'unknown': [
                      {'name': 'mystery_event', 'lines': 2},
                    ],
                  },
                ],
              }),
            );
          } else if (msg['type'] == 'usage-today' && msg['on'] == true) {
            socket.add(
              jsonEncode({
                'type': 'usage-today',
                'tz': msg['tz'],
                'report': {
                  'totals': {'cost': 3.25},
                },
              }),
            );
          } else if (msg['type'] == 'resources' && msg['on'] == true) {
            final detail = msg['detail'] == true;
            socket.add(
              jsonEncode({
                'type': 'resources',
                'detail': detail,
                'data': {
                  'at': 1000,
                  'cores': 4,
                  'cpu': detail ? 55.0 : 22.0,
                  'memory': {'total': 1024, 'used': 512},
                  if (detail) 'sessions': const [],
                  if (detail) 'leftovers': const [],
                  if (detail) 'reaped': const [],
                },
              }),
            );
          }
        });
        return;
      }

      httpPaths.add('${request.method} $path');
      Object? body = <String, Object?>{};
      if (path == '/api/v1/info') {
        body = {
          'backendId': 'local',
          'host': 'dev-box',
          'agents': const [],
          'capabilities': {
            'wsResources': true,
            'wsServers': true,
            'wsUpdate': true,
            'wsParsers': true,
            'wsUsageToday': true,
          },
        };
      } else if (path == '/api/v1/sessions' || path == '/api/v1/projects' || path == '/api/v1/servers') {
        body = const [];
      } else if (path == '/api/v1/teams') {
        body = {'teams': const []};
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
      await request.response.close();
    });

    final servers = Servers(
      MemoryStore([Server(id: 'local', name: '本机', address: 'http://127.0.0.1:${backend.port}', token: 't')]),
    );
    final workspace = Workspace(servers);
    try {
      await servers.load();
      await _until(() => workspace.spaces.isNotEmpty && workspace.spaces.first.link == Link.online);
      final host = workspace.spaces.first;
      await _until(() => host.wsResources && host.wsServers && host.wsUpdate && host.wsParsers);

      // servers 推送同步到工作區（排除 pairing）與完整快照（保留 pairing）。
      await _until(() => workspace.relays.length == 1 && (host.remoteSnapshots.value?.length ?? 0) == 2);
      expect(workspace.relays.single.relay, 'srv1');
      expect(host.remoteSnapshots.value!.any((s) => s.id == 'pair1' && s.state == 'pairing'), isTrue);

      // update 與 parsers 已由 WS 接管，加入監聽不應發起 HTTP 輪詢。
      final updateFeed = updateFeedOf(host.api, backendId: host.server.id);
      final parserFeed = parserFeedOf(host.api);
      expect(updateFeed.wsMode, isTrue);
      expect(parserFeed.wsMode, isTrue);
      expect(updateFeed.summary?.latest?.version, '0.1.0-preview.11');
      expect(parserFeed.briefs?.single.unknown, ['mystery_event']);
      void noop() {}
      updateFeed.addListener(noop);
      parserFeed.addListener(noop);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(httpPaths.where((p) => p.contains('/system/update/summary') || p.contains('/parsers')), isEmpty);
      updateFeed.removeListener(noop);
      parserFeed.removeListener(noop);

      // 驗證 resources 按需訂閱：summary → 升級 detail → 降回 summary → 退訂。
      final stopSummary = host.watchMachine();
      await _until(() => host.machine.value?['cpu'] == 22.0);
      expect(httpPaths.where((p) => p.contains('/system/resources')), isEmpty);

      final stopDetail = host.watchMachineDetail();
      await _until(() => host.machineDetail.value?['cpu'] == 55.0);
      expect(host.machine.value?['cpu'], 55.0);

      stopDetail();
      await _until(
        () =>
            wsReceived.any((m) => m['type'] == 'resources' && m['on'] == true && m['detail'] == false) &&
            wsReceived.lastWhere((m) => m['type'] == 'resources')['detail'] == false,
      );

      stopSummary();
      await _until(() => wsReceived.lastWhere((m) => m['type'] == 'resources')['on'] == false);

      // 驗證 usage-today 按需訂閱與退訂，且零 /usage HTTP 輪詢。
      final stopUsage = host.watchUsage();
      await _until(() => (host.usageToday.value?['totals'] as Map?)?['cost'] == 3.25);
      expect(httpPaths.where((p) => p.contains('/usage')), isEmpty);
      stopUsage();
      await _until(() => wsReceived.lastWhere((m) => m['type'] == 'usage-today')['on'] == false);

      // 動態推送 update 下載進度，監聽者立即收到且無 HTTP 請求。
      var updateHits = 0;
      void onUpdate() => updateHits++;
      updateFeed.addListener(onUpdate);
      hostSocket!.add(
        jsonEncode({
          'type': 'update',
          'summary': {
            'available': true,
            'version': '0.1.0-preview.10',
            'latest': {'version': '0.1.0-preview.11', 'newer': true, 'size': 2048},
            'download': {'state': 'running', 'version': '0.1.0-preview.11', 'received': 1024, 'total': 2048},
            'job': null,
            'migrate': false,
          },
        }),
      );
      await _until(() => updateHits > 0 && updateFeed.summary?.download.received == 1024);
      updateFeed.removeListener(onUpdate);
    } finally {
      workspace.dispose();
      await backend.close(force: true);
      HttpOverrides.global = savedOverrides;
    }
  });

  test('UpdateFeed 與 ParserFeed 在舊後端未啟用 wsMode 時照常走 HTTP 降級', () async {
    final api = _CountingApi((path) {
      if (path == '/system/update/summary') {
        return {'available': false};
      }
      if (path == '/parsers') {
        return [
          {'agent': 'codex', 'version': 2, 'at': 10, 'unknown': const []},
        ];
      }
      return <String, Object?>{};
    });
    final update = UpdateFeed(api, backendId: 'b1');
    final parser = ParserFeed(api);
    void noop() {}
    update.addListener(noop);
    parser.addListener(noop);
    await _until(() => update.summary != null && parser.briefs != null);
    expect(api.requests, containsAll(['GET /system/update/summary', 'GET /parsers']));

    // 收到一次推送後轉為 wsMode，停用後續定時輪詢。
    update.applyPush({
      'available': true,
      'download': {'state': 'idle'},
    });
    parser.applyPush(const []);
    expect(update.wsMode, isTrue);
    expect(parser.wsMode, isTrue);

    update.removeListener(noop);
    parser.removeListener(noop);
    update.dispose();
    parser.dispose();
  });

  testWidgets('MachineSheet 在支援 wsResources 時零 HTTP 輪詢並隨推送即時更新', (tester) async {
    final api = PagesApi({
      'GET /info': (uri, body) => {'host': 'ws-box'},
    });
    final workspace = PagesWorkspace(api, sessions: [pagesSession('s1')]);
    workspace.space.capabilities = {'wsResources': true};
    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(
        Opener(
          open: (context) =>
              showMachineSheet(context, space: workspace.space, sessions: () => workspace.sessions, onOpen: (_) {}),
        ),
        Brightness.light,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 不應請求 /system/resources?detail=true。
    expect(api.requests.where((call) => call.$2.startsWith('/system/resources')), isEmpty);
    expect(find.text('正在测量…'), findsOneWidget);

    // 模擬 WS 推來資源詳情快照，畫面立即更新。
    workspace.space.machineDetail.value = {
      'at': 1700000000000,
      'cores': 8,
      'cpu': 41.5,
      'load': [1.0, 0.8, 0.6],
      'memory': {'total': 16 * 1024 * 1024 * 1024, 'used': 8 * 1024 * 1024 * 1024},
      'sessions': const [],
      'leftovers': const [],
      'reaped': const [],
    };
    await tester.pump();
    expect(find.text('42%'), findsOneWidget);
    expect(find.text('8 核 · 负载 1.00 0.80 0.60'), findsOneWidget);
    expect(api.requests.where((call) => call.$2.startsWith('/system/resources')), isEmpty);

    await tester.pumpWidget(const SizedBox());
    workspace.dispose();
  });

  testWidgets('UpdatePage 在支援 wsUpdate 時不啟動下載輪詢並即時反映推送進度', (tester) async {
    const root = Server(id: 'b1', name: '本机', address: 'http://fake', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    final workspace = _IsolatedWorkspace();
    workspace.spaces.first.capabilities = {'wsUpdate': true};
    workspace.api.extra = (method, path, body) {
      if (path == '/info') return {'backendId': 'b1', 'host': 'local-host'};
      if (path == '/system/update') {
        return {
          'available': true,
          'canRestart': true,
          'channel': 'preview',
          'installed': {'version': '0.1.0-preview.10', 'server': '10'},
          'latest': {'version': '0.1.0-preview.11', 'newer': true, 'size': 4 * 1024 * 1024},
          'download': {
            'state': 'running',
            'version': '0.1.0-preview.11',
            'received': 1 * 1024 * 1024,
            'total': 4 * 1024 * 1024,
          },
          'job': null,
        };
      }
      return null;
    };
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: const SingleChildScrollView(child: UpdatePage()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);

      final initialReads = workspace.api.requests.where((r) => r.$1 == 'GET' && r.$2 == '/system/update').length;
      expect(initialReads, 1);
      expect(find.text('正在下载 1.0 MB / 4.0 MB'), findsOneWidget);

      // 經過 3 秒不應觸發舊的 1 秒 HTTP 輪詢。
      await tester.pump(const Duration(seconds: 3));
      expect(workspace.api.requests.where((r) => r.$1 == 'GET' && r.$2 == '/system/update').length, 1);

      // 模擬 WS 推來下載進度更新（3.0 MB / 4.0 MB），零 HTTP 請求即刷新。
      final feed = updateFeedOf(workspace.spaces.first.api, backendId: root.id);
      feed.applyPush({
        'available': true,
        'version': '0.1.0-preview.10',
        'latest': {'version': '0.1.0-preview.11', 'newer': true, 'size': 4 * 1024 * 1024},
        'download': {
          'state': 'running',
          'version': '0.1.0-preview.11',
          'received': 3 * 1024 * 1024,
          'total': 4 * 1024 * 1024,
        },
        'job': null,
        'migrate': false,
      });
      await tester.pump();
      expect(find.text('正在下载 3.0 MB / 4.0 MB'), findsOneWidget);
      expect(workspace.api.requests.where((r) => r.$1 == 'GET' && r.$2 == '/system/update').length, 1);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('ServerSettings 配對在支援 wsServers 時零輪詢並隨推送完成', (tester) async {
    const root = Server(id: 'b1', name: '本机', address: 'http://fake', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    final workspace = _IsolatedWorkspace();
    workspace.spaces.first.capabilities = {'wsServers': true};
    workspace.api.extra = (method, path, body) {
      if (method == 'POST' && path == '/servers') {
        return {
          'id': 'p99',
          'url': 'https://box.example.com/',
          'pairing': {'check': '4829', 'by': '远程主机', 'expiresAt': 9999999999999, 'error': null},
        };
      }
      return null;
    };
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: const SingleChildScrollView(child: ServerSettings()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('添加服务器'));
      await tester.pumpAndSettle();

      // 預設為訪問令牌模式，切至配對碼驗證原有 WS 推播配對流程。
      await tester.tap(find.text('8 位配对码'));
      await tester.pumpAndSettle();

      final fields = find.byType(EditableText);
      await tester.enterText(fields.at(0), 'https://box.example.com');
      await tester.enterText(fields.at(1), 'ABCD-2345');
      await tester.pump();
      await tester.tap(find.text('连接'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('4829'), findsOneWidget);
      // 等待 4 秒不應觸發每 1.5 秒一次的 GET /servers/p99 輪詢。
      await tester.pump(const Duration(seconds: 4));
      expect(workspace.api.requests.where((r) => r.$1 == 'GET' && r.$2 == '/servers/p99'), isEmpty);

      // 模擬 WS 推來配對完成狀態，畫面即時切換至「已连接」。
      workspace.spaces.first.remoteSnapshots.value = [
        const RemoteServer(id: 'p99', name: '远程主机', url: 'https://box.example.com/', state: 'online'),
      ];
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('已连接「远程主机」。'), findsOneWidget);
      expect(workspace.api.requests.where((r) => r.$1 == 'GET' && r.$2 == '/servers/p99'), isEmpty);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('ServerSettings 添加服务器預設支援訪問憑證直接連線，不需配對碼與輪詢', (tester) async {
    const root = Server(id: 'b1', name: '本机', address: 'http://fake', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    final workspace = _IsolatedWorkspace();
    workspace.spaces.first.capabilities = {'wsServers': true};
    Object? postedBody;
    workspace.api.extra = (method, path, body) {
      if (method == 'POST' && path == '/servers') {
        postedBody = body;
        return {'id': 's-tok', 'name': '测试主机', 'url': 'https://box.example.com/', 'state': 'online'};
      }
      return null;
    };
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: const SingleChildScrollView(child: ServerSettings()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('添加服务器'));
      await tester.pumpAndSettle();

      expect(find.text('访问令牌'), findsAtLeastNWidgets(1));
      final fields = find.byType(EditableText);
      await tester.enterText(fields.at(0), 'https://box.example.com');
      await tester.enterText(fields.at(1), 'tok-secret-123');
      await tester.pump();
      await tester.tap(find.text('连接'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(postedBody, {'url': 'https://box.example.com', 'token': 'tok-secret-123'});
      expect(find.text('已连接「测试主机」。'), findsOneWidget);
      expect(workspace.api.requests.where((r) => r.$1 == 'GET' && r.$2 == '/servers/s-tok'), isEmpty);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('LogsPage 在支援 wsLogs 時零 3 秒輪詢並即時追加推送日誌', (tester) async {
    const root = Server(id: 'b1', name: '本机', address: 'http://fake', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    final workspace = _IsolatedWorkspace();
    workspace.space.capabilities = {'wsLogs': true};
    workspace.api.extra = (method, path, body) {
      if (path.startsWith('/logs')) {
        return {
          'entries': [
            {'seq': 10, 'at': 1700000000000, 'level': 'info', 'source': 'server', 'message': '初始日志'},
          ],
        };
      }
      return null;
    };
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: const SingleChildScrollView(child: LogsPage()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('初始日志'), findsOneWidget);
      expect(workspace.api.requests.where((r) => r.$2.startsWith('/logs')), hasLength(1));
      expect(workspace.space.sent.any((m) => m['type'] == 'logs' && m['on'] == true && m['after'] == 10), isTrue);

      // 經過 7 秒不應觸發舊的 3 秒輪詢。
      await tester.pump(const Duration(seconds: 7));
      expect(workspace.api.requests.where((r) => r.$2.startsWith('/logs')), hasLength(1));

      // 模擬 WS 推來新日誌，畫面立即顯示。
      workspace.space.emit({
        'type': 'logs',
        'entries': [
          {'seq': 11, 'at': 1700000001000, 'level': 'warn', 'source': 'server', 'message': '实时推送日志条目'},
        ],
      });
      await tester.pump();
      expect(find.text('实时推送日志条目'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox());
      expect(workspace.space.sent.any((m) => m['type'] == 'logs' && m['on'] == false), isTrue);
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('NotifyChannels 在支援 wsChannels 時零 10 秒輪詢並即時同步清單', (tester) async {
    const root = Server(id: 'b1', name: '本机', address: 'http://fake', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    final workspace = _IsolatedWorkspace();
    workspace.space.capabilities = {'wsChannels': true};
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: const SingleChildScrollView(child: NotifyChannels()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(workspace.space.sent.any((m) => m['type'] == 'channels' && m['on'] == true), isTrue);
      final before = workspace.api.requests.where((r) => r.$2 == '/push/channels').length;
      await tester.pump(const Duration(seconds: 25));
      expect(workspace.api.requests.where((r) => r.$2 == '/push/channels').length, before);

      workspace.space.emit({
        'type': 'channels',
        'channels': [
          {
            'id': 'c1',
            'name': '推送钉钉渠道',
            'kind': 'webhook',
            'format': 'dingtalk',
            'host': 'oapi.dingtalk.com',
            'enabled': true,
            'hasSecret': false,
            'createdAt': 1700000000000,
          },
        ],
      });
      await tester.pump();
      expect(find.text('推送钉钉渠道'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox());
      expect(workspace.space.sent.any((m) => m['type'] == 'channels' && m['on'] == false), isTrue);
      controller.dispose();
      workspace.dispose();
    }
  });

  test('AccountSwitchRun 在支援 wsAccountSwitch 時透過事件連線更新進度且不輪詢', () async {
    final api = _CountingApi((_) => <String, Object?>{});
    final space = _PushableSpace(FakeApi())..capabilities = {'wsAccountSwitch': true};
    var switched = false;
    var wentMissing = false;
    final run = AccountSwitchRun(
      api: AccountApi(api, 'agy'),
      space: space,
      agentId: 'agy',
      onSwitched: () => switched = true,
      onMissing: () => wentMissing = true,
    );
    await run.resume('op-1');
    expect(api.requests, isEmpty);
    expect(
      space.sent.any(
        (m) => m['type'] == 'account-switch' && m['on'] == true && m['agent'] == 'agy' && m['operationId'] == 'op-1',
      ),
      isTrue,
    );

    space.emit({
      'type': 'account-switch',
      'agent': 'agy',
      'operationId': 'op-1',
      'progress': {
        'operationId': 'op-1',
        'phase': 'committed',
        'slotStatus': 'switched',
        'activeAccountId': 'acc-2',
        'sessions': const [],
      },
    });
    expect(switched, isTrue);
    expect(run.state?.done, isTrue);
    expect(space.sent.last['on'], isFalse);

    // 另一筆操作不存在時觸發 onMissing。
    final run2 = AccountSwitchRun(
      api: AccountApi(api, 'agy'),
      space: space,
      agentId: 'agy',
      onMissing: () => wentMissing = true,
    );
    await run2.resume('op-gone');
    space.emit({'type': 'account-switch', 'agent': 'agy', 'operationId': 'op-gone', 'missing': true});
    expect(wentMissing, isTrue);
    expect(run2.missing, isTrue);

    run.dispose();
    run2.dispose();
    space.dispose();
  });

  testWidgets('CompareSheet 在支援 wsWorktreeChanges 時改用 follow 推送且零 5 秒輪詢', (tester) async {
    final api = FakeApi();
    final space = _PushableSpace(api)..capabilities = {'wsWorktreeChanges': true};
    final session = Session.fromJson({
      'id': '11111111-1111-1111-1111-111111111111',
      'projectId': 'p1',
      'title': '方案 A',
      'agent': 'claude',
      'createdAt': 1700000000000,
      'status': 'running',
      'cli': {'state': 'busy', 'since': 1700000000000},
      'compare': {'id': 'g1', 'plan': 'A', 'plans': 2},
      'worktree': {
        'name': 'plan-a',
        'branch': 'tap/plan-a',
        'base': 'main',
        'path': '/tmp/wt-a',
        'baseCommit': 'abc1234',
      },
    });
    space.sessions = [session];
    try {
      await phone1x(tester);
      await tester.pumpWidget(
        pagesApp(
          CompareSheet(
            space: space,
            group: 'g1',
            activeId: session.id,
            onOpen: (_) {},
            onChanges: (_) {},
            onWorktree: (_, _) {},
          ),
          Brightness.light,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(space.sent.any((m) => m['type'] == 'follow' && m['id'] == session.id && m['worktree'] == true), isTrue);
      await tester.pump(const Duration(seconds: 12));
      expect(api.requests.where((r) => r.$2.contains('/worktree/changes')), isEmpty);

      space.emit({
        'type': 'worktree-changes',
        'id': session.id,
        'changes': {
          'branch': 'tap/plan-a',
          'base': 'main',
          'ahead': 1,
          'behind': 0,
          'added': 12,
          'deleted': 3,
          'files': [
            {'path': 'lib/demo.dart', 'added': 12, 'deleted': 3, 'status': 'M'},
          ],
        },
      });
      await tester.pump();
      expect(find.textContaining('lib/demo.dart'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox());
      expect(space.sent.any((m) => m['type'] == 'unfollow' && m['id'] == session.id && m['worktree'] == true), isTrue);
      space.dispose();
    }
  });

  testWidgets('VersionSection 與 InstallSection 在支援 wsAgentJobs 時零 1.5 秒輪詢並隨推送完成', (tester) async {
    const root = Server(id: 'b1', name: '本机', address: 'http://fake', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    final workspace = _IsolatedWorkspace();
    workspace.space.capabilities = {'wsAgentJobs': true};
    var statusCalls = 0;
    var installCalls = 0;
    var finished = false;
    workspace.api.extra = (method, path, body) {
      if (path == '/agents/claude/status') {
        statusCalls++;
        return {
          'available': true,
          'updatable': true,
          'version': finished ? '2.2.0' : '2.1.0',
          'update': {
            'running': !finished,
            if (finished) 'ok': true,
            if (finished) 'before': '2.1.0',
            if (finished) 'after': '2.2.0',
            'startedAt': 1000,
            if (finished) 'finishedAt': 2000,
          },
        };
      }
      if (path == '/agents/claude/release') {
        return {'latest': '2.2.0', 'newer': !finished};
      }
      if (path == '/agents/claude/install') {
        installCalls++;
        return {
          'available': false,
          'methods': const [],
          'job': {
            'running': !finished,
            'install': true,
            if (finished) 'ok': true,
            if (finished) 'after': '2.2.0',
            'startedAt': 1000,
            if (finished) 'finishedAt': 2000,
          },
        };
      }
      return null;
    };
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    final scope = AgentScope(controller: controller, id: 'claude');
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: ListenableBuilder(
                listenable: scope,
                builder: (_, _) => Column(
                  children: [
                    VersionSection(scope: scope, onNotes: () {}),
                    InstallSection(scope: scope),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(workspace.space.sent.any((m) => m['type'] == 'agent-jobs' && m['on'] == true), isTrue);
      final statusBefore = statusCalls;
      final installBefore = installCalls;

      // 經過 5 秒不應觸發舊的 1.5 秒 HTTP 輪詢。
      await tester.pump(const Duration(seconds: 5));
      expect(statusCalls, statusBefore);
      expect(installCalls, installBefore);

      // 模擬後端推來任務完成事件：兩者自動退訂並執行一次收尾刷新。
      finished = true;
      workspace.space.emit({
        'type': 'agent-jobs',
        'jobs': {
          'claude': {
            'running': false,
            'install': true,
            'ok': true,
            'before': '2.1.0',
            'after': '2.2.0',
            'startedAt': 1000,
            'finishedAt': 2000,
          },
        },
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(statusCalls, greaterThan(statusBefore));
      expect(installCalls, greaterThan(installBefore));
      expect(workspace.space.sent.any((m) => m['type'] == 'agent-jobs' && m['on'] == false), isTrue);
    } finally {
      await tester.pumpWidget(const SizedBox());
      scope.dispose();
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('PullLoader 在支援 wsPr 時零 HTTP 輪詢且多面板共用引用計數', (tester) async {
    final api = FakeApi();
    final space = _PushableSpace(api)..capabilities = {'wsPr': true};
    const sid = '22222222-2222-2222-2222-222222222222';
    final showSecond = ValueNotifier(true);
    try {
      await phone1x(tester);
      await tester.pumpWidget(
        pagesApp(
          ValueListenableBuilder<bool>(
            valueListenable: showSecond,
            builder: (_, both, _) => Column(
              children: [
                PullLoader(
                  space: space,
                  session: sid,
                  git: null,
                  builder: (_, info, _) => Text('p1:${info?.pr?.number ?? 'none'}:${info?.waitingForRuns ?? false}'),
                ),
                if (both)
                  PullLoader(
                    space: space,
                    session: sid,
                    git: null,
                    builder: (_, info, _) => Text('p2:${info?.pr?.number ?? 'none'}'),
                  ),
              ],
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pump();

      // 兩個 PullLoader 同時掛載同一會話，僅送一次訂閱且零 HTTP 請求。
      expect(space.sent.where((m) => m['type'] == 'pr' && m['on'] == true && m['id'] == sid), hasLength(1));
      expect(api.requests.where((r) => r.$2.contains('/git/pr')), isEmpty);

      // 推來進行中 CI，經過 90 秒不觸發舊的 30 秒 HTTP 輪詢。
      space.emit({
        'type': 'pr',
        'id': sid,
        'info': {
          'available': true,
          'branch': 'feat/demo',
          'pr': {
            'number': 42,
            'title': 'Demo PR',
            'url': 'https://github.com/o/r/pull/42',
            'state': 'open',
            'draft': false,
            'checks': [
              {'name': 'CI', 'state': 'pending'},
            ],
          },
          'checks': const [],
        },
      });
      await tester.pump();
      expect(find.text('p1:42:false'), findsOneWidget);
      expect(find.text('p2:42'), findsOneWidget);

      await tester.pump(const Duration(seconds: 90));
      expect(api.requests.where((r) => r.$2.contains('/git/pr')), isEmpty);

      // 卸載其中一個 PullLoader，尚未送退訂。
      showSecond.value = false;
      await tester.pump();
      expect(space.sent.where((m) => m['type'] == 'pr' && m['on'] == false), isEmpty);

      // 兩個都卸載後才送出退訂。
      await tester.pumpWidget(const SizedBox());
      expect(space.sent.where((m) => m['type'] == 'pr' && m['on'] == false && m['id'] == sid), hasLength(1));
    } finally {
      showSecond.dispose();
      space.dispose();
    }
  });

  test('CliMenuController 提供 changes 時改為事件驅動同步，無變更不掃描終端', () async {
    final notifier = ValueNotifier<int>(0);
    var lineReads = 0;
    var activeItem = 1;
    final io = _EventMenuIO(
      changes: notifier,
      onRead: () {
        lineReads++;
        return ['Select model', '${activeItem == 1 ? '>' : ' '} 1. Opus', '${activeItem == 2 ? '>' : ' '} 2. Sonnet'];
      },
    );
    final controller = CliMenuController(
      io,
      onFallback: (_, _) {},
      onDone: (_, _) {},
      readMenu: (lines) => CliMenu(
        title: lines.first,
        subtitle: '',
        notes: const [],
        hint: '',
        sessionOnly: false,
        items: [
          MenuItem(
            number: 1,
            label: 'Opus',
            description: '',
            selected: lines[1].startsWith('>'),
            current: lines[1].startsWith('>'),
            isDefault: false,
          ),
          MenuItem(
            number: 2,
            label: 'Sonnet',
            description: '',
            selected: lines[2].startsWith('>'),
            current: lines[2].startsWith('>'),
            isDefault: false,
          ),
        ],
      ),
    );
    try {
      expect(controller.adopt(), isTrue);
      final readsAfterAdopt = lineReads;
      // 經過 800ms 且終端無輸出通知，不應有 350ms 週期掃描。
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(lineReads, readsAfterAdopt);

      // 模擬終端更新並觸發事件，經 120ms 防抖後立即同步。
      activeItem = 2;
      notifier.value++;
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(lineReads, readsAfterAdopt + 1);
      final open = controller.state as MenuOpen;
      expect(open.menu.items[1].current, isTrue);
    } finally {
      controller.dispose();
      notifier.dispose();
    }
  });
}

class _EventMenuIO extends MenuIO {
  _EventMenuIO({required this.changes, required this.onRead});

  @override
  final Listenable changes;
  final List<String> Function() onRead;

  @override
  List<String> screen() => onRead();

  @override
  Future<void> send(String data) async {}

  @override
  Future<bool> command(String text) async => true;

  @override
  bool applicationCursor() => false;
}
