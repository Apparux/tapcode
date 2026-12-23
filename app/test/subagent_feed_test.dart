// 子代理的過程的資料來源（state/subagent_feed.dart，網頁端 subagents.ts 的 useSubagentTranscript 與 transcriptFeed.ts 的
// followTranscript）：打開時讀最新的一段，讀完向事件連線登記（follow 帶 agent 與游標）；推來接得上的一段接在後面，
// 接不上而比手上新的請後端從手上的游標接著送，舊的不理，重設的整份換掉；別的會話、別的子代理、主對話的推送不理；
// 讀不到時是 failed，之後推來了就換成內容；重新連上時從手上的游標重新登記；收起時取消登記。圖片依子代理自己的紀錄讀取。
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/subagent_feed.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/state/workspace.dart';

/// 假的後端：GET 照路徑回固定的內容，沒有的回 404（後端「找不到这个子代理」）；[hold] 不是 null 時等它完成才回。
class FakeApi extends Api {
  FakeApi() : super('http://127.0.0.1:1', 't');

  final pages = <String, Map<String, dynamic>>{};
  final asked = <String>[];
  final media = <String>[];
  final posts = <(String, Object?)>[];

  @override
  Future<Uint8List> bytes(String path) async {
    media.add(path);
    if (!path.startsWith('$_path/image?') && path != '/preview/test/output.png') throw const ApiError('找不到图片', 404);
    return File('test/fixtures/normal.png').readAsBytesSync();
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    posts.add((path, body));
    if (path == '/sessions/$_session/subagents/peta/locate') return {'path': '/child/output.png'} as T;
    if (path == '/sessions/$_session/preview') {
      return {'url': '/api/v1/preview/test/output.png', 'kind': 'image', 'name': 'output.png'} as T;
    }
    throw const ApiError('请求路径有误', 404);
  }

  Completer<void>? hold;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    asked.add(path);
    await hold?.future;
    final page = pages[path];
    if (page == null) throw const ApiError('找不到这个子代理', 404);
    return page as T;
  }
}

/// 假的事件連線：記下登記的聽者與送出的訊息，測試直接把推送交給聽者。
class FakeSpace extends ServerSpace {
  FakeSpace() : super(const Server(id: 's1', name: '本机', address: 'http://127.0.0.1:1', token: 't'));

  final fake = FakeApi();
  final heard = <void Function(Map<String, dynamic> message)>[];
  final ready = <VoidCallback>[];
  final sent = <Map<String, Object?>>[];

  @override
  Api get api => fake;

  @override
  void listen(void Function(Map<String, dynamic> message) listener) => heard.add(listener);

  @override
  void unlisten(void Function(Map<String, dynamic> message) listener) => heard.remove(listener);

  @override
  void onReady(VoidCallback listener) => ready.add(listener);

  @override
  void offReady(VoidCallback listener) => ready.remove(listener);

  @override
  void send(Map<String, Object?> message) => sent.add(message);

  void deliver(Map<String, dynamic> message) {
    for (final listener in [...heard]) {
      listener(message);
    }
  }

  void reconnect() {
    for (final listener in [...ready]) {
      listener();
    }
  }
}

/// 會話的對話：只用到子代理清單與讀圖。
class FakeSession extends ChangeNotifier implements TranscriptSource {
  FakeSession({this.transcript = const [], this.agents = const []});

  final List<TranscriptEvent> transcript;
  List<Subagent> agents;
  final images = <ChatImageRef>[];

  @override
  List<Subagent> get subagents => agents;

  /// 換一份清單（事件連線推來的）：通知聽著的。
  set subagents(List<Subagent> list) {
    agents = list;
    notifyListeners();
  }

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => false;
  @override
  bool get older => false;
  @override
  EventLog get events => EventLog.of(transcript);
  @override
  Timeline get timeline => buildTimeline(transcript);
  @override
  Future<void> loadOlder() async {}
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) async {
    images.add(ref);
    return Uint8List(0);
  }
}

const _session = '6ee1c0ab-dcd5-4b36-bc47-16be0e34fb54';
const _path = '/sessions/$_session/subagents/peta/transcript';

Map<String, dynamic> tool(String id, String name, String summary, int at) => {
  'kind': 'tool',
  'at': at,
  'id': id,
  'name': name,
  'summary': summary,
};

Map<String, dynamic> page(int start, int cursor, List<Map<String, dynamic>> events, {bool reset = false}) => {
  'parser': 1,
  'available': true,
  'start': start,
  'cursor': cursor,
  'size': cursor,
  'more': false,
  if (reset) 'reset': true,
  'events': events,
};

Map<String, dynamic> push(Map<String, dynamic> page, {String id = _session, String agent = 'peta'}) => {
  'type': 'subagent-transcript',
  'id': id,
  'agent': agent,
  'page': page,
};

List<String> _names(SubagentFeed feed) => [for (final event in logEvents(feed.events)) (event as ToolEvent).summary];

void main() {
  test('打開時讀最新的一段，讀完向事件連線登記（帶子代理與游標）', () async {
    final space = FakeSpace();
    space.fake.pages[_path] = page(0, 300, [tool('t0', 'Grep', 'x', 1000), tool('t1', 'Read', 'a.ts', 2000)]);
    final feed = SubagentFeed(space, _session, 'peta', parent: FakeSession());
    expect(feed.loaded, isFalse);
    expect(space.sent, isEmpty);
    await pumpEventQueue();
    expect(space.fake.asked, [_path]);
    expect(feed.loaded, isTrue);
    expect(feed.failed, isFalse);
    expect(_names(feed), ['x', 'a.ts']);
    expect(feed.timeline.items.single, isA<StepsItem>());
    expect(space.sent, [
      {'type': 'follow', 'id': _session, 'agent': 'peta', 'cursor': 300},
    ]);
    // 不往前讀（網頁端給對話視圖的 more、older 都是 false）。
    expect([feed.more, feed.older, feed.reason], [false, false, null]);
    feed.dispose();
  });

  test('推來接得上的一段接在後面；別的會話、別的子代理、主對話的推送不理', () async {
    final space = FakeSpace();
    space.fake.pages[_path] = page(0, 300, [tool('t0', 'Grep', 'x', 1000)]);
    final feed = SubagentFeed(space, _session, 'peta', parent: FakeSession());
    await pumpEventQueue();
    var notified = 0;
    feed.addListener(() => notified++);
    space.deliver(push(page(300, 400, [tool('t1', 'Read', 'a.ts', 2000)])));
    expect(_names(feed), ['x', 'a.ts']);
    expect(notified, 1);
    space.deliver(push(page(400, 500, [tool('t2', 'Read', 'b.ts', 3000)]), agent: 'petb'));
    space.deliver(push(page(400, 500, [tool('t2', 'Read', 'b.ts', 3000)]), id: 'other'));
    space.deliver({
      'type': 'transcript',
      'id': _session,
      'page': page(400, 500, [tool('t2', 'Read', 'b.ts', 3000)]),
    });
    expect(_names(feed), ['x', 'a.ts']);
    expect(notified, 1);
    // 登記後後端先送一段空的（游標之後還沒有新內容）：照樣接上，內容不變。
    space.deliver(push(page(400, 400, [])));
    expect(_names(feed), ['x', 'a.ts']);
    space.deliver(push(page(400, 450, [tool('t2', 'Read', 'b.ts', 3000)])));
    expect(_names(feed), ['x', 'a.ts', 'b.ts']);
    feed.dispose();
  });

  test('接不上的一段：比手上新就請後端從手上的游標接著送，舊的不理；重設的整份換掉', () async {
    final space = FakeSpace();
    space.fake.pages[_path] = page(0, 300, [tool('t0', 'Grep', 'x', 1000)]);
    final feed = SubagentFeed(space, _session, 'peta', parent: FakeSession());
    await pumpEventQueue();
    space.sent.clear();
    space.deliver(push(page(350, 400, [tool('t9', 'Read', 'z.ts', 9000)])));
    expect(_names(feed), ['x']);
    expect(space.sent, [
      {'type': 'follow', 'id': _session, 'agent': 'peta', 'cursor': 300},
    ]);
    space.sent.clear();
    space.deliver(push(page(100, 200, [tool('t9', 'Read', 'z.ts', 9000)])));
    expect(_names(feed), ['x']);
    expect(space.sent, isEmpty);
    space.deliver(push(page(0, 120, [tool('n0', 'Read', 'new.ts', 9000)], reset: true)));
    expect(_names(feed), ['new.ts']);
    space.reconnect();
    expect(space.sent, [
      {'type': 'follow', 'id': _session, 'agent': 'peta', 'cursor': 120},
    ]);
    feed.dispose();
  });

  test('讀不到時是 failed，照樣登記；之後推來了就換成內容', () async {
    final space = FakeSpace();
    final feed = SubagentFeed(space, _session, 'gone', parent: FakeSession());
    var notified = 0;
    feed.addListener(() => notified++);
    await pumpEventQueue();
    expect(feed.failed, isTrue);
    expect(feed.loaded, isFalse);
    expect(notified, 1);
    expect(space.sent, [
      {'type': 'follow', 'id': _session, 'agent': 'gone', 'cursor': null},
    ]);
    space.deliver(push(page(0, 80, [tool('t0', 'Grep', 'x', 1000)]), agent: 'gone'));
    expect(feed.failed, isFalse);
    expect(feed.loaded, isTrue);
    expect(_names(feed), ['x']);
    feed.dispose();
  });

  test('收起時取消登記、不再聽推送；讀到一半收起的不再登記', () async {
    final space = FakeSpace();
    space.fake.pages[_path] = page(0, 300, [tool('t0', 'Grep', 'x', 1000)]);
    final feed = SubagentFeed(space, _session, 'peta', parent: FakeSession());
    await pumpEventQueue();
    feed.dispose();
    expect(space.sent.last, {'type': 'unfollow', 'id': _session, 'agent': 'peta'});
    expect(space.heard, isEmpty);
    expect(space.ready, isEmpty);

    final slow = FakeSpace()..fake.hold = Completer<void>();
    slow.fake.pages[_path] = page(0, 300, [tool('t0', 'Grep', 'x', 1000)]);
    final early = SubagentFeed(slow, _session, 'peta', parent: FakeSession());
    early.dispose();
    slow.fake.hold!.complete();
    await pumpEventQueue();
    expect(slow.sent, isEmpty);
  });

  test('子代理沿用主會話的清單，圖片與預覽只使用子代理紀錄', () async {
    final space = FakeSpace();
    final agents = [
      Subagent.fromJson({'id': 'peta', 'agentType': 'Explore', 'description': '查一下', 'state': 'running'}),
    ];
    final session = FakeSession(agents: agents);
    final feed = SubagentFeed(space, _session, 'peta', parent: session);
    expect(feed.subagents, same(agents));
    const ref = ChatImageRef(uuid: 'u1', index: 0);
    await feed.image(ref);
    await feed.image(ref, thumb: false);
    await feed.image(const ChatImageRef(uuid: 'r1', src: 'local.png'));
    await feed.image(const ChatImageRef(uuid: 'w1', file: 'output.png'));
    expect(session.images, isEmpty);
    expect(space.fake.media, [
      '$_path/image?uuid=u1&index=0&w=1280&h=480',
      '$_path/image?uuid=u1&index=0',
      '$_path/image?uuid=r1&src=local.png&w=1280&h=480',
      '/preview/test/output.png',
    ]);
    expect(space.fake.posts.first.$2, {'path': 'output.png', 'uuid': 'w1'});
    expect(space.fake.posts.last.$2, {'path': '/child/output.png'});
    await pumpEventQueue();
    feed.dispose();
  });
}
