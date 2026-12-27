// 0ms 會話切換對話快照快取與懸停／按下意圖預取測試（state/transcript_snapshot_cache.dart、transcript_feed.dart、
// pages/sidebar.dart、pages/session_tabs.dart）。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/transcript.dart' show AssistantItem, TranscriptEvent, UserEvent, UserItem, logEvents;
import 'package:tap_code/pages/session_tabs.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/state/transcript_snapshot_cache.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'test_now.dart';

class _GatedTranscriptApi extends Api {
  _GatedTranscriptApi() : super('http://127.0.0.1:1', 'token');

  final asked = <String>[];
  final gates = <String, Completer<void>>{};
  final pages = <String, Map<String, dynamic>>{};

  int transcriptGets(String sessionId) => asked.where((path) => path == '/sessions/$sessionId/transcript').length;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    asked.add(path);
    final uri = Uri.parse(path);
    if (uri.path == '/system/resources') {
      return <String, dynamic>{'processes': <Object>[]} as T;
    }
    if (uri.path.endsWith('/prompts')) {
      return <String, dynamic>{'agentSessionId': 'conv-1', 'prompts': <Object>[]} as T;
    }
    final gate = gates[path];
    if (gate != null) await gate.future;
    final page = pages[path];
    if (page != null) return Map<String, dynamic>.of(page) as T;
    throw const ApiError('not found', 404);
  }
}

class _TestSpace extends ServerSpace {
  _TestSpace(this.fakeApi, {String serverId = 'local'})
    : super(Server(id: serverId, name: '本机', address: 'http://127.0.0.1:1', token: 'token'));

  final _GatedTranscriptApi fakeApi;
  final sentMessages = <Map<String, Object?>>[];

  @override
  Api get api => fakeApi;

  @override
  void send(Map<String, Object?> message) => sentMessages.add(message);
}

class _TestWorkspace extends Workspace {
  _TestWorkspace(this.space) : super(Servers(MemoryStore()));

  final _TestSpace space;

  @override
  List<ServerSpace> get spaces => [space];

  @override
  List<ServerSpace> get groups => const [];
}

Map<String, dynamic> _transcriptPage({
  String agentSessionId = 'conv-1',
  int start = 1000,
  int cursor = 2000,
  bool more = true,
  int? roundsBefore = 4,
  required List<Map<String, Object?>> events,
}) => <String, dynamic>{
  'available': true,
  'agentSessionId': agentSessionId,
  'parser': 1,
  'start': start,
  'cursor': cursor,
  'size': cursor,
  'more': more,
  'roundsBefore': ?roundsBefore,
  'events': events,
};

List<Map<String, Object?>> _roundJson(int round, String question, String answer) => [
  {'kind': 'user', 'uuid': 'u$round', 'at': round * 1000, 'text': question},
  {'kind': 'assistant', 'uuid': 'a$round', 'at': round * 1000 + 500, 'text': answer},
];

Session _makeSession(String id, String title, {String agent = 'claude'}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': title,
  'name': title,
  'agent': agent,
  'createdAt': testNow - 180000,
  'status': 'running',
  'cli': {'state': 'idle', 'since': testNow - 60000},
});

Widget _desktopTestApp(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => UiScale(
    touch: false,
    child: TapThemeScope(brightness: Brightness.light, child: inner!),
  ),
  home: child,
);

void main() {
  setUp(() {
    TranscriptSnapshotCache.shared.clear();
  });

  tearDown(() {
    TranscriptSnapshotCache.shared.clear();
  });

  test('在途預取與 TranscriptFeed 建立完美去重：同會話僅發送 1 次 GET /sessions/s1/transcript', () async {
    final api = _GatedTranscriptApi();
    final space = _TestSpace(api);
    final gate = Completer<void>();
    api.gates['/sessions/s1/transcript'] = gate;
    api.pages['/sessions/s1/transcript'] = _transcriptPage(events: _roundJson(1, '帮我优化切换延迟', '已完成预取与快照缓存'));

    // 1. 按下或懸停先啟動預取（請求尚在途中）。
    final prefetchFuture = TranscriptSnapshotCache.shared.prefetch(space, 's1', agent: 'claude');
    expect(api.transcriptGets('s1'), 1);

    // 2. 預取尚未返回時使用者放開點擊進入會話，TranscriptFeed 直接共用同一條在途 Future。
    final feed = TranscriptFeed(space, 's1');
    addTearDown(feed.dispose);
    expect(api.transcriptGets('s1'), 1);

    gate.complete();
    await prefetchFuture;
    await pumpEventQueue();

    expect(api.transcriptGets('s1'), 1);
    expect(feed.loaded, isTrue);
    expect(feed.available, isTrue);
    expect(feed.timeline.items.whereType<UserItem>().single.text, '帮我优化切换延迟');
    expect(feed.timeline.items.whereType<AssistantItem>().single.text, '已完成预取与快照缓存');
  });

  test('重建同一 (space, session) 的 TranscriptFeed 時於第 0 幀（0ms）同步呈現快取時間軸，且背景無縫追上新內容', () async {
    final api = _GatedTranscriptApi();
    final space = _TestSpace(api);
    api.pages['/sessions/s1/transcript'] = _transcriptPage(
      start: 1000,
      cursor: 2000,
      more: true,
      roundsBefore: 5,
      events: _roundJson(1, '第一轮提问', '第一轮回复'),
    );

    // 第一次進入會話並載入完成後卸載（模擬超過 3 個掛載分頁後被驅逐）。
    final firstFeed = TranscriptFeed(space, 's1');
    await pumpEventQueue();
    expect(firstFeed.loaded, isTrue);
    expect(logEvents(firstFeed.events), hasLength(2));
    firstFeed.dispose();

    // 卸載期間後端新增了第二輪對話，並將下一次網路請求擋在 gate 後面以驗證第 0 幀純同步水合。
    final catchUpGate = Completer<void>();
    api.gates['/sessions/s1/transcript'] = catchUpGate;
    api.pages['/sessions/s1/transcript'] = _transcriptPage(
      start: 1000,
      cursor: 3200,
      more: true,
      roundsBefore: 5,
      events: [..._roundJson(1, '第一轮提问', '第一轮回复'), ..._roundJson(2, '后台新提问', '后台新回复')],
    );

    // 切換回該會話：不等待任何非同步微任務，建構當下即 loaded == true 且時間軸與分頁起點完整就緒。
    final secondFeed = TranscriptFeed(space, 's1');
    addTearDown(secondFeed.dispose);

    expect(secondFeed.loaded, isTrue);
    expect(secondFeed.available, isTrue);
    expect(secondFeed.start, 1000);
    expect(secondFeed.more, isTrue);
    expect(secondFeed.roundsBefore, 5);
    expect(logEvents(secondFeed.events), hasLength(2));
    expect(secondFeed.timeline.items.whereType<UserItem>().single.text, '第一轮提问');

    // 背景網路請求返回後，無縫更新至最新游標且分頁（loadOlder）偏移完全一致。
    catchUpGate.complete();
    await pumpEventQueue();

    expect(logEvents(secondFeed.events), hasLength(4));
    expect(secondFeed.timeline.items.whereType<UserItem>().map((i) => i.text), ['第一轮提问', '后台新提问']);

    api.pages['/sessions/s1/transcript?before=1000&prompts=3'] = _transcriptPage(
      start: 0,
      cursor: 1000,
      more: false,
      roundsBefore: 0,
      events: _roundJson(0, '最早的提问', '最早的回复'),
    );
    await secondFeed.loadOlder();
    expect(secondFeed.start, 0);
    expect(secondFeed.more, isFalse);
    expect(secondFeed.timeline.items.whereType<UserItem>().map((i) => i.text), ['最早的提问', '第一轮提问', '后台新提问']);
  });

  test('預取剛完成尚未消費時打開 TranscriptFeed：第 0 幀 0ms 同步命中且不重複發送第二次 GET', () async {
    final api = _GatedTranscriptApi();
    final space = _TestSpace(api);
    api.pages['/sessions/s2/transcript'] = _transcriptPage(events: _roundJson(1, '悬停预取提问', '悬停预取回复'));

    await TranscriptSnapshotCache.shared.prefetch(space, 's2', agent: 'codex');
    expect(api.transcriptGets('s2'), 1);

    final feed = TranscriptFeed(space, 's2');
    addTearDown(feed.dispose);
    // 第 0 幀同步就緒。
    expect(feed.loaded, isTrue);
    expect(feed.timeline.items.whereType<AssistantItem>().single.text, '悬停预取回复');

    await pumpEventQueue();
    // 直接消費剛完成的預取結果，不發第二次請求，並正常送出 WebSocket follow。
    expect(api.transcriptGets('s2'), 1);
    expect(space.sentMessages, [
      {'type': 'follow', 'id': 's2', 'cursor': 2000},
    ]);
  });

  test('LRU 容量上限、總事件數上限、12 秒新鮮度、併發預取上限與略過 agent == shell', () async {
    final api = _GatedTranscriptApi();
    final space = _TestSpace(api)
      ..sessions = [
        _makeSession('sh-1', '终端会话', agent: 'shell'),
        _makeSession('c-1', '对话一', agent: 'claude'),
        _makeSession('c-2', '对话二', agent: 'claude'),
      ];

    // 1. shell 會話無論顯式傳入 agent 或由 space.sessions 推斷，皆完全略過預取。
    expect(await TranscriptSnapshotCache.shared.prefetch(space, 'sh-1', agent: 'shell'), isNull);
    expect(await TranscriptSnapshotCache.shared.prefetch(space, 'sh-1'), isNull);
    expect(api.asked, isEmpty);

    // 2. 背景同時預取限制為 1，快速連續觸發不會送出多個並發 HTTP GET。
    final gate1 = Completer<void>();
    api.gates['/sessions/c-1/transcript'] = gate1;
    api.pages['/sessions/c-1/transcript'] = _transcriptPage(events: _roundJson(1, 'q1', 'a1'));
    api.pages['/sessions/c-2/transcript'] = _transcriptPage(events: _roundJson(1, 'q2', 'a2'));

    final p1 = TranscriptSnapshotCache.shared.prefetch(space, 'c-1', agent: 'claude');
    final p2 = TranscriptSnapshotCache.shared.prefetch(space, 'c-2', agent: 'claude');
    expect(api.transcriptGets('c-1'), 1);
    expect(api.transcriptGets('c-2'), 0);
    expect(await p2, isNull);
    gate1.complete();
    await p1;

    // 3. 12 秒內新鮮快取不重抓；超過 12 秒後允許預取刷新。
    var now = DateTime.fromMillisecondsSinceEpoch(testNow, isUtc: true);
    await withClock(Clock(() => now), () async {
      final cache = TranscriptSnapshotCache(maxEntries: 3, maxTotalEvents: 10);
      api.pages['/sessions/ttl/transcript'] = _transcriptPage(events: _roundJson(1, 'q', 'a'));

      await cache.prefetch(space, 'ttl', agent: 'claude');
      expect(api.transcriptGets('ttl'), 1);

      now = now.add(const Duration(seconds: 5));
      await cache.prefetch(space, 'ttl', agent: 'claude');
      expect(api.transcriptGets('ttl'), 1);

      now = now.add(const Duration(seconds: 8)); // 合計 13 秒 > 12 秒
      await cache.prefetch(space, 'ttl', agent: 'claude');
      expect(api.transcriptGets('ttl'), 2);
    });

    // 4. LRU 條目上限與總事件數上限驅逐最久未使用項目。
    final bounded = TranscriptSnapshotCache(maxEntries: 3, maxTotalEvents: 10, maxEventsPerEntry: 6);
    TranscriptSnapshot snap(String id, int eventCount) => TranscriptSnapshot(
      agentSessionId: 'conv-$id',
      parser: 1,
      start: 0,
      cursor: eventCount * 100,
      more: false,
      roundsBefore: 0,
      defaults: null,
      cliStatus: null,
      cliStatusAt: null,
      statusLine: null,
      events: <TranscriptEvent>[for (var i = 0; i < eventCount; i++) UserEvent(uuid: '$id-$i', text: 'msg $i')],
    );

    bounded.put(space, 'a', snap('a', 3));
    bounded.put(space, 'b', snap('b', 3));
    bounded.put(space, 'c', snap('c', 3));
    expect(bounded.entryCount, 3);
    expect(bounded.totalEvents, 9);

    // 讀取 'a' 使其升為最近使用；接著放入 4 筆事件的 'd'（總數 13 > 10），應驅逐最舊的 'b'（剩 10 筆、3 個會話）。
    expect(bounded.get(space, 'a'), isNotNull);
    bounded.put(space, 'd', snap('d', 4));
    expect(bounded.get(space, 'b'), isNull);
    expect(bounded.get(space, 'a'), isNotNull);
    expect(bounded.get(space, 'c'), isNotNull);
    expect(bounded.get(space, 'd'), isNotNull);
    expect(bounded.entryCount, 3);
    expect(bounded.totalEvents, 10);
  });

  testWidgets('Sidebar 與 SessionTabs：快速滑過 <80ms 零請求、停留 >=80ms 自動預取、按下 0ms 立即預取，且略過當前與 shell 會話', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _GatedTranscriptApi();
    for (final id in ['s1', 's2', 's3']) {
      api.pages['/sessions/$id/transcript'] = _transcriptPage(events: _roundJson(1, 'q-$id', 'a-$id'));
    }
    final s1 = _makeSession('s1', '当前活跃会话', agent: 'claude');
    final s2 = _makeSession('s2', '目标预取会话二', agent: 'claude');
    final s3 = _makeSession('s3', '目标预取会话三', agent: 'codex');
    final sh = _makeSession('sh', '纯终端会话', agent: 'shell');

    final space = _TestSpace(api)
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..projects = const [Project(id: 'p1', name: 'tap-code', path: '/srv/tap-code')]
      ..sessions = [s1, s2, s3, sh];
    final workspace = _TestWorkspace(space);
    addTearDown(workspace.dispose);

    final prefetchedTabs = <String>[];
    await tester.pumpWidget(
      _desktopTestApp(
        Column(
          children: [
            SessionTabs(
              sessions: [s1, s2, sh],
              everyone: space.sessions,
              placeOf: (_) => 'tap-code',
              activeId: 's1',
              onSelect: (_) {},
              onClose: (_) {},
              onEnd: (_) async {},
              onKeepOnly: (_, _) {},
              onMove: (_, _) {},
              onNew: () {},
              onPrefetch: (session) => prefetchedTabs.add(session.id),
            ),
            Expanded(
              child: SizedBox(
                width: 280,
                child: Sidebar(
                  workspace: workspace,
                  activeId: 's1',
                  openIds: const {'s1', 's2', 'sh'},
                  mobile: false,
                  onSelect: (_) {},
                  onClose: () {},
                  onNew: (_) {},
                  onMissing: (_) {},
                ),
              ),
            ),
          ],
        ),
      ),
    );

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await tester.pump();

    // 1. 快速滑過側欄「目标预取会话二」（僅停 40ms < 80ms），接著移到「纯终端会话」停 100ms、再移到「当前活跃会话」停 100ms：0 次請求！
    final sidebarS2 = find.descendant(of: find.byType(Sidebar), matching: find.text('目标预取会话二'));
    final sidebarShell = find.descendant(of: find.byType(Sidebar), matching: find.text('纯终端会话'));
    final sidebarActive = find.descendant(of: find.byType(Sidebar), matching: find.text('当前活跃会话'));
    final sidebarS3 = find.descendant(of: find.byType(Sidebar), matching: find.text('目标预取会话三'));

    await mouse.moveTo(tester.getCenter(sidebarS2));
    await tester.pump(const Duration(milliseconds: 40));
    await mouse.moveTo(tester.getCenter(sidebarShell));
    await tester.pump(const Duration(milliseconds: 100));
    await mouse.moveTo(tester.getCenter(sidebarActive));
    await tester.pump(const Duration(milliseconds: 100));
    expect(api.asked.where((path) => path.contains('/transcript')), isEmpty);

    // 2. 在「目标预取会话三」停留滿 85ms（>= 80ms）：自動觸發 1 次預取。
    await mouse.moveTo(tester.getCenter(sidebarS3));
    await tester.pump(const Duration(milliseconds: 85));
    expect(api.transcriptGets('s3'), 1);

    // 3. 在頁籤列按下（PointerDown 尚未放開）「目标预取会话二」：第 0ms 當下立即觸發預取；按下 shell 與當前頁籤則略過。
    final tabS2 = find.descendant(of: find.byType(SessionTabs), matching: find.text('目标预取会话二'));
    final tabShell = find.descendant(of: find.byType(SessionTabs), matching: find.text('纯终端会话'));
    final tabActive = find.descendant(of: find.byType(SessionTabs), matching: find.text('当前活跃会话'));

    final downS2Center = tester.getCenter(tabS2);
    final downShellCenter = tester.getCenter(tabShell);
    final downActiveCenter = tester.getCenter(tabActive);

    await mouse.down(downS2Center);
    expect(prefetchedTabs, ['s2']);
    await mouse.up();

    await mouse.down(downShellCenter);
    await mouse.up();
    await mouse.down(downActiveCenter);
    await mouse.up();
    expect(prefetchedTabs, ['s2']);

    await mouse.moveTo(Offset.zero);
    await tester.pump();
  });
}
