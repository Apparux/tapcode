// 事件連線：照後端 server/src/events.rs 的協定，用一個假的 WebSocket 伺服器驗證登入、各種推送與重連。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';

Json session(String id, {String status = 'running', int? output}) => {
  'id': id,
  'projectId': 'p1',
  'title': 'web-app · Claude Code',
  'agent': 'claude',
  'createdAt': 1,
  'status': status,
  if (output != null) 'activity': {'lastOutputAt': output},
};

void main() {
  setUpAll(() => HttpOverrides.global = null);
  test('重連的間隔與網址', () {
    expect(
      [for (var i = 0; i < 8; i++) backoff(i).inMilliseconds],
      [1000, 2000, 4000, 8000, 16000, 30000, 30000, 30000],
    );
    expect(eventsUrl('http://127.0.0.1:3001').toString(), 'ws://127.0.0.1:3001/api/v1/events');
    expect(eventsUrl('https://tap.example.com').toString(), 'wss://tap.example.com/api/v1/events');
  });

  test('登入後收清單、單一會話、併成一批的輸出時間；憑據失效時不再重連', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    final auth = Completer<Map<String, dynamic>>();
    final sockets = <WebSocket>[];
    server.listen((request) async {
      expect(request.uri.path, '/api/v1/events');
      final socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen((data) async {
        final message = jsonDecode(data as String) as Map<String, dynamic>;
        if (message['type'] == 'auth' && !auth.isCompleted) {
          auth.complete(message);
          socket.add(
            jsonEncode({
              'type': 'sessions',
              'sessions': [session('a'), session('b')],
            }),
          );
          socket.add(jsonEncode({'type': 'session', 'session': session('c')}));
          socket.add(jsonEncode({'type': 'output', 'id': 'a', 'at': 5}));
          socket.add(jsonEncode({'type': 'output', 'id': 'b', 'at': 6}));
          socket.add(jsonEncode({'type': 'output', 'id': 'a', 'at': 7}));
          await Future<void>.delayed(const Duration(milliseconds: 120));
          socket.add(
            jsonEncode({
              'type': 'transcript',
              'id': 'a',
              'page': {'cursor': 1},
            }),
          );
          socket.add(jsonEncode({'type': 'error', 'code': 'unauthorized', 'message': '访问凭据已被撤销'}));
          await socket.close();
        }
      });
    });
    final lists = <List<String>>[];
    final singles = <String>[];
    final outputs = <Map<String, int>>[];
    final links = <Link>[];
    final others = <String>[];
    final unauthorized = Completer<void>();
    final events = Events(
      'http://127.0.0.1:${server.port}',
      'secret',
      EventHandlers(
        sessions: (list) => lists.add([for (final item in list) item.id]),
        session: (item) => singles.add(item.id),
        output: outputs.add,
        projects: (_) {},
        link: (link, [_]) => links.add(link),
        unauthorized: unauthorized.complete,
        other: (message) => others.add(message['type'] as String),
      ),
    );
    expect((await auth.future)['token'], 'secret');
    await unauthorized.future.timeout(const Duration(seconds: 5));
    // 等一下：憑據失效之後不應該再連第二次。
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(lists, [
      ['a', 'b'],
    ]);
    expect(singles, ['c']);
    // 50 毫秒內的輸出併成一批，同一個會話留最後的時間。
    expect(outputs, [
      {'a': 7, 'b': 6},
    ]);
    expect(others, ['transcript']);
    expect(links, containsAllInOrder([Link.connecting, Link.online]));
    expect(sockets, hasLength(1));
    events.close();
    await server.close(force: true);
  });

  test('斷線後照間隔重連，重新登入', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    var connections = 0;
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      connections += 1;
      final first = connections == 1;
      socket.listen((data) async {
        // 只回登入那一則（App 接著會報「在眼前」，那則不用回）。
        if ((jsonDecode(data as String) as Map)['type'] != 'auth') return;
        socket.add(
          jsonEncode({
            'type': 'sessions',
            'sessions': [session('a')],
          }),
        );
        // 第一條連上之後馬上斷掉。
        if (first) await socket.close();
      });
    });
    final ready = <int>[];
    final events = Events(
      'http://127.0.0.1:${server.port}',
      'secret',
      EventHandlers(
        sessions: (_) => ready.add(connections),
        session: (_) {},
        output: (_) {},
        projects: (_) {},
        link: (_, [_]) {},
        unauthorized: () {},
      ),
    );
    for (var i = 0; i < 40 && ready.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(ready, [1, 2]);
    events.close();
    await server.close(force: true);
  });

  // App 剛打開、事件連線還在握手時，工作區頁選會話就呼叫 wake（報在眼前）；不可重複開啟第二條連線，
  // 先到的那條沒人關、在後端一直算成在眼前的頁面，45 秒內通知都不送。
  test('正在連時回到前景（wake）不再開第二條；連上之後照常報在不在眼前', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    final sockets = <WebSocket>[];
    final reports = <bool>[];
    server.listen((request) async {
      // 握手放慢，wake 落在連線還沒完成的時候。
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen((data) {
        final message = jsonDecode(data as String) as Map;
        if (message['type'] == 'auth') socket.add(jsonEncode({'type': 'sessions', 'sessions': <Object?>[]}));
        if (message['type'] == 'visible') reports.add(message['visible'] == true);
      });
    });
    final ready = Completer<void>();
    final events = Events(
      'http://127.0.0.1:${server.port}',
      'secret',
      EventHandlers(
        sessions: (_) {
          if (!ready.isCompleted) ready.complete();
        },
        session: (_) {},
        output: (_) {},
        projects: (_) {},
        link: (_, [_]) {},
        unauthorized: () {},
      ),
    );
    events.report(visible: true);
    events.wake();
    events.wake();
    await ready.future.timeout(const Duration(seconds: 5));
    events.report(visible: false);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(sockets, hasLength(1));
    expect(reports.last, isFalse);
    events.close();
    await server.close(force: true);
  });
}
