// 對話紀錄的資料來源（state/transcript_feed.dart）：事件連線送來的子代理清單，留下在跑的（最多三個，照開始的
// 先後），給輸入卡上的像素寵物的小幫手用；完整的清單給對話裡的子代理卡片。別的會話的不算；在跑的沒變時小幫手
// 那一份照舊是同一份（會話畫面照它判斷要不要重畫寵物）。跳轉點的大綱：前面還有沒讀進來的輪次時讀最後幾輪的提問，
// 要更多時再讀，對話往前讀（起點往前移）時不重讀。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/state/workspace.dart';

/// 記下對話資料來源登記的聽者，測試直接把事件連線的訊息交給它。
class _Space extends ServerSpace {
  _Space() : super(const Server(id: 's1', name: '本机', address: 'http://127.0.0.1:1', token: 't'));

  final heard = <void Function(Map<String, dynamic> message)>[];

  @override
  void listen(void Function(Map<String, dynamic> message) listener) => heard.add(listener);

  void deliver(Map<String, dynamic> message) {
    for (final listener in heard) {
      listener(message);
    }
  }
}

Map<String, dynamic> agent(String id, String state, int startedAt) => {
  'id': id,
  'agentType': 'Explore',
  'description': '查一下',
  'background': false,
  'tools': 1,
  'state': state,
  'startedAt': startedAt,
};

/// 照路徑回固定內容的請求（記下問過哪些）。
class _Api extends Api {
  _Api(this.reply) : super('http://127.0.0.1:1', 't');

  final Map<String, dynamic> Function(String path) reply;
  final asked = <String>[];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    asked.add(path);
    return reply(path) as T;
  }
}

class _ApiSpace extends _Space {
  _ApiSpace(this.fake);

  final _Api fake;

  @override
  Api get api => fake;
}

/// 一頁紀錄（沒有事件也算對上了）。
Map<String, dynamic> _page(int start, {required bool more, int? roundsBefore}) => {
  'available': true,
  'agentSessionId': 'c1',
  'parser': 1,
  'start': start,
  'cursor': 2000,
  'size': 2000,
  'more': more,
  'roundsBefore': ?roundsBefore,
  'events': <Object>[],
};

void main() {
  test('跳轉點的大綱：前面還有時讀最後 20 輪的提問；要更多時當下就寫正在讀、再讀；對話往前讀時不重讀，只給起點之前的', () async {
    final api = _Api((path) {
      if (path == '/sessions/x/transcript') return _page(1000, more: true, roundsBefore: 30);
      // 往前讀照輪讀（帶 prompts=3）。
      if (path == '/sessions/x/transcript?before=1000&prompts=3') return _page(600, more: true, roundsBefore: 28);
      // 要 20 輪給 20 輪；要 40 輪只有 25 輪（列到第一輪了）。每一輪在紀錄檔裡隔 30。
      if (path.startsWith('/sessions/x/transcript/prompts?before=1000&limit=')) {
        final count = path.endsWith('limit=20') ? 20 : 25;
        return {
          'agentSessionId': 'c1',
          'prompts': [
            for (var i = 1; i <= count; i++) {'offset': i * 30, 'at': i, 'text': '第 $i 轮'},
          ],
        };
      }
      throw StateError('沒有預期這個請求：$path');
    });
    final feed = TranscriptFeed(_ApiSpace(api), 'x');
    await pumpEventQueue();
    expect(api.asked, ['/sessions/x/transcript', '/sessions/x/transcript/prompts?before=1000&limit=20']);
    expect(feed.outline, hasLength(20));
    expect(feed.outline.first, (offset: 30, at: 1, text: '第 1 轮'));
    expect(feed.outlineLoading, isFalse);
    // 要更多：當下就寫正在讀（清單才不會趁空檔再要一批），再讀 40 輪。
    feed.moreOutline!(20);
    expect(feed.outlineLoading, isTrue);
    await pumpEventQueue();
    expect(api.asked.last, '/sessions/x/transcript/prompts?before=1000&limit=40');
    expect(feed.outline, hasLength(25));
    expect(feed.outlineLoading, isFalse);
    // 給的比要的少（列到第一輪了）：再要也不讀。對話往前讀到 600：大綱照樣能用，只給 600 之前的，不重讀。
    feed.moreOutline!(20);
    await pumpEventQueue();
    expect(feed.outlineLoading, isFalse);
    final asked = api.asked.length;
    await feed.loadOlder();
    await pumpEventQueue();
    expect(api.asked.sublist(asked), ['/sessions/x/transcript?before=1000&prompts=3']);
    expect(feed.outline, hasLength(19));
    expect(feed.outline.last.offset, 570);
    feed.dispose();
  });

  test('子代理清單：完整的一份給卡片；小幫手只跟在跑的、照開始的先後、最多三個', () async {
    final space = _Space();
    final feed = TranscriptFeed(space, 'x');
    var notified = 0;
    feed.addListener(() => notified++);
    space.deliver({
      'type': 'subagents',
      'id': 'x',
      'subagents': [
        agent('d', 'running', 40),
        agent('a', 'running', 10),
        agent('done', 'done', 5),
        agent('c', 'running', 30),
        agent('b', 'running', 20),
      ],
    });
    expect(feed.crew, ['a', 'b', 'c']);
    expect(feed.subagents.map((agent) => agent.id), ['d', 'a', 'done', 'c', 'b']);
    expect(notified, 1);
    final crew = feed.crew;
    // 別的會話的清單不算；在跑的沒變（只是用了工具）時通知卡片重畫，小幫手那一份照舊是同一份。
    space.deliver({'type': 'subagents', 'id': 'y', 'subagents': <Object>[]});
    space.deliver({
      'type': 'subagents',
      'id': 'x',
      'subagents': [agent('a', 'running', 10), agent('b', 'running', 20), agent('c', 'running', 30)],
    });
    expect(identical(feed.crew, crew), isTrue);
    expect(notified, 2);
    space.deliver({'type': 'subagents', 'id': 'x', 'subagents': <Object>[]});
    expect(feed.crew, isEmpty);
    expect(notified, 3);
    feed.dispose();
    // 讓開頭讀最新一段的請求（連不上）收尾。
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });

  test('往前读照轮数读（prompts=），不带 own=：统筹的「对话」收进通知的每一轮之后，每一段都读得到新的轮次', () async {
    final api = _Api((path) {
      if (path == '/sessions/x/transcript') return _page(1000, more: true);
      if (path.startsWith('/sessions/x/transcript?before=')) return _page(1000, more: true);
      if (path.startsWith('/sessions/x/transcript/prompts')) return {'agentSessionId': 'c1', 'prompts': <Object>[]};
      throw StateError('沒有預期這個請求：$path');
    });
    final feed = TranscriptFeed(_ApiSpace(api), 'x');
    await pumpEventQueue();
    List<String> older() => [
      for (final path in api.asked)
        if (path.contains('transcript?before=')) path,
    ];
    await feed.loadOlder();
    await feed.loadOlderPrompts(5);
    expect(older(), ['/sessions/x/transcript?before=1000&prompts=3', '/sessions/x/transcript?before=1000&prompts=5']);
    feed.dispose();
  });
}
