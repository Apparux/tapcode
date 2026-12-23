// 排隊訊息回到輸入卡上方待發送清單、CLI 空閒直接送出立即顯示「已发送」且紀錄回來不重複（含統籌對話分頁與一般會話）。
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/api/stream.dart' show SessionStream;
import 'package:tap_code/logic/inspector.dart' show clearInspectorViews;
import 'package:tap_code/logic/team_session.dart' show teamRoleUpdatedHead, teamUserLine;
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/pages/session/queue_panel.dart' show QueuePanel;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/team/team_lead.dart';
import 'package:tap_code/platform/platform.dart' show TapSocket;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

class _TestApi extends FakeApi {
  final posts = <(String, Object?)>[];
  final puts = <(String, Object?)>[];
  final deletes = <String>[];
  final gets = <String, Object? Function()>{};

  Future<Object?> Function(String path, Object? body)? onPost;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    final handler = gets[path];
    if (handler != null) return handler() as T;
    return super.get<T>(path, wait: wait);
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    posts.add((path, body));
    if (onPost != null) return await onPost!(path, body) as T;
    return super.post<T>(path, body, wait);
  }

  @override
  Future<T> put<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    puts.add((path, body));
    return <String, Object?>{} as T;
  }

  @override
  Future<T> delete<T>(String path, [Duration wait = Api.timeout]) async {
    deletes.add(path);
    return <String, Object?>{} as T;
  }
}

class _TestSpace extends ServerSpace {
  _TestSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    capabilities = const {'teamLeaderControl': true, 'transcriptOwnPrompts': true};
  }

  final _TestApi fake;
  final listeners = <void Function(Map<String, dynamic> message)>[];

  @override
  Api get api => fake;

  @override
  void listen(void Function(Map<String, dynamic> message) listener) {
    listeners.add(listener);
    super.listen(listener);
  }

  @override
  void unlisten(void Function(Map<String, dynamic> message) listener) {
    listeners.remove(listener);
    super.unlisten(listener);
  }

  void push(Map<String, dynamic> message) {
    for (final listener in List.of(listeners)) {
      listener(message);
    }
  }
}

class _FakeSocket implements TapSocket {
  _FakeSocket(this.submits);

  final List<String> submits;
  final _incoming = StreamController<Object>.broadcast();
  var _closed = false;

  @override
  Stream<Object> get messages => _incoming.stream;

  void _emit(Map<String, Object?> payload) {
    if (_closed || _incoming.isClosed) return;
    _incoming.add(jsonEncode(payload));
  }

  @override
  void add(Object data) {
    if (_closed || data is! String) return;
    final msg = jsonDecode(data) as Map<String, dynamic>;
    switch (msg['type']) {
      case 'auth':
        scheduleMicrotask(() {
          _emit({
            'type': 'attached',
            'session': {'status': 'running'},
            'attachmentId': 'att_1',
            'latest': 0,
          });
          _emit({'type': 'size', 'cols': 80, 'rows': 24});
          _emit({'type': 'control', 'mine': true, 'occupied': true});
          _emit({'type': 'status', 'status': 'running'});
        });
      case 'acquire' || 'takeover':
        scheduleMicrotask(() => _emit({'type': 'control', 'mine': true, 'occupied': true}));
      case 'submit':
        submits.add(msg['text'] as String);
        scheduleMicrotask(() => _emit({'type': 'input_ack', 'id': msg['id']}));
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _incoming.close();
  }
}

const _t0 = 1_800_000_000_000;

Session _session({
  required String id,
  required String cliState,
  List<Map<String, Object?>> queue = const [],
  String? teamId,
}) => Session.fromJson({
  'id': id,
  'name': teamId != null ? '统筹' : '普通会话',
  'agent': 'claude',
  'directory': '/srv/app',
  'status': 'running',
  'createdAt': _t0,
  'teamId': ?teamId,
  'cli': {'state': cliState, 'since': _t0},
  'queue': queue,
});

Map<String, Object?> _teamDetail(String leaderId) => {
  'id': 'team_1',
  'name': 'HOH开发组',
  'projectId': 'p1',
  'status': 'active',
  'createdAt': _t0 - 200000,
  'updatedAt': _t0,
  'lastSeq': 1,
  'hasOlder': false,
  'stats': {'totalTasks': 0, 'doneTasks': 0, 'runningMembers': 0, 'waitingApprovals': 0, 'blockedTasks': 0},
  'members': [
    {
      'sessionId': leaderId,
      'displayName': '统筹',
      'role': 'leader',
      'useWorktree': false,
      'sortOrder': 0,
      'agent': 'claude',
      'status': 'running',
      'liveState': 'idle',
    },
  ],
  'tasks': <Object>[],
  'events': <Object>[],
};

Map<String, Object?> _page(int start, int cursor, List<Map<String, Object?>> events) => {
  'parser': 1,
  'available': true,
  'agentSessionId': 'conv_1',
  'start': start,
  'cursor': cursor,
  'size': cursor,
  'more': false,
  'events': events,
};

Widget _app({required _TestSpace space, required Session session, TeamLeadSetup? team}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: true,
    child: TapThemeScope(brightness: Brightness.dark, child: child!),
  ),
  home: SessionScreen(
    space: space,
    session: session,
    teamLead: team,
    now: _t0,
    waiting: 0,
    visible: true,
    onMenu: () {},
    onMissing: (_) {},
  ),
);

Future<void> _settle(WidgetTester tester, [int steps = 6]) async {
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  late List<String> submits;

  setUp(() {
    clearInspectorViews();
    submits = <String>[];
    SessionStream.debugConnect = (_, _) async => _FakeSocket(submits);
  });

  tearDown(() {
    SessionStream.debugConnect = null;
    clearInspectorViews();
  });

  testWidgets('統籌對話分頁：CLI 空閒送出經後端佇列落地後立即消掉「已发送」，不出現兩則重複氣泡', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _TestApi();
    final space = _TestSpace(api);
    addTearDown(space.dispose);
    final team = TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []);

    api.gets['/teams/team_1'] = () => _teamDetail('s_lead');
    api.gets['/sessions/s_lead/transcript'] = () => _page(0, 100, [
      {'kind': 'user', 'uuid': 'u0', 'at': _t0 - 10000, 'text': '上一轮问题'},
      {'kind': 'assistant', 'uuid': 'a0', 'at': _t0 - 8000, 'text': '上一轮回复'},
      {'kind': 'turn', 'at': _t0 - 7000, 'ms': 3000},
    ]);
    api.onPost = (path, body) async => {
      'event': {
        'seq': 2,
        'teamId': 'team_1',
        'kind': 'user_msg',
        'sessionId': 's_lead',
        'createdAt': _t0,
        'payload': {'text': (body as Map)['text'], 'targetSessionId': 's_lead', 'targetName': '统筹'},
      },
      'targetSessionId': 's_lead',
      'targetName': '统筹',
      'queued': false,
    };

    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(id: 's_lead', cliState: 'idle', teamId: 'team_1'),
        team: team,
      ),
    );
    await _settle(tester, 8);

    // 1. CLI 空閒時送出訊息：立即顯示 1 則「已发送」暫時氣泡。
    const prompt = '後台命令是什麼還在跑，很久了';
    await tester.enterText(find.byType(EditableText), prompt);
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await _settle(tester, 6);

    expect(find.text(prompt), findsOneWidget);
    expect(find.text('已发送'), findsOneWidget);

    // 2. 模擬後端真實行為：POST /teams/team_1/messages 在 CLI 空閒時也經由 session.queue（pending -> sending -> 離隊）送進 PTY。
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(
          id: 's_lead',
          cliState: 'idle',
          teamId: 'team_1',
          queue: const [
            {'id': 'q1', 'text': prompt, 'at': _t0, 'state': 'pending', 'source': 'user'},
          ],
        ),
        team: team,
      ),
    );
    await _settle(tester, 3);
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(
          id: 's_lead',
          cliState: 'idle',
          teamId: 'team_1',
          queue: const [
            {'id': 'q1', 'text': prompt, 'at': _t0, 'state': 'sending', 'source': 'user'},
          ],
        ),
        team: team,
      ),
    );
    await _settle(tester, 3);
    // 對話裡始終只有 1 則「已发送」，沒有補建第二則氣泡，且輸入卡上方不閃現矛盾的「排队 1 条 · 即将发送」。
    expect(find.text('已发送'), findsOneWidget);
    expect(find.textContaining('排队中 ·'), findsNothing);
    expect(find.byType(QueuePanel), findsNothing);

    // 3. 紀錄寫入正式 UserItem 且統籌 CLI 開始工作（busy），隨後佇列清空。
    space.push({
      'type': 'transcript',
      'id': 's_lead',
      'page': _page(100, 200, [
        {'kind': 'user', 'uuid': 'u1', 'at': _t0 + 500, 'text': prompt},
        {'kind': 'tool', 'uuid': 't1', 'at': _t0 + 1000, 'id': 'bash_1', 'name': 'Bash', 'summary': 'ps -eo pid,args'},
      ]),
    });
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(id: 's_lead', cliState: 'busy', teamId: 'team_1'),
        team: team,
      ),
    );
    await _settle(tester, 6);

    // 關鍵斷言：正式氣泡出現後「已发送」立即消失，整頁只剩 1 則，即使 CLI 仍在工作中也不重複殘留。
    expect(find.text(prompt), findsOneWidget);
    expect(find.text('已发送'), findsNothing);

    // 4. 再驗證後端加上團隊前言的紀錄（如角色說明更新）同樣能準確收掉「已发送」，不重複。
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(id: 's_lead', cliState: 'idle', teamId: 'team_1'),
        team: team,
      ),
    );
    await _settle(tester, 4);
    const secondPrompt = '幫我看下發佈紀錄';
    await tester.enterText(find.byType(EditableText), secondPrompt);
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await _settle(tester, 6);
    expect(find.text(secondPrompt), findsOneWidget);
    expect(find.text('已发送'), findsOneWidget);

    space.push({
      'type': 'transcript',
      'id': 's_lead',
      'page': _page(200, 300, [
        {'kind': 'assistant', 'uuid': 'a1', 'at': _t0 + 2000, 'text': '查完了'},
        {'kind': 'turn', 'at': _t0 + 2500, 'ms': 2000},
        {
          'kind': 'user',
          'uuid': 'u2',
          'at': _t0 + 4000,
          'text': '$teamRoleUpdatedHead\n角色已更新。\n\n$teamUserLine\n$secondPrompt',
        },
      ]),
    });
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(id: 's_lead', cliState: 'busy', teamId: 'team_1'),
        team: team,
      ),
    );
    await _settle(tester, 6);
    expect(find.text(secondPrompt), findsOneWidget);
    expect(find.text('已发送'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, 4);
  });

  testWidgets('統籌會話：CLI 工作中送出兩則排隊訊息只列在輸入卡上方清單（对话與团队动态皆同），對話無排隊氣泡，可插入當前回合', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _TestApi();
    final space = _TestSpace(api);
    addTearDown(space.dispose);
    final team = TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []);
    final queue = <Map<String, Object?>>[];

    api.gets['/teams/team_1'] = () => _teamDetail('s_lead');
    api.gets['/sessions/s_lead/transcript'] = () => _page(0, 100, const []);
    api.onPost = (path, body) async {
      if (path == '/teams/team_1/messages') {
        final text = (body as Map)['text'] as String;
        queue.add({
          'id': 'q_${queue.length + 1}',
          'text': text,
          'at': _t0 + queue.length,
          'state': 'pending',
          'source': 'user',
        });
        return {
          'event': {
            'seq': queue.length + 1,
            'teamId': 'team_1',
            'kind': 'user_msg',
            'sessionId': 's_lead',
            'createdAt': _t0,
            'payload': {'text': text, 'targetSessionId': 's_lead', 'targetName': '统筹'},
          },
          'targetSessionId': 's_lead',
          'targetName': '统筹',
          'queued': true,
        };
      }
      return <String, Object?>{};
    };

    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(id: 's_lead', cliState: 'busy', teamId: 'team_1'),
        team: team,
      ),
    );
    await _settle(tester, 8);

    // 工作中送出兩則訊息。
    for (final text in ['第一条排队任务', '第二条排队任务']) {
      await tester.enterText(find.byType(EditableText), text);
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('加入队列'));
      await _settle(tester, 4);
      await tester.pumpWidget(
        _app(
          space: space,
          session: _session(id: 's_lead', cliState: 'busy', teamId: 'team_1', queue: List.of(queue)),
          team: team,
        ),
      );
      await _settle(tester, 4);
    }

    // 「对话」分頁：待發送清單顯示 2 條，對話中沒有排隊氣泡也沒有「已发送」。
    expect(find.byType(QueuePanel), findsOneWidget);
    expect(find.text('排队 2 条 · 这一轮结束后依次发送'), findsOneWidget);
    expect(find.textContaining('排队中 ·'), findsNothing);
    expect(find.text('已发送'), findsNothing);

    // 等頂部吐司淡出收起後切到「团队动态」分頁：待發送清單同樣顯示在輸入卡上方。
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('团队动态'));
    await _settle(tester, 4);
    expect(find.byType(QueuePanel), findsOneWidget);
    expect(find.text('排队 2 条 · 这一轮结束后依次发送'), findsOneWidget);

    // 切回「对话」並點擊第一則的「插入当前回合」：呼叫 /queue/q_1/send，後端移出佇列後對話末尾出現 ⚡ 待插入氣泡。
    await tester.tap(find.byKey(const ValueKey('leader-tab:chat')));
    await _settle(tester, 4);
    await tester.tap(find.bySemanticsLabel('插入当前回合').first);
    await _settle(tester, 4);
    queue.removeAt(0);
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(id: 's_lead', cliState: 'busy', teamId: 'team_1', queue: List.of(queue)),
        team: team,
      ),
    );
    await _settle(tester, 6);
    expect(api.posts.any((entry) => entry.$1 == '/sessions/s_lead/queue/q_1/send'), isTrue);
    expect(find.textContaining('插入当前回合 ·'), findsOneWidget);
    expect(find.text('第一条排队任务'), findsOneWidget);
    expect(find.text('排队 1 条 · 这一轮结束后依次发送'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, 4);
  });

  testWidgets('一般會話：CLI 工作中排隊進輸入卡上方清單、空閒直接送出顯示「已发送」且紀錄回來後只剩一則', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _TestApi();
    final space = _TestSpace(api);
    addTearDown(space.dispose);
    final queue = <Map<String, Object?>>[];

    api.gets['/sessions/s_plain/transcript'] = () => _page(0, 100, const []);
    api.onPost = (path, body) async {
      if (path == '/sessions/s_plain/queue') {
        final id = 'pq_${queue.length + 1}';
        queue.add({'id': id, 'text': (body as Map)['text'], 'at': _t0 + queue.length, 'state': 'pending'});
        return {'id': id};
      }
      return <String, Object?>{};
    };

    // 1. CLI 工作中送出兩則：進入輸入卡上方待發送清單，對話裡無排隊氣泡。
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(id: 's_plain', cliState: 'busy'),
      ),
    );
    await _settle(tester, 8);

    for (final text in ['先补单元测试', '再检查格式']) {
      await tester.enterText(find.byType(EditableText), text);
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('加入队列'));
      await _settle(tester, 4);
      await tester.pumpWidget(
        _app(
          space: space,
          session: _session(id: 's_plain', cliState: 'busy', queue: List.of(queue)),
        ),
      );
      await _settle(tester, 4);
    }

    expect(find.byType(QueuePanel), findsOneWidget);
    expect(find.text('排队 2 条 · 这一轮结束后依次发送'), findsOneWidget);
    expect(find.textContaining('排队中 ·'), findsNothing);
    expect(find.text('已发送'), findsNothing);

    // 編輯第一則與刪除第二則皆作用於待發送清單。
    await tester.tap(find.bySemanticsLabel('编辑').first);
    await _settle(tester, 3);
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '先补单元测试');
    await tester.tap(find.bySemanticsLabel('取消编辑'));
    await _settle(tester, 2);
    await tester.tap(find.bySemanticsLabel('删除').last);
    await _settle(tester, 4);
    expect(api.deletes, ['/sessions/s_plain/queue/pq_2']);

    // 2. CLI 回到空閒且佇列清空：直接送出一則，立即顯示「已发送」，紀錄回來後只剩 1 則正式氣泡。
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(id: 's_plain', cliState: 'idle'),
      ),
    );
    await _settle(tester, 4);

    const direct = '现在直接帮我看构建日志';
    await tester.enterText(find.byType(EditableText), direct);
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await _settle(tester, 6);
    expect(submits, [direct]);
    expect(find.text(direct), findsOneWidget);
    expect(find.text('已发送'), findsOneWidget);

    space.push({
      'type': 'transcript',
      'id': 's_plain',
      'page': _page(100, 200, [
        {'kind': 'user', 'uuid': 'u_direct', 'at': _t0 + 1000, 'text': direct},
      ]),
    });
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(id: 's_plain', cliState: 'busy'),
      ),
    );
    await _settle(tester, 6);
    expect(find.text(direct), findsOneWidget);
    expect(find.text('已发送'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, 4);
  });

  testWidgets('空閒送出後 CLI 轉忙再把同一句排隊，第一則「已发送」不提前消失；統籌途中轉忙正確撤回', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // A. 一般會話：空閒直發「继续」→ CLI 轉忙紀錄尚未回來 → 再排同一句「继续」進佇列，第一則「已发送」保持顯示。
    final plainApi = _TestApi();
    final plainSpace = _TestSpace(plainApi);
    addTearDown(plainSpace.dispose);
    plainApi.gets['/sessions/s_plain/transcript'] = () => _page(0, 100, const []);
    plainApi.onPost = (path, body) async => path == '/sessions/s_plain/queue' ? {'id': 'pq1'} : <String, Object?>{};

    await tester.pumpWidget(
      _app(
        space: plainSpace,
        session: _session(id: 's_plain', cliState: 'idle'),
      ),
    );
    await _settle(tester, 8);
    await tester.enterText(find.byType(EditableText), '继续');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await _settle(tester, 4);
    await tester.pumpWidget(
      _app(
        space: plainSpace,
        session: _session(id: 's_plain', cliState: 'busy'),
      ),
    );
    await _settle(tester, 4);
    expect(find.text('已发送'), findsOneWidget);

    await tester.enterText(find.byType(EditableText), '继续');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('加入队列'));
    await _settle(tester, 4);
    await tester.pumpWidget(
      _app(
        space: plainSpace,
        session: _session(
          id: 's_plain',
          cliState: 'busy',
          queue: const [
            {'id': 'pq1', 'text': '继续', 'at': _t0 + 1, 'state': 'pending'},
          ],
        ),
      ),
    );
    await _settle(tester, 4);
    expect(find.text('已发送'), findsOneWidget, reason: '一般會話第二則進佇列不可撤回已送出的第一則「已发送」');
    expect(find.byType(QueuePanel), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, 4);

    // B. 統籌會話：空閒送出「继续」→ CLI 轉忙紀錄尚未回來 → 再排同一句「继续」進佇列，第一則「已发送」保持顯示。
    final leaderApi = _TestApi();
    final leaderSpace = _TestSpace(leaderApi);
    addTearDown(leaderSpace.dispose);
    final team = TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []);
    leaderApi.gets['/teams/team_1'] = () => _teamDetail('s_lead');
    leaderApi.gets['/sessions/s_lead/transcript'] = () => _page(0, 100, const []);
    var leaderSendCount = 0;
    leaderApi.onPost = (path, body) async => path == '/teams/team_1/messages'
        ? {
            'event': {
              'seq': 2 + leaderSendCount,
              'teamId': 'team_1',
              'kind': 'user_msg',
              'sessionId': 's_lead',
              'createdAt': _t0 + leaderSendCount,
              'payload': {'text': (body as Map)['text'], 'targetSessionId': 's_lead', 'targetName': '统筹'},
            },
            'targetSessionId': 's_lead',
            'targetName': '统筹',
            'queued': leaderSendCount++ > 0,
          }
        : <String, Object?>{};

    await tester.pumpWidget(
      _app(
        space: leaderSpace,
        session: _session(id: 's_lead', cliState: 'idle', teamId: 'team_1'),
        team: team,
      ),
    );
    await _settle(tester, 8);
    await tester.enterText(find.byType(EditableText), '继续');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await _settle(tester, 4);
    await tester.pumpWidget(
      _app(
        space: leaderSpace,
        session: _session(id: 's_lead', cliState: 'busy', teamId: 'team_1'),
        team: team,
      ),
    );
    await _settle(tester, 4);
    expect(find.text('已发送'), findsOneWidget);

    await tester.enterText(find.byType(EditableText), '继续');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('加入队列'));
    await _settle(tester, 4);
    await tester.pumpWidget(
      _app(
        space: leaderSpace,
        session: _session(
          id: 's_lead',
          cliState: 'busy',
          teamId: 'team_1',
          queue: const [
            {'id': 'q2', 'text': '继续', 'at': _t0 + 1, 'state': 'pending', 'source': 'user'},
          ],
        ),
        team: team,
      ),
    );
    await _settle(tester, 4);
    expect(find.text('已发送'), findsOneWidget, reason: '統籌會話第二則進佇列不可撤回已送出的第一則「已发送」');
    expect(find.byType(QueuePanel), findsOneWidget);

    // 紀錄回來後第一則正常落地，第二則仍在待發送清單。
    leaderSpace.push({
      'type': 'transcript',
      'id': 's_lead',
      'page': _page(100, 200, [
        {'kind': 'user', 'uuid': 'u1', 'at': _t0 + 500, 'text': '继续'},
      ]),
    });
    await _settle(tester, 4);
    expect(find.text('已发送'), findsNothing);
    expect(find.byType(QueuePanel), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, 4);

    // C. 統籌空閒送出途中 CLI 轉忙：新出現的佇列項撤回剛建立的「已发送」，只顯示於待發送清單。
    final raceApi = _TestApi();
    final raceSpace = _TestSpace(raceApi);
    addTearDown(raceSpace.dispose);
    raceApi.gets['/teams/team_1'] = () => _teamDetail('s_lead');
    raceApi.gets['/sessions/s_lead/transcript'] = () => _page(0, 100, const []);
    final holdReply = Completer<Object?>();
    raceApi.onPost = (path, body) =>
        path == '/teams/team_1/messages' ? holdReply.future : Future.value(<String, Object?>{});

    await tester.pumpWidget(
      _app(
        space: raceSpace,
        session: _session(id: 's_lead', cliState: 'idle', teamId: 'team_1'),
        team: team,
      ),
    );
    await _settle(tester, 8);
    await tester.enterText(find.byType(EditableText), '途中转忙的这句');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await _settle(tester, 3);
    expect(find.text('已发送'), findsOneWidget);

    await tester.pumpWidget(
      _app(
        space: raceSpace,
        session: _session(
          id: 's_lead',
          cliState: 'busy',
          teamId: 'team_1',
          queue: const [
            {
              'id': 'q-race',
              'text': '$teamRoleUpdatedHead\n角色已更新。\n\n$teamUserLine\n途中转忙的这句',
              'at': _t0,
              'state': 'pending',
              'source': 'user',
            },
          ],
        ),
        team: team,
      ),
    );
    holdReply.complete({
      'event': {
        'seq': 2,
        'teamId': 'team_1',
        'kind': 'user_msg',
        'sessionId': 's_lead',
        'createdAt': _t0,
        'payload': {'text': '途中转忙的这句', 'targetSessionId': 's_lead', 'targetName': '统筹'},
      },
      'targetSessionId': 's_lead',
      'targetName': '统筹',
      'queued': true,
    });
    await _settle(tester, 6);
    expect(find.text('已发送'), findsNothing);
    expect(find.byType(QueuePanel), findsOneWidget);
    expect(
      find.descendant(of: find.byType(QueuePanel), matching: find.textContaining('途中转忙的这句', findRichText: true)),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, 4);
  });

  testWidgets('佇列最前面有失敗項目擋住時空閒送出，不顯示假「已发送」，清單立即計入新項目並標明受阻', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _TestApi();
    final space = _TestSpace(api);
    addTearDown(space.dispose);
    final team = TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []);
    final failed = {'id': 'qf', 'text': '之前失败的', 'at': _t0 - 5, 'state': 'failed', 'error': '终端未响应', 'source': 'user'};
    api.gets['/teams/team_1'] = () => _teamDetail('s_lead');
    api.gets['/sessions/s_lead/transcript'] = () => _page(0, 100, const []);
    api.onPost = (path, body) async => {
      'event': {
        'seq': 2,
        'teamId': 'team_1',
        'kind': 'user_msg',
        'sessionId': 's_lead',
        'createdAt': _t0,
        'payload': {'text': (body as Map)['text'], 'targetSessionId': 's_lead', 'targetName': '统筹'},
      },
      'targetSessionId': 's_lead',
      'targetName': '统筹',
      'queued': false,
    };

    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(id: 's_lead', cliState: 'idle', teamId: 'team_1', queue: [failed]),
        team: team,
      ),
    );
    await _settle(tester, 8);

    await tester.enterText(find.byType(EditableText), '新的一句');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await _settle(tester, 4);
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(
          id: 's_lead',
          cliState: 'idle',
          teamId: 'team_1',
          queue: [
            failed,
            {'id': 'q1', 'text': '新的一句', 'at': _t0, 'state': 'pending', 'source': 'user'},
          ],
        ),
        team: team,
      ),
    );
    await _settle(tester, 4);

    expect(find.text('已发送'), findsNothing);
    expect(find.text('排队 2 条 · 第 1 条发送失败，后面的消息暂不发送'), findsOneWidget);
    expect(
      find.descendant(of: find.byType(QueuePanel), matching: find.textContaining('新的一句', findRichText: true)),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, 4);
  });

  testWidgets('對話視圖在待發送清單點「插入当前回合」，sending 期間不與清單重複顯示，失敗回滾後恢復清單列', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _TestApi();
    final space = _TestSpace(api);
    addTearDown(space.dispose);
    api.gets['/sessions/s_plain/transcript'] = () => _page(0, 100, const []);
    final reply = Completer<Object?>();
    api.onPost = (path, body) =>
        path == '/sessions/s_plain/queue/pq1/send' ? reply.future : Future.value(<String, Object?>{});

    const prompt = '马上插入这句';
    final item = {'id': 'pq1', 'text': prompt, 'at': _t0, 'state': 'pending'};
    final second = {'id': 'pq2', 'text': '留在清单里', 'at': _t0 + 1, 'state': 'pending'};
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(id: 's_plain', cliState: 'busy', queue: [item, second]),
      ),
    );
    await _settle(tester, 8);

    // 點擊第一則的「插入当前回合」並收到後端 sending 推送（HTTP 尚未回應）。
    await tester.tap(find.bySemanticsLabel('插入当前回合').first);
    await _settle(tester, 2);
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(
          id: 's_plain',
          cliState: 'busy',
          queue: [
            {...item, 'state': 'sending'},
            second,
          ],
        ),
      ),
    );
    await _settle(tester, 4);

    // 對話末尾有 ⚡ 待插入氣泡，清單不再重複顯示「发送中 马上插入这句」，清單條數即時減為 1 條。
    expect(find.textContaining('插入当前回合 ·'), findsOneWidget);
    expect(find.text('排队 1 条 · 这一轮结束后依次发送'), findsOneWidget);
    expect(
      find.descendant(of: find.byType(QueuePanel), matching: find.textContaining(prompt, findRichText: true)),
      findsNothing,
    );
    expect(find.textContaining('发送中', findRichText: true), findsNothing);

    // 若 /send 請求失敗回滾：⚡ 氣泡撤回，清單恢復為 2 條。
    reply.completeError(const ApiError('busy', 409));
    await _settle(tester, 4);
    await tester.pumpWidget(
      _app(
        space: space,
        session: _session(id: 's_plain', cliState: 'busy', queue: [item, second]),
      ),
    );
    await _settle(tester, 4);
    expect(find.textContaining('插入当前回合 ·'), findsNothing);
    expect(find.text('排队 2 条 · 这一轮结束后依次发送'), findsOneWidget);
    expect(
      find.descendant(of: find.byType(QueuePanel), matching: find.textContaining(prompt, findRichText: true)),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, 4);
  });
}
