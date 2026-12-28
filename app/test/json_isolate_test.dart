// 常駐背景 JSON 解碼 Isolate（api/json_isolate.dart）與事件連線（api/events.dart）大訊框嚴格 FIFO 順序測試。
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/json_isolate.dart';
import 'package:tap_code/api/transport.dart';
import 'package:tap_code/platform/socket.dart';

class _SyncFakeSocket implements TapSocket {
  final _controller = StreamController<Object>(sync: true);
  final sent = <Object>[];
  var closed = false;

  @override
  Stream<Object> get messages => _controller.stream;

  @override
  void add(Object data) {
    if (!closed) sent.add(data);
  }

  void pushServerFrame(String frame) {
    if (!closed) _controller.add(frame);
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await _controller.close();
  }
}

class _FakeTransport implements ServerTransport {
  _FakeTransport(this.socketInstance);

  final _SyncFakeSocket socketInstance;

  @override
  Future<TapSocket> socket(String url, Duration timeout) => Future<TapSocket>.value(socketInstance);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request, {Duration? deadline}) =>
      throw UnimplementedError('unexpected HTTP request');

  @override
  http.Client client() => throw UnimplementedError('unexpected HTTP client');

  @override
  Future<void> close() async {}
}

Map<String, Object?> _sessionJson(String id, {String pad = ''}) => {
  'id': id,
  'projectId': 'p1',
  'title': '会话 $id $pad',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
};

void main() {
  test('JsonDecodeWorker 延遲啟動、解碼 >64 KB 負載、格式錯誤回傳 null 且不終止工作 Isolate，崩潰後自動重建', () async {
    final worker = JsonDecodeWorker();
    addTearDown(worker.dispose);

    expect(worker.isRunning, isFalse);
    expect(worker.spawnCount, 0);

    final bigBlob = '甲乙丙丁1234567890' * 5200; // > 70 KB
    final payload = jsonEncode({
      'type': 'transcript',
      'id': 's-large',
      'page': {
        'available': true,
        'cursor': 98765,
        'events': [
          {'kind': 'assistant', 'text': bigBlob},
        ],
      },
    });
    expect(payload.length, greaterThan(64 * 1024));

    final decoded = await worker.decodeString(payload);
    expect(worker.isRunning, isTrue);
    expect(worker.spawnCount, 1);
    expect(decoded, isA<Map<String, dynamic>>());
    final map = decoded! as Map<String, dynamic>;
    expect(map['id'], 's-large');
    expect((((map['page'] as Map)['events'] as List).single as Map)['text'], bigBlob);

    // 非法 JSON 在工作 Isolate 內捕捉並回傳 null，不終止、不重開 Isolate。
    expect(await worker.decodeString('{broken-json'), isNull);
    expect(await worker.decodeString(''), isNull);
    expect(await worker.decodeString('[1, 2, '), isNull);
    expect(worker.isRunning, isTrue);
    expect(worker.spawnCount, 1);

    final afterInvalid = await worker.decodeString(jsonEncode({'ok': true, 'count': 42}));
    expect(afterInvalid, {'ok': true, 'count': 42});
    expect(worker.spawnCount, 1);

    // 模擬工作 Isolate 意外崩潰退出：下一次呼叫自動重建並正常解碼。
    await worker.debugCrashWorker();
    final recovered = await worker.decodeString(jsonEncode({'recovered': 'yes'}));
    expect(recovered, {'recovered': 'yes'});
    expect(worker.spawnCount, 2);
  });

  test('Events：小訊框 0 微任務同步派發；60 KB 大訊框後緊接 120 B 小訊框嚴格維持 FIFO 順序不超車', () async {
    final socket = _SyncFakeSocket();
    final worker = JsonDecodeWorker();
    addTearDown(worker.dispose);

    final order = <String>[];
    final twoAsyncDone = Completer<void>();

    final events = Events(
      'http://127.0.0.1:3001',
      'token',
      jsonWorker: worker,
      transport: _FakeTransport(socket),
      EventHandlers(
        sessions: (list) => order.add('sessions:${list.length}'),
        session: (item) {
          order.add('session:${item.id}');
          if (order.contains('transcript:large-60kb') &&
              order.contains('session:small-120b') &&
              !twoAsyncDone.isCompleted) {
            twoAsyncDone.complete();
          }
        },
        output: (_) {},
        projects: (_) {},
        link: (_, [_]) {},
        unauthorized: () {},
        other: (msg) {
          if (msg['type'] == 'transcript') {
            order.add('transcript:${msg['id']}');
          }
        },
      ),
    );
    addTearDown(events.close);

    // 等待 _open() 取得假 socket 並掛上監聽器。
    await pumpEventQueue();

    // 1. 佇列空閒時，小訊框必須在 0 個微任務內同步完成解碼與派發。
    socket.pushServerFrame(
      jsonEncode({
        'type': 'sessions',
        'sessions': [_sessionJson('init')],
      }),
    );
    expect(order, ['sessions:1']);
    expect(worker.spawnCount, 0);

    // 2. 60 KB 大訊框緊接 120 B 小訊框：小訊框絕不可在背景解碼完成前先行超車派發。
    final largeFrame = jsonEncode({
      'type': 'transcript',
      'id': 'large-60kb',
      'page': {'available': true, 'cursor': 100, 'pad': 'x' * (60 * 1024)},
    });
    final smallFollowUp = jsonEncode({'type': 'session', 'session': _sessionJson('small-120b')});
    expect(largeFrame.length, greaterThan(Events.asyncJsonThresholdChars));
    expect(smallFollowUp.length, lessThan(512));

    socket.pushServerFrame(largeFrame);
    socket.pushServerFrame(smallFollowUp);
    // 推送當下兩者皆在非同步佇列中，120 B 小訊框不能同步搶跑。
    expect(order, ['sessions:1']);

    await twoAsyncDone.future.timeout(const Duration(seconds: 5));
    expect(order, ['sessions:1', 'transcript:large-60kb', 'session:small-120b']);

    // 3. 非同步佇列排空後，後續小訊框立即恢復 0 微任務同步直通。
    await pumpEventQueue();
    socket.pushServerFrame(jsonEncode({'type': 'session', 'session': _sessionJson('sync-again')}));
    expect(order, ['sessions:1', 'transcript:large-60kb', 'session:small-120b', 'session:sync-again']);
  });

  test('Events：大型訊框在背景解碼期間若連線已關閉，結果安全丟棄不誤派發', () async {
    final socket = _SyncFakeSocket();
    final worker = JsonDecodeWorker();
    addTearDown(worker.dispose);

    final delivered = <String>[];
    final events = Events(
      'http://127.0.0.1:3001',
      'token',
      jsonWorker: worker,
      transport: _FakeTransport(socket),
      EventHandlers(
        sessions: (_) {},
        session: (s) => delivered.add(s.id),
        output: (_) {},
        projects: (_) {},
        link: (_, [_]) {},
        unauthorized: () {},
        other: (msg) => delivered.add('${msg['type']}:${msg['id']}'),
      ),
    );

    await pumpEventQueue();
    final largeFrame = jsonEncode({
      'type': 'transcript',
      'id': 'stale',
      'page': {'available': true, 'pad': 'y' * (60 * 1024)},
    });
    socket.pushServerFrame(largeFrame);
    events.close();

    // 等待背景 Isolate 解碼完成返回後，確認已關閉的 Events 不會觸發回呼。
    await worker.decodeString('{"barrier":true}');
    await pumpEventQueue();
    expect(delivered, isEmpty);
  });
}
