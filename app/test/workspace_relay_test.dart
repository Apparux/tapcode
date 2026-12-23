// 本機「服务器」清單裡的其他伺服器（lib/state/workspace.dart，對應 web/src/useWorkspace.ts）：讀清單，每台一份經本機
// 後端轉過去的工作區（請求、事件連線的路徑在 /api/v1/servers/<那台>/api 底下），會話與專案標上是哪台的；登入失效的
// 不連、主動斷開的不連也不算進可用的幾台；還在添加的不列；「连接」「断开连接」送到本機的 /servers/<那台>/connection，
// 之後重讀清單、連上那台。用一個假的後端（HTTP 與 WebSocket）驗證。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';

Map<String, Object?> _session(String id, String project) => {
  'id': id,
  'projectId': project,
  'title': id,
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
};

/// 等到條件成立（最多 10 秒：整套測試一起跑時慢一些）。
Future<void> _until(bool Function() ready) async {
  for (var i = 0; i < 200 && !ready(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  expect(ready(), isTrue);
}

void main() {
  // 測試的 binding 把 HttpClient 換成一律回 400 的假的：這裡要真的連到假的後端。
  setUpAll(() => HttpOverrides.global = null);

  test('其他服务器各一份工作区：经本机转过去、会话标上是哪台的；登录失效、断开的不连；连接后连上那台', () async {
    final backend = await HttpServer.bind('127.0.0.1', 0);
    final paths = <String>[];
    final connections = <Object?>[];
    var states = {'srv': 'online', 'off': 'disconnected', 'deny': 'unauthorized'};
    // 經本機轉過去的路徑（/api/v1/servers/<那台>/api/…）是哪台的；本機的是 null。
    String? relayOf(String path) => RegExp(r'^/api/v1/servers/([^/]+)/api/').firstMatch(path)?.group(1);
    backend.listen((request) async {
      final path = request.uri.path;
      paths.add('${request.method} $path');
      final relay = relayOf(path);
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.listen((data) {
          final message = jsonDecode(data as String) as Map;
          if (message['type'] != 'auth') return;
          socket.add(
            jsonEncode({
              'type': 'sessions',
              'sessions': [relay == null ? _session('a1', 'p1') : _session('$relay-1', '$relay-p')],
            }),
          );
        });
        return;
      }
      Object? body = <String, Object?>{};
      if (path.endsWith('/sessions')) {
        body = [relay == null ? _session('a1', 'p1') : _session('$relay-1', '$relay-p')];
      } else if (path.endsWith('/projects')) {
        body = [
          {'id': relay == null ? 'p1' : '$relay-p', 'name': relay ?? 'web-app', 'path': '/p'},
        ];
      } else if (path == '/api/v1/servers') {
        body = [
          for (final MapEntry(:key, :value) in states.entries)
            {'id': key, 'name': key, 'url': 'http://127.0.0.1:9/', 'state': value},
          // 還在添加（第一次配對）的不列。
          {'id': 'new', 'name': 'new', 'url': 'http://127.0.0.1:8/', 'state': 'pairing'},
        ];
      } else if (path == '/api/v1/servers/off/connection') {
        connections.add(jsonDecode(await utf8.decodeStream(request)));
        states = {...states, 'off': 'online'};
        body = {'id': 'off', 'state': 'online'};
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
      await request.response.close();
    });

    final servers = Servers(
      MemoryStore([Server(id: 'local', name: '本机', address: 'http://127.0.0.1:${backend.port}', token: 't')]),
    );
    final workspace = Workspace(servers);
    await servers.load();
    await _until(() => workspace.relays.length == 3 && workspace.relays.first.loaded && workspace.settled);

    expect([for (final space in workspace.relays) space.relay], ['srv', 'off', 'deny']);
    // 主動斷開的不算可用的（新會話頁的「所在的机器」、找會話在哪台）。
    expect([for (final space in workspace.spaces) space.server.id], ['local', 'srv', 'deny']);
    final relay = workspace.relays.first;
    expect(relay.api.base, '/api/v1/servers/srv/api');
    expect(relay.remote?.name, 'srv');
    expect([for (final session in relay.sessions) (session.id, session.server)], [('srv-1', 'srv')]);
    expect([for (final project in relay.projects) project.server], ['srv']);
    // 事件連線連上（那台送來清單）之後才是「已连接」：先等它，再看兩條路徑都經本機轉過去。
    await _until(() => relay.link == Link.online);
    expect(paths, containsAll(['GET /api/v1/servers/srv/api/sessions', 'GET /api/v1/servers/srv/api/events']));
    // 合併的清單裡本機的、那台的都有；照會話找得到它在哪一份。
    expect([for (final session in workspace.sessions) session.id], ['a1', 'srv-1']);
    expect(workspace.spaceOf('srv-1'), same(relay));
    // 登入失效的不連（等重新連接），斷開的不列它的會話。
    final deny = workspace.relays[2];
    final off = workspace.relays[1];
    expect(deny.link, Link.denied);
    expect(deny.started, isFalse);
    expect(off.link, Link.disconnected);
    expect(off.sessions, isEmpty);
    expect(paths.where((path) => path.contains('/servers/deny/') || path.contains('/servers/off/')), isEmpty);

    // 「连接」：送到本機，重讀清單，連上那台。
    await workspace.setConnection('off', true);
    expect(connections, [
      {'connected': true},
    ]);
    await _until(() => off.loaded && off.sessions.isNotEmpty);
    expect([for (final space in workspace.spaces) space.server.id], ['local', 'srv', 'off', 'deny']);
    expect(off.sessions.single.server, 'off');

    workspace.dispose();
    await backend.close(force: true);
  });
}
