// 兩個真的 WebSocket 用戶端：短暫斷線不讓觀看頁面取得控制權，明確接管仍然有效。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/stream.dart';

import 'stream_test.dart' show until;

class ControlServer {
  late HttpServer http;
  final sockets = <String, WebSocket>{};
  final commands = <String>[];
  String? owner;
  int sequence = 0;
  void Function(String)? beforeAuth;

  Future<void> start() async {
    http = await HttpServer.bind('127.0.0.1', 0);
    http.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      final id = 'p${sequence++}';
      socket.listen(
        (data) {
          if (data is! String) return;
          final message = jsonDecode(data) as Map<String, dynamic>;
          final type = message['type'];
          commands.add('$id:$type');
          if (type == 'auth') {
            sockets[id] = socket;
            beforeAuth?.call(id);
            _send(socket, {
              'type': 'attached',
              'attachmentId': id,
              'latest': 0,
              'session': {'status': 'running'},
            });
            broadcast();
            _send(socket, {'type': 'status', 'status': 'running'});
          } else if (type == 'acquire' || type == 'takeover') {
            if (type == 'takeover' || owner == null) owner = id;
            broadcast();
          } else if (type == 'ping') {
            _send(socket, {'type': 'pong'});
          }
        },
        onDone: () {
          sockets.remove(id);
          if (owner == id) owner = null;
          broadcast();
        },
      );
    });
  }

  void _send(WebSocket socket, Object message) {
    if (socket.readyState != WebSocket.open || socket.closeCode != null) return;
    try {
      socket.add(jsonEncode(message));
    } on StateError {
      // 重連或關閉途中對端已收線時略過。
    }
  }

  void broadcast() {
    for (final entry in sockets.entries.toList()) {
      _send(entry.value, {'type': 'control', 'mine': owner == entry.key, 'occupied': owner != null});
    }
  }

  SessionStream connect() =>
      SessionStream(address: 'http://127.0.0.1:${http.port}', token: 'test-only', session: 's1', onChanged: () {});

  Future<void> close() async {
    final closing = sockets.values.toList();
    sockets.clear();
    for (final socket in closing) {
      await socket.close();
    }
    await http.close(force: true);
  }
}

void main() {
  setUpAll(() => HttpOverrides.global = null);

  test('連線尚未完成時連續喚醒只建立一條串流，不留下握有輸入權的孤立連線', () async {
    final server = ControlServer();
    await server.start();
    final stream = server.connect();
    addTearDown(() async {
      stream.close();
      await server.close();
    });
    for (var i = 0; i < 8; i++) {
      stream.wake();
    }
    await until(() => stream.mine);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(server.sequence, 1);
    expect(server.sockets.keys.single, stream.selfId);
    expect(server.owner, stream.selfId);
  });

  test('原持有者短暫斷線後續接，觀看頁面不自動取得控制權', () async {
    final server = ControlServer();
    await server.start();
    final owner = server.connect();
    addTearDown(() async {
      owner.close();
      await server.close();
    });
    await until(() => owner.mine);
    final viewer = server.connect();
    addTearDown(viewer.close);
    await until(() => viewer.occupied && !viewer.mine);
    final viewerId = viewer.selfId!;
    // 先等觀看頁面初次開啟的 acquire 在假伺服器落地，再記錄斷線前的次數。
    await until(() => server.commands.contains('$viewerId:acquire'));
    final before = server.commands.where((command) => command == '$viewerId:acquire').length;
    await server.sockets[owner.selfId]!.close();
    await until(() => server.sequence >= 3 && owner.mine);
    expect(viewer.mine, isFalse);
    expect(server.owner, owner.selfId);
    expect(server.commands.where((command) => command == '$viewerId:acquire'), hasLength(before));
    expect(server.commands.where((command) => command.endsWith(':takeover')), isEmpty);
  });

  test('被明確接管的舊頁面不在對方離線或自己重連時自動搶回，仍可按鈕接管', () async {
    final server = ControlServer();
    await server.start();
    final first = server.connect();
    addTearDown(() async {
      first.close();
      await server.close();
    });
    await until(() => first.mine);
    final second = server.connect();
    addTearDown(second.close);
    await until(() => second.occupied);
    second.takeover();
    await until(() => second.mine && first.displaced);
    second.close();
    await until(() => !first.occupied);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(first.mine, isFalse);
    expect(server.owner, isNull);
    await server.sockets[first.selfId]!.close();
    await until(() => server.sequence >= 3 && first.link == StreamLink.online);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(server.owner, isNull);
    first.takeover();
    await until(() => first.mine);
    expect(server.owner, first.selfId);
  });

  test('補完整回放期間另一台已接管，舊頁面只申請空位而不覆蓋新持有者', () async {
    final server = ControlServer();
    await server.start();
    final first = server.connect();
    addTearDown(() async {
      first.close();
      await server.close();
    });
    await until(() => first.mine);
    final second = server.connect();
    addTearDown(second.close);
    await until(() => second.occupied);
    server.beforeAuth = (_) => server.owner = second.selfId;
    first.loadAll();
    await until(() => server.sequence >= 3 && !first.reclaiming);
    expect(first.mine, isFalse);
    expect(second.mine, isTrue);
    expect(server.owner, second.selfId);
    expect(server.commands.where((command) => command.endsWith(':takeover')), isEmpty);
  });
}
