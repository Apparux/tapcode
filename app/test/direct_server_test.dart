// 直接連接第二台伺服器（App 才有，lib/state/workspace.dart、lib/state/servers.dart）：
// - 記住的第二台起各一份自己連的工作區，會話與專案標上是哪台的（會話欄各成一組）；同一台也經本機轉發時只列直接的。
// - 斷開與連接記在這台裝置；登入失效時留著那一台、寫「登录已失效」，不回到登入頁；本機連不上時其他台照常可用。
// - 設定的「直接连接服务器」：填網址與訪問憑據登入，存的是這台裝置自己的憑據。
// 用假的後端（HTTP 與 WebSocket）驗證；設定頁其餘的部分在 direct_settings_test.dart。
import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';

import 'direct_settings_test.dart' show nas, openSavedServers;
import 'settings_test.dart' show tapText;

Map<String, Object?> _session(String id, String project) => {
  'id': id,
  'projectId': project,
  'title': id,
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
};

/// 等到條件成立（最多 10 秒）。
Future<void> _until(bool Function() ready) async {
  for (var i = 0; i < 200 && !ready(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  expect(ready(), isTrue);
}

/// 假的後端：自己的 backendId、一個會話與一個專案；[remotes] 是它的「服务器」清單（經它轉發的請求照那台的 ID 回）。
/// [valid] 是認得的憑據（其餘回 401）；記下收到的請求。
class _Backend {
  _Backend(this.id) : valid = {'t-$id'};

  final String id;
  List<Map<String, Object?>> remotes = const [];
  final Set<String> valid;
  final paths = <String>[];
  final sockets = <WebSocket>{};
  VoidCallback? authenticated;
  Completer<void>? holdSessions;
  Completer<void>? holdUpgrade;
  late HttpServer server;

  String get address => 'http://127.0.0.1:${server.port}';

  /// 經這台轉發的那台是誰（它的 /info 回的 backendId）。
  final relayed = <String, String>{};

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Iterable<WebSocket> get openSockets => sockets.where((s) => s.readyState == WebSocket.open && s.closeCode == null);

  void _send(WebSocket socket, Object message) {
    if (socket.readyState != WebSocket.open || socket.closeCode != null) return;
    try {
      socket.add(jsonEncode(message));
    } on StateError {
      // 切換或關閉途中對端已收線時略過。
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    paths.add('${request.method} $path');
    final relay = RegExp(r'^/api/v1/servers/([^/]+)/api/').firstMatch(path)?.group(1);
    final who = relay == null ? id : (relayed[relay] ?? relay);
    if (WebSocketTransformer.isUpgradeRequest(request)) {
      await holdUpgrade?.future;
      final socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen((data) {
        final message = jsonDecode(data as String) as Map;
        if (message['type'] != 'auth') return;
        if (!valid.contains(message['token'])) {
          _send(socket, {'type': 'unauthorized'});
          return;
        }
        authenticated?.call();
        _send(socket, {
          'type': 'sessions',
          'sessions': [_session('$who-1', '$who-p')],
        });
      }, onDone: () => sockets.remove(socket));
      return;
    }
    final token = (request.headers.value('authorization') ?? '').replaceFirst('Bearer ', '');
    request.response.headers.contentType = ContentType.json;
    if (!valid.contains(token)) {
      request.response.statusCode = 401;
      request.response.write(jsonEncode({'error': '访问凭据无效'}));
      await request.response.close();
      return;
    }
    Object? body = <String, Object?>{};
    if (path.endsWith('/sessions')) {
      await holdSessions?.future;
      body = [_session('$who-1', '$who-p')];
    } else if (path.endsWith('/projects')) {
      body = [
        {'id': '$who-p', 'name': 'proj-$who', 'path': '/p'},
      ];
    } else if (path.endsWith('/info')) {
      body = {
        'backendId': who,
        'host': 'host-$who',
        'protocolVersion': 1,
        'version': '0.3.0',
        'system': {'os': 'linux', 'arch': 'x86_64'},
        'capabilities': {'devices': true},
      };
    } else if (path == '/api/v1/servers') {
      body = remotes;
    } else if (path == '/api/v1/devices' && request.method == 'POST') {
      valid.add('dev-$id');
      body = {'id': 'device-$id', 'secret': 'dev-$id'};
    } else if (path.startsWith('/api/v1/devices/') && request.method == 'DELETE') {
      valid.remove('dev-$id');
    }
    request.response.write(jsonEncode(body));
    await request.response.close();
  }

  Server remembered({String? token, String? name}) =>
      Server(id: id, name: name ?? id, address: address, token: token ?? 't-$id');

  Future<void> close() async {
    for (final socket in [...sockets]) {
      await socket.close();
    }
    await server.close(force: true);
  }
}

void main() {
  // 測試的 binding 把 HttpClient 換成一律回 400 的假的：這一檔要真的連到假的後端（第一次呼叫後端之前就要拿掉）。
  setUpAll(() => HttpOverrides.global = null);

  testWidgets('直接连接服务器：填网址与访问凭据登录，记在这台设备；本机与已连接的那台不能再加', (tester) async {
    final backend = _Backend('d9');
    final opened = await openSavedServers(tester, others: const [nas]);
    await tester.runAsync(() async {
      HttpOverrides.global = null;
      await backend.start();
    });
    await tapText(tester, '直接连接服务器');
    expect(find.textContaining('由此设备直接连接目标服务器'), findsOneWidget);
    await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/settings_server_direct_add_light.png'));
    final fields = find.byType(EditableText);
    await tester.enterText(fields.at(0), '127.0.0.1:${backend.server.port}');
    await tester.enterText(fields.at(1), 't-d9');
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('连接').last);
      for (var i = 0; i < 100 && opened.servers.list.length < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    });
    await tester.pumpAndSettle();
    expect(find.text('已保存「host-d9」，在列表中点击即可切换主工作区。'), findsOneWidget);
    // 存的是這台裝置自己的憑據（那台「设备与登录」裡的一台），不是貼上的 token。
    final added = opened.servers.list.last;
    expect((added.id, added.address, added.token, added.device), ('d9', backend.address, 'dev-d9', 'device-d9'));
    await tapText(tester, '完成');
    expect(find.bySemanticsLabel(RegExp(r'^host-d9，直连，')), findsOneWidget);
    expect(backend.paths.any((path) => path.endsWith('/sessions') || path.endsWith('/events')), isFalse);

    // 同一台不能再加一次：寫明原因，不留下多餘的裝置憑據。
    await tapText(tester, '直接连接服务器');
    final again = find.byType(EditableText);
    await tester.enterText(again.at(0), backend.address);
    await tester.enterText(again.at(1), 't-d9');
    await tester.pumpAndSettle();
    final posts = backend.paths.where((path) => path == 'POST /api/v1/devices').length;
    await tester.runAsync(() async {
      await tester.tap(find.text('连接').last);
      for (var i = 0; i < 100 && find.textContaining('无需重复添加').evaluate().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();
    expect(find.text('当前设备已保存「host-d9」，无需重复添加。'), findsOneWidget);
    expect(backend.paths.where((path) => path == 'POST /api/v1/devices').length, posts);
    expect(opened.servers.list.length, 3);
    await tester.runAsync(backend.close);
  });

  group('单一根服务器工作区', () {
    test('移除当前根及重新登录换凭据也先关闭旧连接', () async {
      final a = _Backend('a'), b = _Backend('b');
      await a.start();
      await b.start();
      b.valid.add('fresh');
      final servers = Servers(MemoryStore([a.remembered(), b.remembered()]));
      final workspace = Workspace(servers);
      await servers.load();
      await _until(() => workspace.spaces.single.link == Link.online);
      var unmounts = 0;
      workspace.beforeRootChange = () async => unmounts++;
      b.authenticated = () => expect(a.sockets, isEmpty);
      await servers.remove('a');
      await _until(() => !workspace.switching && workspace.spaces.single.link == Link.online);
      expect(unmounts, 1);
      var newAuth = false;
      b.authenticated = () {
        expect(b.sockets.length, 1);
        newAuth = true;
      };
      await servers.add(b.remembered(token: 'fresh'), remember: true);
      await _until(() => !workspace.switching && newAuth);
      expect(unmounts, 2);
      workspace.dispose();
      await a.close();
      await b.close();
    });

    test('切换等待旧根尚未完成的握手；完成后先关闭且不发送旧根认证', () async {
      final a = _Backend('a')..holdUpgrade = Completer<void>();
      final b = _Backend('b');
      await a.start();
      await b.start();
      final servers = Servers(MemoryStore([a.remembered(), b.remembered()]));
      final workspace = Workspace(servers);
      await servers.load();
      await _until(() => a.paths.contains('GET /api/v1/events'));
      var oldAuth = false;
      a.authenticated = () => oldAuth = true;
      final switching = workspace.switchTo('b');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(b.paths, isEmpty);
      b.authenticated = () => expect(a.openSockets, isEmpty);
      a.holdUpgrade!.complete();
      await switching;
      await _until(() => workspace.spaces.single.link == Link.online);
      await _until(() => a.sockets.isEmpty);
      expect(oldAuth, isFalse);
      workspace.dispose();
      await a.close();
      await b.close();
    });

    test('未选择的服务器不建立连接；确认切换等待卸载并关闭旧根与中转后才连接目标', () async {
      final a = _Backend('a'), b = _Backend('b');
      await a.start();
      await b.start();
      a.remotes = [
        {'id': 'relay', 'name': '中转', 'url': b.address, 'state': 'online'},
      ];
      final servers = Servers(MemoryStore([a.remembered(), b.remembered()]));
      final workspace = Workspace(servers);
      await servers.load();
      await _until(() => workspace.settled && workspace.spaces.every((space) => space.link == Link.online));
      expect(b.paths, isEmpty);
      expect(workspace.directs, isEmpty);
      expect(workspace.sessions.map((s) => s.id), ['a-1', 'relay-1']);
      final unmounted = Completer<void>();
      final switching = workspace.switchTo('b', unmount: () => unmounted.future);
      expect(workspace.switching, isTrue);
      expect(b.paths, isEmpty);
      b.authenticated = () => expect(a.openSockets, isEmpty);
      unmounted.complete();
      await switching;
      await _until(() => workspace.spaces.single.link == Link.online);
      expect(servers.active!.id, 'b');
      expect(workspace.relays, isEmpty);
      expect(workspace.sessions.map((s) => (s.id, s.server)), [('b-1', null)]);
      await _until(() => a.sockets.isEmpty);
      final oldRequests = a.paths.length;
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(a.paths.length, oldRequests);
      a.authenticated = () => expect(b.openSockets, isEmpty);
      await workspace.switchTo('a');
      await _until(() => workspace.spaces.first.link == Link.online);
      await _until(() => b.sockets.isEmpty);
      expect(workspace.groups.single.relay, 'relay');
      workspace.dispose();
      await a.close();
      await b.close();
    });

    test('选择的服务器离线时不自动重连上一台；可重试或明确切回，凭据保留', () async {
      final a = _Backend('a'), b = _Backend('b');
      await a.start();
      await b.start();
      final gone = b.remembered();
      await b.close();
      final servers = Servers(MemoryStore([a.remembered(), gone]));
      final workspace = Workspace(servers);
      await servers.load();
      await _until(() => workspace.spaces.first.link == Link.online);
      await workspace.switchTo('b');
      await _until(() => workspace.spaces.single.link == Link.offline);
      await _until(() => a.sockets.isEmpty);
      expect(workspace.sessions, isEmpty);
      expect(servers.active!.id, 'b');
      expect(servers.list.length, 2);
      workspace.retry();
      await _until(() => workspace.spaces.single.link == Link.offline);
      await workspace.switchTo('a');
      await _until(() => workspace.spaces.single.link == Link.online);
      expect(workspace.sessions.single.id, 'a-1');
      workspace.dispose();
      await a.close();
    });

    test('登录失效仍停在所选服务器；重新登录保留选择，不删除凭据或连回旧根', () async {
      final a = _Backend('a'), b = _Backend('b');
      await a.start();
      await b.start();
      final servers = Servers(MemoryStore([a.remembered(), b.remembered(token: 'revoked')]));
      final workspace = Workspace(servers);
      await servers.load();
      await _until(() => workspace.spaces.first.link == Link.online);
      await workspace.switchTo('b');
      await _until(() => workspace.spaces.single.link == Link.denied);
      expect(servers.active!.id, 'b');
      expect(a.sockets, isEmpty);
      await servers.add(b.remembered(), remember: true);
      await _until(() => workspace.spaces.single.link == Link.online);
      expect(servers.active!.id, 'b');
      workspace.dispose();
      await a.close();
      await b.close();
    });

    test('切换前尚未返回的旧清单不会在切换后开启旧事件连接', () async {
      final a = _Backend('a')..holdSessions = Completer<void>();
      final b = _Backend('b');
      await a.start();
      await b.start();
      final servers = Servers(MemoryStore([a.remembered(), b.remembered()]));
      final workspace = Workspace(servers);
      await servers.load();
      await _until(() => a.paths.contains('GET /api/v1/sessions'));
      await workspace.switchTo('b');
      await _until(() => workspace.spaces.single.link == Link.online);
      a.holdSessions!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(a.paths, isNot(contains('GET /api/v1/events')));
      expect(workspace.sessions.single.id, 'b-1');
      workspace.dispose();
      await a.close();
      await b.close();
    });
  });
}
