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
import 'package:tap_code/logic/transcript.dart'
    show AssistantEvent, AssistantItem, TranscriptEvent, UserEvent, UserItem, logEvents;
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

  testWidgets('手機觸控 Sidebar：上下滑動清單、左右滑開列與長按皆零請求；點擊未開會話僅 1 次請求；已打開會話零預取', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(() => tester.pumpWidget(const SizedBox()));

    final api = _GatedTranscriptApi();
    final sessions = [for (var i = 0; i < 30; i++) _makeSession('s$i', '会话编号$i号')];
    for (final s in sessions) {
      api.pages['/sessions/${s.id}/transcript'] = _transcriptPage(events: _roundJson(1, 'q-${s.id}', 'a-${s.id}'));
    }
    final space = _TestSpace(api)
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..projects = const [Project(id: 'p1', name: 'tap-code', path: '/srv/tap-code')]
      ..sessions = sessions;
    final workspace = _TestWorkspace(space);
    addTearDown(workspace.dispose);

    // 模擬 s0（當前）、s1、s2 已打開並持有持續更新的 TranscriptFeed。
    final openFeed1 = TranscriptFeed(space, 's1');
    final openFeed2 = TranscriptFeed(space, 's2');
    addTearDown(openFeed1.dispose);
    addTearDown(openFeed2.dispose);
    await tester.pump();
    api.asked.clear();

    final openedOnSelect = <TranscriptFeed>[];
    addTearDown(() {
      for (final f in openedOnSelect) {
        f.dispose();
      }
    });

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, inner) => UiScale(
          touch: true,
          child: TapThemeScope(brightness: Brightness.light, child: inner!),
        ),
        home: Sidebar(
          workspace: workspace,
          activeId: 's0',
          openIds: const {'s0', 's1', 's2'},
          mobile: true,
          onSelect: (selected) {
            if (!const {'s0', 's1', 's2'}.contains(selected.id)) {
              openedOnSelect.add(TranscriptFeed(space, selected.id));
            }
          },
          onClose: () {},
          onNew: (_) {},
          onMissing: (_) {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));

    List<String> transcriptRequests() => api.asked.where((p) => p.endsWith('/transcript')).toList();

    // 1. 觸控上下滑動會話清單 5 次：沒有打開任何會話，必須零次對話下載。
    for (var i = 0; i < 5; i++) {
      final finger = await tester.startGesture(Offset(180, 560.0 - i * 40), kind: PointerDeviceKind.touch);
      for (var k = 0; k < 6; k++) {
        await finger.moveBy(Offset(0, i.isEven ? -24 : 24));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await finger.up();
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(transcriptRequests(), isEmpty, reason: '觸控上下滑動清單不應預取任何對話');

    // 2. 觸控左右滑開一列（SwipeItem 露出列動作）：零次對話下載。
    final targetRow = find.text('会话编号4号').first;
    final swipeCenter = tester.getCenter(targetRow);
    final horiz = await tester.startGesture(swipeCenter, kind: PointerDeviceKind.touch);
    for (var k = 0; k < 6; k++) {
      await horiz.moveBy(const Offset(22, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await horiz.up();
    await tester.pump(const Duration(milliseconds: 250));
    expect(transcriptRequests(), isEmpty, reason: '觸控左右滑開列動作不應預取對話');

    // 3. 觸控長按一列打開選單（>500ms）：零次對話下載。
    final holdRow = find.text('会话编号5号').first;
    final holdGesture = await tester.startGesture(tester.getCenter(holdRow), kind: PointerDeviceKind.touch);
    await tester.pump(const Duration(milliseconds: 560));
    await holdGesture.up();
    await tester.pump(const Duration(milliseconds: 100));
    expect(transcriptRequests(), isEmpty, reason: '觸控長按打開選單不應預取對話');
    // 點空白處收起長按選單。
    await tester.tapAt(const Offset(10, 10));
    await tester.pump(const Duration(milliseconds: 250));

    // 4. 點擊已經打開、內容持續更新的會話（s1）：不必重新預取，零請求。
    await tester.tap(find.text('会话编号1号').first, kind: PointerDeviceKind.touch);
    await tester.pump();
    expect(transcriptRequests(), isEmpty, reason: '已打開且持續更新的會話不應重抓');

    // 5. 觸控點擊未打開的會話（s6）：預取與打開會話共用在途請求，總計僅 1 次請求。
    await tester.tap(find.text('会话编号6号').first, kind: PointerDeviceKind.touch);
    await tester.pump();
    await tester.pump();
    expect(transcriptRequests(), ['/sessions/s6/transcript']);
  });

  testWidgets('SessionTabs：觸控橫向捲動零預取、觸控點擊預取 1 次、已打開持續更新的會話零預取且滑鼠維持現狀', (tester) async {
    tester.view.physicalSize = const Size(520, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(() => tester.pumpWidget(const SizedBox()));

    final api = _GatedTranscriptApi();
    final sessions = [for (var i = 0; i < 8; i++) _makeSession('t$i', '页签会话标题第$i项')];
    for (final s in sessions) {
      api.pages['/sessions/${s.id}/transcript'] = _transcriptPage(events: _roundJson(1, 'q-${s.id}', 'a-${s.id}'));
    }
    final space = _TestSpace(api)
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..sessions = sessions;

    // t0（當前）與 t1 已掛載並持有持續更新的 TranscriptFeed；t2..t7 為僅保留頁籤但未掛載的會話。
    final liveT0 = TranscriptFeed(space, 't0');
    final liveT1 = TranscriptFeed(space, 't1');
    addTearDown(liveT0.dispose);
    addTearDown(liveT1.dispose);
    await tester.pump();
    api.asked.clear();

    final selected = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, inner) => UiScale(
          touch: true,
          child: TapThemeScope(brightness: Brightness.light, child: inner!),
        ),
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 480,
            child: SessionTabs(
              sessions: sessions,
              everyone: sessions,
              placeOf: (_) => 'tap-code',
              activeId: 't0',
              liveIds: const {'t0', 't1'},
              onSelect: selected.add,
              onClose: (_) {},
              onEnd: (_) async {},
              onKeepOnly: (_, _) {},
              onMove: (_, _) {},
              onNew: () {},
              onPrefetch: (s) => unawaited(TranscriptSnapshotCache.shared.prefetch(space, s.id, agent: s.agent)),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    List<String> transcriptRequests() => api.asked.where((p) => p.endsWith('/transcript')).toList();

    // 1. 觸控在頁籤列橫向滑動捲動：零預取，也不誤觸切換頁籤。
    final tab2Center = tester.getCenter(find.text('页签会话标题第2项'));
    final drag = await tester.startGesture(tab2Center, kind: PointerDeviceKind.touch);
    for (var k = 0; k < 5; k++) {
      await drag.moveBy(const Offset(-28, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await drag.up();
    await tester.pump(const Duration(milliseconds: 100));
    expect(transcriptRequests(), isEmpty, reason: '觸控橫向捲動頁籤列不應預取');
    expect(selected, isEmpty, reason: '觸控橫向捲動頁籤列不應誤觸切換');

    // 2. 滑鼠與觸控點選已掛載持續更新的 t1（以及快取層直接對已開啟 TranscriptFeed 呼叫 prefetch）：皆不應重複預取。
    await TranscriptSnapshotCache.shared.prefetch(space, 't1', agent: 'claude');
    expect(transcriptRequests(), isEmpty);
    final t1Finder = find.text('页签会话标题第1项');
    if (t1Finder.evaluate().isNotEmpty) {
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(t1Finder));
      await tester.pump(const Duration(milliseconds: 90));
      await mouse.down(tester.getCenter(t1Finder));
      await mouse.up();
      await tester.pump();
      expect(transcriptRequests(), isEmpty, reason: '已掛載持續更新的頁籤會話不應預取');
    }

    // 3. 觸控點擊未掛載的頁籤：確定是點擊時才預取 1 次。
    final targetTab = find.text('页签会话标题第3项');
    await tester.tap(targetTab, kind: PointerDeviceKind.touch);
    await tester.pump();
    expect(transcriptRequests(), ['/sessions/t3/transcript']);
    expect(selected.last, 't3');
  });

  test('超過 1000 則的長對話更新時移除舊快照：重新打開不先顯示舊內容與舊工作中狀態', () async {
    final api = _GatedTranscriptApi();
    Map<String, dynamic> rangePage(int from, int to, {required String cli}) => <String, dynamic>{
      'available': true,
      'agentSessionId': 'conv-long',
      'parser': 1,
      'start': from,
      'cursor': to * 100,
      'size': to * 100,
      'more': false,
      'cliStatus': cli,
      'events': [
        for (var i = from; i < to; i++) {'kind': 'assistant', 'uuid': 'a$i', 'at': i * 1000, 'text': '第 $i 則'},
      ],
    };

    final listeners = <void Function(Map<String, dynamic>)>[];
    final pushSpace = _ListeningTestSpace(api, listeners);
    api.pages['/sessions/s-long/transcript'] = rangePage(0, 990, cli: 'busy');

    final first = TranscriptFeed(pushSpace, 's-long');
    await pumpEventQueue();
    expect(logEvents(first.events), hasLength(990));
    expect(first.cliStatus, 'busy');

    // 持續收到即時推送跨過 1000 則（至 1100 則）並轉為 idle。
    for (var i = 990; i < 1100; i += 10) {
      final page = rangePage(i, i + 10, cli: i >= 1090 ? 'idle' : 'busy')..['start'] = i * 100;
      for (final on in List.of(listeners)) {
        on({'type': 'transcript', 'id': 's-long', 'page': page});
      }
    }
    expect(logEvents(first.events), hasLength(1100));
    expect(first.cliStatus, 'idle');
    first.dispose();

    // 重新打開：超過單筆快取上限時舊的 1000 則 busy 快照必須已被移除，不可在載入完成前閃現舊內容與工作中狀態。
    final reopenGate = Completer<void>();
    api.gates['/sessions/s-long/transcript'] = reopenGate;
    api.pages['/sessions/s-long/transcript'] = rangePage(0, 1100, cli: 'idle');

    final again = TranscriptFeed(pushSpace, 's-long');
    addTearDown(again.dispose);
    expect(again.loaded, isFalse, reason: '超過快取上限後舊快照應已移除，不應水合過期的 1000 則快照');
    expect(logEvents(again.events), isEmpty);
    expect(again.cliStatus, isNot('busy'));

    reopenGate.complete();
    await pumpEventQueue();
    expect(again.loaded, isTrue);
    expect(logEvents(again.events), hasLength(1100));
    expect(again.cliStatus, 'idle');
  });

  test('較晚回來的舊預取不覆蓋同對話較新快照（依 parser 與 cursor 判斷），換對話或解析版本升級時正確更新或清除', () async {
    var now = DateTime.fromMillisecondsSinceEpoch(testNow, isUtc: true);
    await withClock(Clock(() => now), () async {
      final api = _GatedTranscriptApi();
      final listeners = <void Function(Map<String, dynamic>)>[];
      final space = _ListeningTestSpace(api, listeners);

      // 1. 先讓快取存有一筆超過 12s TTL 的快照（cursor: 2000），觸發一筆慢速背景預取（將回傳 cursor: 2100, busy）。
      api.pages['/sessions/s-race/transcript'] = _transcriptPage(
        agentSessionId: 'conv-1',
        start: 1000,
        cursor: 2000,
        events: _roundJson(1, 'q1', 'a1'),
      )..['cliStatus'] = 'busy';
      await TranscriptSnapshotCache.shared.prefetch(space, 's-race', agent: 'claude');
      expect(TranscriptSnapshotCache.shared.get(space, 's-race')?.cursor, 2000);

      now = now.add(const Duration(seconds: 15));
      final slowPrefetchGate = Completer<void>();
      api.gates['/sessions/s-race/transcript'] = slowPrefetchGate;
      api.pages['/sessions/s-race/transcript'] = _transcriptPage(
        agentSessionId: 'conv-1',
        start: 1000,
        cursor: 2100,
        events: _roundJson(1, 'q1', 'a1-old-prefetch'),
      )..['cliStatus'] = 'busy';
      final slowPrefetch = TranscriptSnapshotCache.shared.prefetch(space, 's-race', agent: 'claude');

      // 慢速預取尚未回來時，快取已由較新的頁面更新至 cursor: 2800, idle。
      TranscriptSnapshotCache.shared.put(
        space,
        's-race',
        TranscriptSnapshot(
          agentSessionId: 'conv-1',
          parser: 1,
          start: 1000,
          cursor: 2800,
          more: true,
          roundsBefore: 4,
          defaults: null,
          cliStatus: 'idle',
          cliStatusAt: null,
          statusLine: null,
          events: [
            UserEvent(uuid: 'u1', text: 'q1'),
            AssistantEvent(uuid: 'a2', text: '最新回覆 2800'),
          ],
        ),
      );

      // 慢速預取終於返回（cursor: 2100 < 2800）：不可蓋掉 cursor: 2800 的新快照，也不可留下舊的 unconsumedPrefetchJson。
      api.gates.remove('/sessions/s-race/transcript');
      api.pages['/sessions/s-race/transcript'] = _transcriptPage(
        agentSessionId: 'conv-1',
        start: 1000,
        cursor: 2800,
        events: [
          {'kind': 'user', 'uuid': 'u1', 'at': 1000, 'text': 'q1'},
          {'kind': 'assistant', 'uuid': 'a2', 'at': 1500, 'text': '最新回覆 2800'},
        ],
      )..['cliStatus'] = 'idle';
      slowPrefetchGate.complete();
      await slowPrefetch;

      final afterLateCursor = TranscriptSnapshotCache.shared.get(space, 's-race')!;
      expect(afterLateCursor.cursor, 2800);
      expect(afterLateCursor.cliStatus, 'idle');
      expect((afterLateCursor.events.last as AssistantEvent).text, '最新回覆 2800');

      // 2. 解析版本（parser）升級（1 -> 2）時：即使 cursor 相同甚至較小，也應以新版 parser 取代；而舊版 parser (1 < 2) 的晚到預取不得反蓋。
      now = now.add(const Duration(seconds: 15));
      final oldParserGate = Completer<void>();
      api.gates['/sessions/s-race/transcript'] = oldParserGate;
      api.pages['/sessions/s-race/transcript'] = _transcriptPage(
        agentSessionId: 'conv-1',
        start: 1000,
        cursor: 2900,
        events: _roundJson(1, 'q1', '來自舊 parser v1'),
      )..['parser'] = 1;
      final oldParserPrefetch = TranscriptSnapshotCache.shared.prefetch(space, 's-race', agent: 'claude');

      TranscriptSnapshotCache.shared.put(
        space,
        's-race',
        TranscriptSnapshot(
          agentSessionId: 'conv-1',
          parser: 2,
          start: 1000,
          cursor: 2800,
          more: true,
          roundsBefore: 4,
          defaults: null,
          cliStatus: 'idle',
          cliStatusAt: null,
          statusLine: null,
          events: [AssistantEvent(uuid: 'a-v2', text: '新版 parser v2 結果')],
        ),
      );

      api.gates.remove('/sessions/s-race/transcript');
      oldParserGate.complete();
      await oldParserPrefetch;

      final afterOldParser = TranscriptSnapshotCache.shared.get(space, 's-race')!;
      expect(afterOldParser.parser, 2);
      expect((afterOldParser.events.single as AssistantEvent).text, '新版 parser v2 結果');

      // 3. 換了對話（agentSessionId: conv-1 -> conv-2）：新對話 cursor 較小（300 < 2800）仍必須正常覆蓋舊對話。
      TranscriptSnapshotCache.shared.put(
        space,
        's-race',
        TranscriptSnapshot(
          agentSessionId: 'conv-2',
          parser: 2,
          start: 0,
          cursor: 300,
          more: false,
          roundsBefore: 0,
          defaults: null,
          cliStatus: 'idle',
          cliStatusAt: null,
          statusLine: null,
          events: [AssistantEvent(uuid: 'a-new-conv', text: '新對話內容')],
        ),
      );
      final switched = TranscriptSnapshotCache.shared.get(space, 's-race')!;
      expect(switched.agentSessionId, 'conv-2');
      expect(switched.cursor, 300);

      // 4. 解析版本改變且新頁面超過單筆 1000 則上限時，也必須清除舊 parser 快照。
      TranscriptSnapshotCache.shared.put(
        space,
        's-race',
        TranscriptSnapshot(
          agentSessionId: 'conv-2',
          parser: 3,
          start: 0,
          cursor: 300,
          more: false,
          roundsBefore: 0,
          defaults: null,
          cliStatus: 'idle',
          cliStatusAt: null,
          statusLine: null,
          events: [for (var i = 0; i < 1005; i++) UserEvent(uuid: 'u$i', text: 'm$i')],
        ),
      );
      expect(TranscriptSnapshotCache.shared.get(space, 's-race'), isNull);
    });
  });

  test('已打開對話收到 reset: true 且游標較小的新頁面時取代舊快照：關閉後重開第一格即顯示新內容', () async {
    final api = _GatedTranscriptApi();
    final listeners = <void Function(Map<String, dynamic>)>[];
    final space = _ListeningTestSpace(api, listeners);

    // 初始載入較大游標（cursor: 5000）的舊紀錄。
    api.pages['/sessions/s-reset/transcript'] = _transcriptPage(
      agentSessionId: 'conv-reset',
      start: 0,
      cursor: 5000,
      events: [
        {'kind': 'user', 'uuid': 'u-old', 'at': 1000, 'text': '重寫前的舊提問'},
        {'kind': 'assistant', 'uuid': 'a-old', 'at': 1500, 'text': '重寫前較長的舊回覆'},
      ],
    );

    final first = TranscriptFeed(space, 's-reset');
    await pumpEventQueue();
    expect(first.loaded, isTrue);
    expect((logEvents(first.events).last as AssistantEvent).text, '重寫前較長的舊回覆');
    expect(TranscriptSnapshotCache.shared.get(space, 's-reset')?.cursor, 5000);

    // 紀錄檔在磁碟被重寫變短：後端 Window::After 推送 reset: true 且游標較小（cursor: 420 < 5000）。
    for (final on in List.of(listeners)) {
      on({
        'type': 'transcript',
        'id': 's-reset',
        'page': {
          'available': true,
          'agentSessionId': 'conv-reset',
          'parser': 1,
          'start': 0,
          'cursor': 420,
          'size': 420,
          'reset': true,
          'more': false,
          'cliStatus': 'idle',
          'events': [
            {'kind': 'user', 'uuid': 'u-new', 'at': 2000, 'text': '重寫後的新提問'},
            {'kind': 'assistant', 'uuid': 'a-new', 'at': 2500, 'text': '重寫後變短的新回覆'},
          ],
        },
      });
    }
    expect((logEvents(first.events).last as AssistantEvent).text, '重寫後變短的新回覆');
    first.dispose();

    // 關閉後重新打開（網路請求尚未返回前）：第一格就必須水合重寫後的新內容，絕不可顯示已不存在的舊內容。
    final reopenGate = Completer<void>();
    api.gates['/sessions/s-reset/transcript'] = reopenGate;
    api.pages['/sessions/s-reset/transcript'] = _transcriptPage(
      agentSessionId: 'conv-reset',
      start: 0,
      cursor: 420,
      events: [
        {'kind': 'user', 'uuid': 'u-new', 'at': 2000, 'text': '重寫後的新提問'},
        {'kind': 'assistant', 'uuid': 'a-new', 'at': 2500, 'text': '重寫後變短的新回覆'},
      ],
    );

    final reopened = TranscriptFeed(space, 's-reset');
    addTearDown(reopened.dispose);
    expect(reopened.loaded, isTrue);
    final hydratedEvents = logEvents(reopened.events);
    expect(hydratedEvents, hasLength(2));
    expect((hydratedEvents.first as UserEvent).text, '重寫後的新提問');
    expect((hydratedEvents.last as AssistantEvent).text, '重寫後變短的新回覆');

    reopenGate.complete();
    await pumpEventQueue();
    expect((logEvents(reopened.events).last as AssistantEvent).text, '重寫後變短的新回覆');
  });
}

class _ListeningTestSpace extends _TestSpace {
  _ListeningTestSpace(super.fakeApi, this.listeners);

  final List<void Function(Map<String, dynamic>)> listeners;

  @override
  void listen(void Function(Map<String, dynamic>) on) => listeners.add(on);

  @override
  void unlisten(void Function(Map<String, dynamic>) on) => listeners.remove(on);
}
