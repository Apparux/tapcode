// 對話視圖按輪往前讀，避免剛進入會話時須多次點擊才看到較早對話。
// 用真的 TranscriptFeed 接假的後端（照輪往前讀：`before=<起點>&prompts=<n>` 讀到至少 n 則提問）：
// - 點「读取更早的内容」、捲到頂端、畫面沒填滿時送出的請求都帶 `prompts=3`。
// - 第一頁不滿一屏時排版完自動往前讀，填滿或讀到開頭就停；一直填不滿（團隊頁分頁挑完是空的）時最多接連讀 3 次。
// - 讀取失敗時停下，不一直重試，留著「读取更早的内容」讓使用者再點。
// - 讀進來的加在上面，眼前看到的那一項位置不變。
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/transcript.dart' show Item;
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';

import 'turn_more_test.dart' show app;

/// 假的後端：一份 [rounds] 輪的紀錄，每輪一則提問與一則回覆，一則事件在紀錄檔裡佔 100。
class _Api extends Api {
  _Api(this.rounds, {required this.first, this.lines = 1}) : super('http://127.0.0.1:1', 't');

  final int rounds;

  /// 第一頁讀到最後幾輪。
  final int first;

  /// 回覆幾行（撐高每一輪）。
  final int lines;

  final asked = <String>[];

  /// 給了時往前讀等它完成（測試在讀進來之前量位置）。
  Completer<void>? gate;

  /// 往前讀失敗（後端連不上）。
  var failing = false;

  List<Map<String, Object?>> get _events => [
    for (var round = 1; round <= rounds; round++) ...[
      {'kind': 'user', 'uuid': 'u$round', 'at': round * 1000, 'text': '第 $round 轮的提问'},
      {
        'kind': 'assistant',
        'uuid': 'a$round',
        'at': round * 1000 + 500,
        'text': List.filled(lines, '第 $round 轮的回复').join('\n\n'),
      },
    ],
  ];

  Map<String, Object?> _page(int from) {
    final events = _events;
    return {
      'available': true,
      'agentSessionId': 'c1',
      'parser': 1,
      'start': from * 100,
      'cursor': events.length * 100,
      'size': events.length * 100,
      'more': from > 0,
      'events': events.sublist(from, from + (events.length - from)),
    };
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    final uri = Uri.parse(path);
    // 跳轉點的大綱（前面還有輪次時讀）：這裡不看。
    if (uri.path.endsWith('/prompts')) return {'agentSessionId': 'c1', 'prompts': <Object>[]} as T;
    asked.add(path);
    final events = _events;
    final before = int.tryParse(uri.queryParameters['before'] ?? '');
    if (before == null) return _page(events.length - first * 2) as T;
    await gate?.future;
    if (failing) throw const ApiError.unreachable();
    // 照輪往前讀：從起點往前數到第 n 則提問（server/src/transcript.rs 的 read_prompts）。
    final wanted = int.tryParse(uri.queryParameters['prompts'] ?? '') ?? 0;
    var from = before ~/ 100;
    var count = 0;
    do {
      from--;
      if (events[from]['kind'] == 'user') count++;
    } while (from > 0 && count < wanted);
    final page = _page(from);
    // 只回起點之前的那一段。
    return {...page, 'cursor': before, 'events': events.sublist(from, before ~/ 100)} as T;
  }

  /// 往前讀的請求。
  List<String> get older => [
    for (final path in asked)
      if (path.contains('before=')) path,
  ];
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 's1', name: '本机', address: 'http://127.0.0.1:1', token: 't'));

  final _Api fake;

  @override
  Api get api => fake;
}

Widget _chat(TranscriptFeed feed, {List<Item> Function(List<Item> items)? select}) => Builder(
  builder: (context) => ColoredBox(
    color: TapTheme.colorsOf(context).bg,
    child: Conversation(feed: feed, agent: 'claude', live: false, onMissing: (_) {}, select: select),
  ),
);

Future<TranscriptFeed> _open(WidgetTester tester, _Api api, {List<Item> Function(List<Item> items)? select}) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final feed = TranscriptFeed(_Space(api), 'x');
  addTearDown(feed.dispose);
  await tester.pumpWidget(app(_chat(feed, select: select), desk: true));
  await tester.pumpAndSettle();
  return feed;
}

Finder _older() => find.text('读取更早的内容');

void main() {
  testWidgets('第一頁不滿一屏：自動往前讀（帶 prompts=3），讀到開頭就停', (tester) async {
    final api = _Api(5, first: 1);
    final feed = await _open(tester, api);
    expect(api.older, ['/sessions/x/transcript?before=800&prompts=3', '/sessions/x/transcript?before=200&prompts=3']);
    expect(feed.more, isFalse);
    expect(find.text('第 1 轮的提问'), findsOneWidget);
    expect(_older(), findsNothing);
  });

  testWidgets('第一頁不滿一屏：讀到填滿一屏就停，不讀到開頭', (tester) async {
    final api = _Api(60, first: 1, lines: 6);
    final feed = await _open(tester, api);
    expect(api.older, hasLength(inInclusiveRange(1, 3)));
    expect(api.older.every((path) => path.endsWith('&prompts=3')), isTrue);
    expect(feed.more, isTrue);
    final scroll = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
    expect(scroll.extentAfter, greaterThanOrEqualTo(600));
  });

  testWidgets('一直填不滿（團隊頁分頁挑完是空的）：最多接連自動讀 3 次，之後留著「读取更早的内容」；點了照讀', (tester) async {
    final api = _Api(200, first: 1);
    await _open(tester, api, select: (_) => const []);
    expect(api.older, hasLength(3));
    expect(_older(), findsOneWidget);
    await tester.tap(_older());
    await tester.pumpAndSettle();
    // 點了重新算：這一次加上之後接連自動讀的 3 次。
    expect(api.older, hasLength(7));
    expect(api.older.every((path) => path.endsWith('&prompts=3')), isTrue);
  });

  testWidgets('讀取失敗：停下、不一直重試，顯示「加载失败，点击重试」；點了再讀一次（帶 prompts=3）', (tester) async {
    final api = _Api(40, first: 1)..failing = true;
    final feed = await _open(tester, api);
    expect(api.older, hasLength(1));
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(api.older, hasLength(1));
    final retry = find.text('加载失败，点击重试');
    expect(retry, findsOneWidget);
    // 捲動也不重試。
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(api.older, hasLength(1));
    api.failing = false;
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(api.older[1], '/sessions/x/transcript?before=7800&prompts=3');
    expect(feed.events.length, greaterThan(2));
  });

  testWidgets('捲到頂端往前讀：讀進來的加在上面，眼前看到的那一項位置不變', (tester) async {
    // 第一頁就填滿了：不自動讀。
    final api = _Api(80, first: 12, lines: 2);
    await _open(tester, api);
    expect(api.older, isEmpty);
    // 讀到一半先停住，量讀進來之前的位置。
    api.gate = Completer();
    final list = find.byType(Scrollable).first;
    final position = tester.state<ScrollableState>(list).position;
    // 清單是按需建的，捲過去之後最大捲動量才算得準：捲到頂端兩次。
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    expect(api.older, ['/sessions/x/transcript?before=13600&prompts=3']);
    final anchor = find.text('第 69 轮的提问').first;
    final before = tester.getTopLeft(anchor);
    api.gate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('第 68 轮的提问', skipOffstage: false), findsWidgets);
    // 讀進來兩次（第二次是讀完還不到 600 自動接著讀的），那一項都不動。
    expect(api.older, hasLength(greaterThanOrEqualTo(1)));
    expect(tester.getTopLeft(anchor).dy, moreOrLessEquals(before.dy, epsilon: 0.5));
  });
}
