// 團隊模式的統籌會話頁（pages/team/team_lead.dart 接在 session_screen.dart 上）：團隊頁就是統籌的會話頁。
// 對話裡照時間插入成員卡片、你直接發給成員的訊息；統籌收到的團隊說明收成一段、只有通知的那一則畫成一行；還沒處理的成員
// 審批在對話最下面；輸入卡的一般訊息經團隊的發送接口送出（@ 成員時帶收件人）；頂欄寫團隊名稱，「⋯」有團隊的項目。
// 分成「对话」與「团队动态」兩個分頁：「对话」是統籌的每一輪（通知只寫一行小字），「团队动态」只有卡片
// （通知、成員卡片與審批）。
// 設 TAP_TEAM_SHOTS 時另存截圖（team-session-*），不進 test/goldens/。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show min;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/api/models.dart';
import 'package:tap_code/api/stream.dart' show SessionStream;
import 'package:tap_code/logic/format.dart' as format show clock;
import 'package:tap_code/logic/team.dart' show teamVacationMentionHint;
import 'package:tap_code/logic/team_session.dart'
    show LeaderTab, teamBriefingHead, teamNoticeHead, teamUserLine, teamVerifyHead, teamWatchdogHead;
import 'package:tap_code/logic/view_prefs.dart' show ViewPrefsData;
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/pages/session/conversation.dart' show Conversation, LivePill;
import 'package:tap_code/pages/session/goal.dart' show GoalBar;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/turn_trace.dart' show TraceHead, TracePanel;
import 'package:tap_code/pages/session/work_dock.dart' show WorkDock;
import 'package:tap_code/logic/team_dashboard.dart' show DashboardTab;
import 'package:tap_code/pages/team/team_dashboard.dart' show TeamDashboardView;
import 'package:tap_code/pages/team/team_flow.dart' show TeamFlowView;
import 'package:tap_code/pages/team/team_flow_row.dart' show FlowNodeCard;
import 'package:tap_code/pages/team/team_inspector.dart' show TeamInspector, TeamInspectorTab;
import 'package:tap_code/pages/team/team_lead.dart';
import 'package:tap_code/pages/team/team_member_detail.dart' show debugVacationNowMs, debugVacationUtcOffset;
import 'package:tap_code/pages/team/team_notice.dart' show TeamNoticeCard, TeamNoticeLine, TeamPrefaceNote;
import 'package:tap_code/pages/team/team_pill.dart' show TeamPill;
import 'package:tap_code/pages/team/team_chat.dart';
import 'package:tap_code/pages/team/team_tap.dart' show TeamTap;
import 'package:tap_code/platform/platform.dart' show TapSocket;
import 'package:tap_code/plugins/host.dart' show cpaQuotaPlugin;
import 'package:tap_code/state/prefs.dart' show Prefs;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/session_requests.dart' show SessionRequests;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart' show MarkdownView;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ViewPrefs;

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'reconnect_test.dart' show FakeApi;
import 'team_dashboard_fixture.dart' show sampleDashboardJson;

/// 記下送出的內容（團隊的發送接口帶的收件人）。
class _Api extends FakeApi {
  final posts = <(String, Object?)>[];

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) {
    posts.add((path, body));
    return super.post<T>(path, body, wait);
  }
}

class _Space extends ServerSpace {
  _Space(
    this.fake, {
    Map<String, dynamic> features = const {'teamLeaderControl': true},
    Link initialLink = Link.connecting,
  }) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    capabilities = features;
    link = initialLink;
  }

  final FakeApi fake;

  @override
  Api get api => fake;
}

/// 經串流送進統籌 CLI 的內容（`/` 命令、⚡ 插入當前回合）；[_submitFails] 時後端回這一則失敗。
final _submits = <String>[];
var _submitFails = false;

/// 記憶體裡的假串流連線：不依賴真實網路，讓統籌頁在合併測試入口中具備完整的線上輸入權與交接能力。
class _FakeStreamSocket implements TapSocket {
  _FakeStreamSocket({required this.mine, required this.status});

  bool mine;
  final String status;
  final _incoming = StreamController<Object>.broadcast();
  var _closed = false;

  @override
  Stream<Object> get messages => _incoming.stream;

  void _emit(Map<String, Object?> payload) {
    if (_closed || _incoming.isClosed) return;
    _incoming.add(jsonEncode(payload));
  }

  var _sequence = 0;

  /// 送一段終端輸出（二進位訊框：0x11、8 位元組的序號、資料）。
  void output(String text) {
    if (_closed || _incoming.isClosed) return;
    final data = utf8.encode(text);
    final frame = Uint8List(9 + data.length)..[0] = 0x11;
    ByteData.sublistView(frame, 1, 9).setUint32(4, ++_sequence);
    frame.setRange(9, frame.length, data);
    _incoming.add(frame);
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
            'session': {'status': status},
            'attachmentId': 'att_lead',
            'latest': 0,
          });
          _emit({'type': 'size', 'cols': 80, 'rows': 24});
          _emit({'type': 'control', 'mine': mine, 'occupied': true});
          _emit({'type': 'status', 'status': status});
        });
      case 'acquire':
        if (mine) {
          scheduleMicrotask(() => _emit({'type': 'control', 'mine': true, 'occupied': true}));
        }
      case 'takeover':
        mine = true;
        scheduleMicrotask(() => _emit({'type': 'control', 'mine': true, 'occupied': true}));
      case 'submit':
        _submits.add(msg['text'] as String);
        final id = msg['id'];
        scheduleMicrotask(
          () => _emit(_submitFails ? {'type': 'error', 'id': id, 'message': '无法输入'} : {'type': 'input_ack', 'id': id}),
        );
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _incoming.close();
  }
}

const _now = 1_800_000_000_000;

Map<String, Object?> _member(
  String sid,
  String name, {
  String role = 'member',
  String live = 'idle',
  int order = 1,
  bool worktree = false,
  String? taskId,
  String agent = 'claude',
}) => {
  'sessionId': sid,
  'displayName': name,
  'role': role,
  'useWorktree': worktree,
  'sortOrder': order,
  'agent': agent,
  'status': 'running',
  'liveState': live,
  'activity': live == 'running' ? {'kind': 'command', 'text': 'cargo test --lib teams', 'at': _now - 2000} : null,
  'taskId': ?taskId,
};

Map<String, Object?> _ev(int seq, String kind, Map<String, Object?> payload, {String? sid, String? task, int? at}) => {
  'seq': seq,
  'teamId': 'team_1',
  'kind': kind,
  'sessionId': ?sid,
  'taskId': ?task,
  'createdAt': at ?? _now - 100000 + seq * 1000,
  'payload': payload,
};

Map<String, Object?> _detail({String backend = 'claude'}) => {
  'id': 'team_1',
  'name': '登录与设置重构组',
  'projectId': 'p1',
  'status': 'active',
  'createdAt': _now - 200000,
  'updatedAt': _now,
  'lastSeq': 9,
  'hasOlder': false,
  'stats': {'totalTasks': 1, 'doneTasks': 0, 'runningMembers': 1, 'waitingApprovals': 1, 'blockedTasks': 0},
  'members': [
    _member('s_lead', '统筹', role: 'leader', live: 'idle', order: 0),
    _member('s_be', '后端开发', live: 'running', taskId: 'task_1', agent: backend),
    _member('s_fe', '前端开发', live: 'waiting_approval', order: 2, worktree: true),
  ],
  'tasks': [
    {
      'id': 'task_1',
      'teamId': 'team_1',
      'code': 'T01',
      'title': '补全 teams 接口',
      'assigneeSessionId': 's_be',
      'status': 'running',
      'createdAt': _now - 95000,
      'updatedAt': _now - 95000,
      'deliveredAt': _now - 94000,
    },
  ],
  'events': [
    _ev(1, 'user_msg', {'text': '请拆分任务', 'targetSessionId': 's_lead', 'targetName': '统筹'}, sid: 's_lead'),
    _ev(
      5,
      'dispatch',
      {
        'text': '已将任务 T01 分派给「后端开发」：补全 teams 接口',
        'assignments': [
          {'code': 'T01', 'title': '补全 teams 接口', 'sessionId': 's_be', 'memberName': '后端开发'},
        ],
      },
      sid: 's_lead',
      task: 'task_1',
    ),
    _ev(6, 'reply', {'text': '开始补全接口，先读路由。', 'key': 'b1'}, sid: 's_be', task: 'task_1'),
    _ev(7, 'system', {
      'text': '已通知统筹：「后端开发」完成了 T01 的一轮工作',
      'notice': true,
      'withMessage': false,
      'deliveredAt': _now - 60000,
      'entries': [
        {'sessionId': 's_be', 'member': '后端开发', 'taskId': 'task_1', 'taskCode': 'T01', 'kind': 'turn'},
      ],
    }, sid: 's_lead'),
    _ev(
      8,
      'user_msg',
      {'text': '@前端开发 先看登录页', 'targetSessionId': 's_fe', 'targetName': '前端开发'},
      sid: 's_fe',
      at: _now - 40000,
    ),
    _ev(
      9,
      'approval',
      {
        'approvalId': 'ap1',
        'tool': 'Bash',
        'summary': 'npm run build',
        'detail': 'npm run build',
        'detailKind': 'command',
      },
      sid: 's_fe',
      at: _now - 30000,
    ),
  ],
};

/// 統籌的對話：第一則帶著團隊說明、統籌分派了任務；後來 Tap-Code 另開一輪送了進展通知。
Map<String, Object?> _transcript() => {
  'parser': 1,
  'available': true,
  'agentSessionId': 'a1',
  'start': 0,
  'cursor': 100,
  'size': 100,
  'more': false,
  'events': [
    {
      'kind': 'user',
      'uuid': 'u1',
      'at': _now - 99000,
      'text': '$teamBriefingHead你是团队「登录与设置重构组」的统筹。成员：\n- 后端开发（Claude Code）\n\n$teamUserLine\n请拆分任务',
    },
    {'kind': 'assistant', 'uuid': 'a1', 'at': _now - 97000, 'text': '已拆分，交给后端开发补全接口。'},
    {'kind': 'turn', 'at': 1, 'ms': 2000},
    {
      'kind': 'user',
      'uuid': 'u2',
      'at': _now - 59000,
      'text': '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 「后端开发」完成了 T01 的一轮工作\n接下来：\n- 检查结果',
    },
    {'kind': 'assistant', 'uuid': 'a2', 'at': _now - 58000, 'text': '已检查，接口还在补全。'},
  ],
};

Session _leader({String status = 'running', String cli = 'idle'}) => Session.fromJson({
  'id': 's_lead',
  'projectId': 'p1',
  'title': '登录与设置重构组-统筹',
  'agent': 'claude',
  'createdAt': 1,
  'status': status,
  'cli': status == 'running' ? {'state': cli, 'since': 5} : null,
  'hooks': ['approvals', 'statusline', 'display'],
});

_Api _api({String backend = 'claude', Map<String, Object?>? detail}) => _Api()
  ..answer = (method, path) => switch ((method, path)) {
    ('GET', '/sessions/s_lead/transcript') => _transcript(),
    ('GET', final p) when p.startsWith('/teams/team_1') && !p.contains('afterSeq') =>
      detail ?? _detail(backend: backend),
    ('GET', final p) when p.startsWith('/teams/team_1') => {..._detail(backend: backend), 'events': const <Object>[]},
    // 經 CPA 的 Codex 成員，帳號池的額度（插件啟用時讀一次，不帶 refresh）。
    ('GET', '/agents/codex/cpa/quota') => {
      'configured': true,
      'enabled': true,
      'provider': 'codex',
      'summary': {'total': 2, 'available': 2, 'avgRemainingPercent': 37},
      'accounts': const <Object>[],
    },
    ('POST', '/teams/team_1/messages') => {
      'event': _ev(20, 'user_msg', {'text': 'x'}),
      'targetSessionId': 's_lead',
      'targetName': '统筹',
      'queued': false,
    },
    _ => null,
  };

Widget _screen(
  _Api fake, {
  Key? screenKey,
  bool desktop = false,
  Brightness brightness = Brightness.light,
  List<String>? opened,
  String leaderStatus = 'running',
  Map<String, dynamic> capabilities = const {'teamLeaderControl': true},
  Session? session,
  bool visible = false,
  bool team = true,
  Prefs? prefs,
  Link link = Link.connecting,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => UiScale(
    touch: !desktop,
    child: ViewPrefs(
      data: ViewPrefsData(
        uiSize: desktop ? 14 : 13,
        chatSize: desktop ? 15 : 14,
        enterSends: desktop,
        keybar: false,
        mascots: false,
      ),
      child: TapThemeScope(
        brightness: brightness,
        child: DefaultTextStyle.merge(
          style: const TextStyle(fontFamily: testSans),
          child: child!,
        ),
      ),
    ),
  ),
  home: SessionScreen(
    key: screenKey,
    session: session ?? _leader(status: leaderStatus),
    space: _Space(fake, features: capabilities, initialLink: link),
    prefs: prefs,
    now: _now,
    waiting: 0,
    visible: visible,
    onMenu: () {},
    onMissing: (_) {},
    teamLead: team ? TeamLeadSetup(teamId: 'team_1', onOpenSession: (id) => opened?.add(id), onArchived: () {}) : null,
  ),
);

/// [tall] 時電腦的視窗高一些：對話清單只建看得到的幾項，要比較前後幾輪的位置時整段都得在畫面上。
void _size(WidgetTester tester, {required bool desktop, bool tall = false}) {
  tester.view.physicalSize = desktop ? Size(1280, tall ? 1200 : 860) : const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 成員在工作：卡片上的狀態一直在更新，不等畫面停下來。
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 150));
  }
}

double _top(WidgetTester tester, Finder finder) => tester.getTopLeft(finder).dy;

/// 統籌自己的任務清單：工作小卡列的是它（正在執行的命令寫在對話最後一行與工作膠囊）。
Map<String, Object?> _ownTasks(int at) => {
  'kind': 'tasks',
  'at': at,
  'items': [
    {'id': '1', 'subject': '拆分任务', 'status': 'completed'},
    {'id': '2', 'subject': '核对接口', 'status': 'in_progress'},
  ],
};

/// 換到統籌頁的分頁：點分頁列上的那一格。
Future<void> _tab(WidgetTester tester, LeaderTab tab) async {
  await tester.tap(find.byKey(ValueKey('leader-tab:${tab.name}')));
  await _settle(tester);
}

/// 「团队动态」的「筛选」選一項。
Future<void> _filter(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(const ValueKey('team-chat-filter')));
  await _settle(tester);
  await tester.tap(find.text(label).last);
  await _settle(tester);
}

/// 只看團隊通知，並把畫面上收成一行的都展開成卡片。
Future<void> _notices(WidgetTester tester) async {
  await _filter(tester, '团队通知');
  final rows = find.byType(TeamChatProcessView);
  for (var i = 0; i < rows.evaluate().length; i++) {
    final row = rows.at(i);
    if (find.descendant(of: row, matching: find.byType(TeamNoticeCard)).evaluate().isNotEmpty) continue;
    await tester.ensureVisible(row);
    await _settle(tester);
    await tester.tap(find.descendant(of: row, matching: find.byType(TeamTap)).first);
    await _settle(tester);
  }
}

void main() {
  var streamMine = true;
  var streamStatus = 'running';

  setUp(() {
    streamMine = true;
    streamStatus = 'running';
    _submits.clear();
    _submitFails = false;
    SessionStream.debugConnect = (url, timeout) async => _FakeStreamSocket(mine: streamMine, status: streamStatus);
  });

  tearDown(() {
    SessionStream.debugConnect = null;
    SessionRequests.instance.reset();
  });

  testWidgets('团队模式：顶栏写团队名称，对话里插入成员卡片与直接发给成员的消息，团队说明收起，通知画成团队通知卡片', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    final opened = <String>[];
    await tester.pumpWidget(_screen(fake, desktop: true, opened: opened));
    await _settle(tester);
    expect(find.text('登录与设置重构组'), findsWidgets);
    // 打開時是「对话」：通知卡片、成員卡片與直接發給成員的訊息不在這裡（通知只寫一行小字，下面接著統籌的回覆），
    // 但成員待處理卡片在最下方可直接處理，置頂提醒只在「团队动态」。
    expect(find.text('请拆分任务', findRichText: true), findsOneWidget);
    expect(find.byType(TeamNoticeCard), findsNothing);
    expect(find.byType(TeamNoticeLine), findsOneWidget);
    expect(find.text('已检查，接口还在补全。', findRichText: true), findsOneWidget);
    expect(find.text('补全 teams 接口'), findsNothing);
    expect(find.text('发给 @前端开发'), findsNothing);
    expect(find.text('允许'), findsOneWidget);
    expect(find.byKey(const ValueKey('team-pending-pinned-bar')), findsNothing);
    await _tab(tester, LeaderTab.team);
    expect(find.text('请拆分任务', findRichText: true), findsNothing);
    // 「团队动态」是一份群聊：統籌的回覆在「对话」；通知收在執行紀錄那一行，待處理的卡片在最下面的泡泡裡，不另放置頂提醒。
    expect(find.text('已检查，接口还在补全。', findRichText: true), findsNothing);
    expect(find.byType(TeamNoticeLine), findsNothing);
    expect(find.byKey(const ValueKey('team-pending-pinned-bar')), findsNothing);
    expect(find.byType(TeamNoticeCard), findsNothing);
    expect(find.text('1 项等你处理'), findsOneWidget);
    // 派工、你直接發給前端開發的訊息，與在等你批准的泡泡，照時間由上到下。
    final dispatched = find.descendant(
      of: find.byType(TeamChatMessageView),
      matching: find.textContaining('补全 teams 接口', findRichText: true),
    );
    expect(dispatched, findsOneWidget);
    final direct = find.text('@前端开发 先看登录页', findRichText: true);
    expect(direct, findsOneWidget);
    expect(_top(tester, dispatched), lessThan(_top(tester, direct)));
    expect(find.descendant(of: find.byType(TeamChatWaitingView), matching: find.text('允许')), findsOneWidget);
    expect(_top(tester, find.text('允许')), greaterThan(_top(tester, direct)));
    expect(find.bySemanticsLabel(RegExp('【Tap-Code ')), findsNothing);
    // 後端開發正在執行的那一行：展開後可以進入他的會話。
    final working = find.byType(TeamChatWorkingView);
    await tester.tap(find.descendant(of: working, matching: find.byType(TeamTap)).first);
    await _settle(tester);
    await tester.tap(find.descendant(of: working, matching: find.text('进入会话')));
    await tester.pump();
    expect(opened, ['s_be']);
    if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/team-session-desktop-light.png'));
    }
    // 回到「对话」：統籌收到的第一則泡泡只寫你的字，團隊說明收成一行。
    await _tab(tester, LeaderTab.chat);
    expect(find.byType(TeamNoticeCard), findsNothing);
    expect(find.text('请拆分任务', findRichText: true), findsOneWidget);
    expect(find.textContaining(teamBriefingHead, findRichText: true), findsNothing);
    expect(find.text('团队附带：团队说明'), findsOneWidget);
    // 小標在泡泡下面（放上面時捲到頂端會被右上角的搜尋圓鈕蓋住）。
    expect(_top(tester, find.text('团队附带：团队说明')), greaterThan(_top(tester, find.text('请拆分任务', findRichText: true))));
    await tester.tap(find.text('团队附带：团队说明'));
    await _settle(tester);
    // 卡片內「团队说明」段落預設收起，點擊該列才展開內容。
    expect(find.textContaining('你是团队「登录与设置重构组」的统筹', findRichText: true), findsNothing);
    final briefRow = find.byWidgetPredicate(
      (w) => w is Semantics && w.properties.button == true && w.properties.label == '团队说明',
    );
    expect(tester.widget<Semantics>(briefRow).properties.expanded, isFalse);
    await tester.tap(briefRow);
    await _settle(tester);
    expect(tester.widget<Semantics>(briefRow).properties.expanded, isTrue);
    expect(find.textContaining('你是团队「登录与设置重构组」的统筹', findRichText: true), findsOneWidget);

    expect(tester.takeException(), isNull);
  });

  testWidgets('团队模式的输入卡：一般消息经团队的发送接口，@ 成员时带收件人', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    await tester.pumpWidget(_screen(fake, desktop: true));
    await _settle(tester);
    expect(find.textContaining('发给统筹'), findsWidgets);
    final field = find.byType(EditableText).last;
    await tester.tap(field);
    await tester.enterText(field, '@后端开发 先跑单测');
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    final sent = fake.posts.where((post) => post.$1 == '/teams/team_1/messages').toList();
    expect(sent, hasLength(1));
    final toMember = sent.single.$2! as Map;
    expect(toMember['targetSessionId'], 's_be');
    expect(toMember['text'], '@后端开发 先跑单测');
    expect(toMember.containsKey('attachmentId'), isFalse);
    expect(toMember.containsKey('page'), isFalse);
    expect(toMember.containsKey('ownerKey'), isFalse);
    // 直接發給成員後尊重目前分頁，停留在「对话」不強行跳頁，可手動切到「团队动态」查看卡片。
    expect(find.byType(TeamNoticeCard), findsNothing);
    expect(find.text('请拆分任务', findRichText: true), findsOneWidget);
    await _tab(tester, LeaderTab.team);
    expect(find.byType(TeamChatGlanceBar), findsOneWidget);
    // 在「团队动态」送出的一般訊息一樣是給統籌的提問：送出後停留在原分頁，手動切回「对话」可照常查看。
    await tester.tap(field);
    await tester.enterText(field, '继续推进');
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    final last = fake.posts.where((post) => post.$1 == '/teams/team_1/messages').last;
    final toLeader = last.$2! as Map;
    expect(toLeader.containsKey('targetSessionId'), isFalse);
    expect(toLeader['text'], '继续推进');
    expect(toLeader.containsKey('attachmentId'), isFalse);
    expect((toLeader['page'] as String).isNotEmpty, isTrue);
    expect((toLeader['ownerKey'] as String).isNotEmpty, isTrue);
    expect(find.byType(TeamChatGlanceBar), findsOneWidget);
    await _tab(tester, LeaderTab.chat);
    expect(find.byType(TeamChatGlanceBar), findsNothing);
    expect(find.text('请拆分任务', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('无统筹输入权时点「@成员」可直接发给成员，发给统筹前盖「切换到这台」交接卡；统筹已结束时无需输入权自动恢复', (tester) async {
    _size(tester, desktop: true);
    streamMine = false;
    final fake = _api();
    await tester.pumpWidget(_screen(fake, desktop: true));
    await _settle(tester);

    // 1. 統籌輸入權在別台時，收件人預設為統籌，蓋「切换到这台」；點「@成员」選「@后端开发」可直接送出，送完重新蓋回交接卡。
    expect(find.text('输入权属于其他设备'), findsOneWidget);
    expect(find.bySemanticsLabel('切换到这台'), findsOneWidget);
    expect(find.bySemanticsLabel('@成员'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('@成员'));
    await _settle(tester);
    await tester.tap(find.text('@后端开发').last);
    await _settle(tester);
    expect(find.bySemanticsLabel('切换到这台'), findsNothing);

    final field = find.byType(EditableText).last;
    await tester.enterText(field, '@后端开发 先核对路由');
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    final memberMsg = fake.posts.where((post) => post.$1 == '/teams/team_1/messages').single.$2! as Map;
    expect(memberMsg['targetSessionId'], 's_be');
    expect(memberMsg['text'], '@后端开发 先核对路由');
    expect(find.bySemanticsLabel('切换到这台'), findsOneWidget);
    // 發給成員後不強行跳頁，留在「对话」；手動切到「团队动态」後收件人回統籌，這一頁照樣蓋「切换到这台」。
    expect(find.byType(TeamNoticeCard), findsNothing);
    expect(find.text('请拆分任务', findRichText: true), findsOneWidget);
    await _tab(tester, LeaderTab.team);
    expect(find.byType(TeamChatGlanceBar), findsOneWidget);
    expect(find.bySemanticsLabel('切换到这台'), findsOneWidget);

    // 2. 點「切换到这台」→「确认切换」取得輸入權後，可發給統籌並附帶非公開 page 與 ownerKey。
    await tester.tap(find.bySemanticsLabel('切换到这台'));
    await _settle(tester);
    expect(find.text('切换到这台设备输入？'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('确认切换'));
    await _settle(tester);
    expect(find.bySemanticsLabel('切换到这台'), findsNothing);
    // 交接不換分頁：仍在「团队动态」。
    expect(find.byType(TeamChatGlanceBar), findsOneWidget);

    await tester.tap(field);
    await tester.enterText(field, '交接后发给统筹');
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    final leaderMsg = fake.posts.where((post) => post.$1 == '/teams/team_1/messages').last.$2! as Map;
    expect(leaderMsg['text'], '交接后发给统筹');
    expect(leaderMsg.containsKey('attachmentId'), isFalse);
    expect((leaderMsg['page'] as String).isNotEmpty, isTrue);
    expect((leaderMsg['ownerKey'] as String).isNotEmpty, isTrue);
    // 在「团队动态」送給統籌後停留原分頁，不強行跳回「对话」；手動切回可查看。
    expect(find.byType(TeamChatGlanceBar), findsOneWidget);
    await _tab(tester, LeaderTab.chat);
    expect(find.byType(TeamChatGlanceBar), findsNothing);
    expect(find.text('请拆分任务', findRichText: true), findsOneWidget);

    // 3. 連上舊後端（無 teamLeaderControl）時不附帶 page 與 ownerKey；統籌已結束（exited）時無輸入權也能送出恢復。
    streamMine = false;
    streamStatus = 'exited';
    final legacy = _api();
    await tester.pumpWidget(
      _screen(
        legacy,
        screenKey: const ValueKey('ended'),
        desktop: true,
        leaderStatus: 'exited',
        capabilities: const {'terminal': true},
      ),
    );
    await _settle(tester);
    expect(find.text('统筹的会话已结束，发送消息时会自动恢复。'), findsOneWidget);
    final endedField = find.byType(EditableText).last;
    await tester.tap(endedField);
    await tester.enterText(endedField, '恢复统筹并继续');
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    final resumed = legacy.posts.where((post) => post.$1 == '/teams/team_1/messages').single.$2! as Map;
    expect(resumed['text'], '恢复统筹并继续');
    expect(resumed.containsKey('attachmentId'), isFalse);
    expect(resumed.containsKey('page'), isFalse);
    expect(resumed.containsKey('ownerKey'), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('状态栏的「待处理」照 stats.pendingItems；没有时用清单的项数', (tester) async {
    _size(tester, desktop: true);
    final detail = _detail();
    final fake = _api(
      detail: {
        ...detail,
        'stats': {...detail['stats']! as Map, 'pendingItems': 3},
      },
    );
    await tester.pumpWidget(_screen(fake, desktop: true));
    await _settle(tester);
    expect(find.text('3 待处理'), findsOneWidget);
    await tester.pumpWidget(_screen(_api(), screenKey: const ValueKey('legacy'), desktop: true));
    await _settle(tester);
    expect(find.text('1 待处理'), findsOneWidget);
  });

  testWidgets('状态列的团队项目：活跃人数、任务、待处理；团队现场点成员定位卡片；任务打开右侧栏的团队分页', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    await tester.pumpWidget(_screen(fake, desktop: true));
    await _settle(tester);
    // 工作中、等你回應的才算活躍（統籌閒著）：2/3。
    expect(find.text('2/3 活跃'), findsOneWidget);
    expect(find.text('任务 0/1'), findsOneWidget);
    expect(find.text('1 待处理'), findsOneWidget);
    await tester.tap(find.text('2/3 活跃'));
    await _settle(tester);
    expect(find.text('团队现场'), findsWidgets);
    expect(find.text('2 人活跃 · 1 人等你'), findsOneWidget);
    // 點成員：收起浮層，換到「团队动态」、跳到他的卡片（成員卡片只在那一頁）。
    expect(find.text('补全 teams 接口'), findsNothing);
    await tester.tap(find.bySemanticsLabel(RegExp('^聚焦「后端开发」的视图')));
    await _settle(tester);
    expect(find.text('2 人活跃 · 1 人等你'), findsNothing);
    final card = find.descendant(
      of: find.byType(TeamChatWorkingView),
      matching: find.textContaining('补全 teams 接口', findRichText: true),
    );
    expect(card, findsOneWidget);
    expect(tester.getTopLeft(card).dy, inInclusiveRange(0, 860));
    // 那一行寫著正在執行的命令。
    expect(find.textContaining('cargo test --lib teams', findRichText: true), findsWidgets);
    // 「任务 0/1」：打開右側欄的「团队」分頁。
    await tester.tap(find.text('任务 0/1'));
    await _settle(tester);
    expect(find.byType(TeamInspector), findsOneWidget);
    if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/team-session-inspector-desktop-light.png'));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机的状态列只放活跃人数与待处理的点，团队现场里有任务、验证、待处理的入口', (tester) async {
    _size(tester, desktop: false);
    await tester.pumpWidget(_screen(_api()));
    await _settle(tester);
    expect(find.text('2/3'), findsOneWidget);
    expect(find.text('任务 0/1'), findsNothing);
    await tester.tap(find.text('2/3'));
    await _settle(tester);
    expect(find.text('任务 0/1 ›'), findsOneWidget);
    expect(find.text('1 项待处理 ›'), findsOneWidget);
    if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/team-live-mobile-light.png'));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('经 CPA 的 Codex 成员：卡片、团队现场与右侧栏的额度照账号池，只读一次、不带 refresh', (tester) async {
    _size(tester, desktop: true);
    final original = cpaQuotaPlugin.value;
    addTearDown(() => cpaQuotaPlugin.value = original);
    cpaQuotaPlugin.value = true;
    final fake = _api(backend: 'codex');
    await tester.pumpWidget(_screen(fake, desktop: true));
    await _settle(tester);
    await _tab(tester, LeaderTab.team);
    // 「团队动态」裡後端開發正在執行的那一行：展開後有額度圖示，點了看詳情，照帳號池（平均剩 37%，已用 63%）。
    final working = find.byType(TeamChatWorkingView);
    expect(working, findsOneWidget);
    await tester.tap(find.descendant(of: working, matching: find.byType(TeamTap)).first);
    await _settle(tester);
    await tester.tap(find.descendant(of: working, matching: find.bySemanticsLabel(RegExp('^后端开发 状态.*额度 63%'))));
    await _settle(tester);
    expect(find.text('账号池额度'), findsOneWidget);
    expect(find.text('平均已用 63%'), findsOneWidget);
    await tester.tapAt(const Offset(5, 400));
    await _settle(tester);
    // 「团队现场」：同一位成員的額度圖示也照帳號池。
    await tester.tap(find.text('2/3 活跃'));
    await _settle(tester);
    expect(find.text('2 人活跃 · 1 人等你'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^后端开发 状态.*额度 63%')), findsWidgets);
    await tester.tapAt(const Offset(5, 400));
    await _settle(tester);
    // 右側欄「团队」分頁。
    await tester.tap(find.text('任务 0/1'));
    await _settle(tester);
    expect(find.bySemanticsLabel(RegExp('^后端开发 状态.*额度 63%')), findsWidgets);
    final reads = [
      for (final (method, path) in fake.requests)
        if (path.contains('/cpa')) '$method $path',
    ];
    // Codex 的帳號池只讀一次（卡片、团队现场、右側欄共用同一份）；Claude 那一份照統籌會話頁的規則讀取。
    expect(reads.where((read) => read.contains('/codex/')), ['GET /agents/codex/cpa/quota']);
    expect(reads.where((read) => read.contains('refresh')), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('休假成员在状态列活跃人数不计入，团队现场标出休假，输入框 @ 休假成员提示且仍可发送', (tester) async {
    final prevOffset = debugVacationUtcOffset;
    final prevNow = debugVacationNowMs;
    addTearDown(() {
      debugVacationUtcOffset = prevOffset;
      debugVacationNowMs = prevNow;
    });
    debugVacationUtcOffset = const Duration(hours: 8);
    debugVacationNowMs = DateTime.utc(2026, 12, 3, 14, 0).millisecondsSinceEpoch;
    final untilUtc = DateTime.utc(2026, 12, 3, 18, 30).millisecondsSinceEpoch;

    _size(tester, desktop: true);
    final fake = _api();
    final baseAnswer = fake.answer;
    fake.answer = (method, path) {
      final raw = baseAnswer?.call(method, path);
      if (method == 'GET' && path.startsWith('/teams/team_1') && raw is Map) {
        final team = Map<String, Object?>.from(raw.cast<String, Object?>());
        team['members'] = [
          for (final item in team['members']! as List)
            if ((item as Map)['sessionId'] == 's_be')
              {
                ...item.cast<String, Object?>(),
                'vacation': {'since': debugVacationNowMs! - 60000, 'until': untilUtc},
              }
            else
              item,
        ];
        return team;
      }
      return raw;
    };
    await tester.pumpWidget(_screen(fake, desktop: true));
    await _settle(tester);

    // 原本 2/3 活跃（s_be running + s_fe waiting_approval），s_be 休假後變 1/3 活跃。
    expect(find.text('1/3 活跃'), findsOneWidget);
    await tester.tap(find.text('1/3 活跃'));
    await _settle(tester);
    // 休假成員預設折疊於「已休假（1）」分組，展開後顯示休假狀態與回歸時間。
    expect(find.text('已休假（1）'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('live-vacation-group:team_1')));
    await _settle(tester);
    expect(find.text('休假'), findsOneWidget);
    expect(find.text('休假中 · 12-04 02:30 回归'), findsOneWidget);
    await tester.tapAt(const Offset(5, 400));
    await _settle(tester);

    // 輸入框 @ 休假成員顯示提示且仍可送出。
    final field = find.byType(EditableText).first;
    await tester.enterText(field, '@后端开发 临时确认下接口字段');
    await _settle(tester);
    expect(find.text(teamVacationMentionHint), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('发送'));
    await _settle(tester);
    expect(fake.posts.any((p) => p.$1 == '/teams/team_1/messages'), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('验证结果画成「验证结果」卡片；你贴上的通知原文、说明之后打的「【角色说明】」照你的消息画', (tester) async {
    _size(tester, desktop: true);
    const pasted = '$teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T01 的一轮工作\n这条是什么意思？';
    const typedRole = '【角色说明】负责验收，这样写对吗？';
    final fake = _api();
    final base = fake.answer!;
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/sessions/s_lead/transcript') => {
        ..._transcript(),
        'events': [
          ...(_transcript()['events']! as List),
          {
            'kind': 'user',
            'uuid': 'u3',
            'at': _now - 20000,
            'text': '$teamVerifyHead后端测试 · 失败 · 用时 4 分钟\nerror: 断言失败\n日志：/var/lib/tap-code/verify/x.log',
          },
          {'kind': 'assistant', 'uuid': 'a3', 'at': _now - 19000, 'text': '已查看验证结果。'},
          {'kind': 'user', 'uuid': 'u4', 'at': _now - 10000, 'text': pasted},
          {'kind': 'assistant', 'uuid': 'a4', 'at': _now - 9000, 'text': '这是成员进展的通知。'},
          // 前面接著團隊說明（第一次收到），你打的「【角色说明】…」照樣是你的消息。
          {
            'kind': 'user',
            'uuid': 'u5',
            'at': _now - 8000,
            'text': '$teamBriefingHead你是统筹。\n\n$teamUserLine\n$typedRole',
          },
          {'kind': 'assistant', 'uuid': 'a5', 'at': _now - 7000, 'text': '这样写可以。'},
        ],
      },
      ('GET', final p) when p.startsWith('/teams/team_1') && !p.contains('afterSeq') => {
        ..._detail(),
        'events': [
          ...(_detail()['events']! as List),
          _ev(
            10,
            'user_msg',
            {'text': pasted, 'targetSessionId': 's_lead', 'targetName': '统筹'},
            sid: 's_lead',
            at: _now - 10500,
          ),
          _ev(
            11,
            'user_msg',
            {'text': typedRole, 'targetSessionId': 's_lead', 'targetName': '统筹'},
            sid: 's_lead',
            at: _now - 8500,
          ),
        ],
      },
      _ => base(method, path),
    };
    await tester.pumpWidget(_screen(fake, desktop: true));
    await _settle(tester);
    // 你自己貼上的通知原文：照你的訊息畫成泡泡，不收成卡片；跟你打的其他字一樣在「对话」。
    final asked = find.textContaining('这条是什么意思？', findRichText: true);
    expect(asked, findsOneWidget);
    expect(find.ancestor(of: asked, matching: find.byType(TeamNoticeCard)), findsNothing);
    // 前面接著團隊說明時，你打的字照樣畫成泡泡。
    final role = find.textContaining('这样写对吗？', findRichText: true);
    expect(role, findsOneWidget);
    expect(find.ancestor(of: role, matching: find.byType(TeamNoticeCard)), findsNothing);
    // 輪次導覽也照你的字寫：你貼上的通知原文不寫成「团队通知 · 1 条成员进展」。「对话」照時間順序是每一輪：
    // 第一則提問、Tap-Code 送的進展通知與驗證結果、貼上的原文、打的「【角色说明】」。
    expect(find.semantics.byLabel(RegExp('^第 2 轮：团队通知 · 1 条成员进展')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 3 轮：验证结果 · 后端测试 · 失败')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 4 轮：${RegExp.escape(teamNoticeHead)}成员有新的进展')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 5 轮：${RegExp.escape(typedRole)}')), findsOne);
    // 驗證結果在「团队动态」只看团队通知時：一張卡片，標題「验证结果」，一列寫失敗與用時；日誌尾段收在原文裡。
    await _tab(tester, LeaderTab.team);
    await _notices(tester);
    final verify = find.byWidgetPredicate((widget) => widget is TeamNoticeCard && widget.title == '验证结果');
    expect(verify, findsOneWidget);
    expect(find.bySemanticsLabel('验证失败 · 后端测试 · 用时 4 分钟'), findsOneWidget);
    expect(find.textContaining('error: 断言失败'), findsNothing);
    expect(find.textContaining('这条是什么意思？', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('有事件时，通知卡片的小标与轮次导览的条数都照事件；纪录里换行变成空白的你的消息仍照你的字', (tester) async {
    _size(tester, desktop: true);
    // 原文只拆得出 1 條（換行變成空白，結論裡的「1. 2.」不算），事件寫了 2 條：小標與輪次導覽都照事件。
    const flat = '$teamNoticeHead成员有新的进展： 1. 「后端开发」完成了任务 T01的一轮工作。结论：1. 加接口 2. 加测试 接下来： - 检查结果';
    const pasted = '$teamNoticeHead成员有新的进展：\n1. 「后端开发」完成了 T01 的一轮工作\n这条是什么意思？';
    final fake = _api();
    final base = fake.answer!;
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/sessions/s_lead/transcript') => {
        ..._transcript(),
        'events': [
          ...(_transcript()['events']! as List),
          {'kind': 'user', 'uuid': 'u3', 'at': _now - 20000, 'text': flat},
          {'kind': 'assistant', 'uuid': 'a3', 'at': _now - 19000, 'text': '已检查两位成员的进展。'},
          // 你貼上的通知原文，紀錄裡換行變成空白。
          {'kind': 'user', 'uuid': 'u4', 'at': _now - 10000, 'text': pasted.replaceAll('\n', ' ')},
          {'kind': 'assistant', 'uuid': 'a4', 'at': _now - 9000, 'text': '这是成员进展的通知。'},
        ],
      },
      ('GET', final p) when p.startsWith('/teams/team_1') && !p.contains('afterSeq') => {
        ..._detail(),
        'events': [
          ...(_detail()['events']! as List),
          _ev(
            10,
            'system',
            {
              'text': '已通知统筹：2 条成员进展',
              'notice': true,
              'withMessage': false,
              'deliveredAt': _now - 20500,
              'entries': [
                {'sessionId': 's_be', 'member': '后端开发', 'taskId': 'task_1', 'taskCode': 'T01', 'kind': 'turn'},
                {'sessionId': 's_fe', 'member': '前端开发', 'kind': 'turn'},
              ],
            },
            sid: 's_lead',
            at: _now - 20500,
          ),
          _ev(
            11,
            'user_msg',
            {'text': pasted, 'targetSessionId': 's_lead', 'targetName': '统筹'},
            sid: 's_lead',
            at: _now - 10500,
          ),
        ],
      },
      _ => base(method, path),
    };
    await tester.pumpWidget(_screen(fake, desktop: true));
    await _settle(tester);
    // 紀錄裡換行變成空白的你的訊息：照空白壓成一格比對，泡泡與輪次導覽仍照你的字，放在「对话」；前面兩輪是
    // Tap-Code 送的通知。
    expect(find.semantics.byLabel(RegExp('^第 3 轮：团队通知 · 2 条成员进展')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 4 轮：${RegExp.escape(teamNoticeHead)}成员有新的进展')), findsOne);
    final asked = find.textContaining('这条是什么意思？', findRichText: true);
    expect(asked, findsOneWidget);
    expect(find.ancestor(of: asked, matching: find.byType(TeamNoticeCard)), findsNothing);
    // 兩則通知在「团队动态」只看团队通知時：小標的條數照事件。
    await _tab(tester, LeaderTab.team);
    await _notices(tester);
    final card = find.byWidgetPredicate((widget) => widget is TeamNoticeCard && widget.label == '团队通知 · 2 条成员进展');
    expect(card, findsOneWidget);
    // 沒有事件時照原文：前一則通知仍是 1 條（照它自己的事件）。
    expect(
      find.byWidgetPredicate((widget) => widget is TeamNoticeCard && widget.label == '团队通知 · 1 条成员进展'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('轮次导览只在「对话」；团队动态有新内容时写未读数，打开就清掉', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    final base = fake.answer!;
    var newer = const <Object>[];
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/sessions/s_lead/transcript') => {
        ..._transcript(),
        'events': [
          ...(_transcript()['events']! as List),
          {'kind': 'user', 'uuid': 'u3', 'at': _now - 30000, 'text': '先做登录页'},
          {'kind': 'assistant', 'uuid': 'a3', 'at': _now - 29000, 'text': '已安排前端开发。'},
          {'kind': 'turn', 'at': _now - 28000, 'ms': 1000},
          {'kind': 'user', 'uuid': 'u4', 'at': _now - 20000, 'text': '$teamVerifyHead后端测试 · 通过 · 用时 4 分钟'},
          {'kind': 'assistant', 'uuid': 'a4', 'at': _now - 19000, 'text': '验证已通过。'},
        ],
      },
      ('GET', final p) when p.startsWith('/teams/team_1') && p.contains('afterSeq') => {..._detail(), 'events': newer},
      _ => base(method, path),
    };
    await tester.pumpWidget(_screen(fake, desktop: true));
    await _settle(tester);
    // 「对话」的輪次導覽照時間順序是每一輪：你的兩則提問，以及統籌處理通知、驗證結果的那兩輪。
    expect(find.semantics.byLabel(RegExp('^第 1 轮：请拆分任务')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 2 轮：团队通知 · 1 条成员进展')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 3 轮：先做登录页')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 4 轮：验证结果 · 后端测试 · 通过')), findsOne);
    // 打開時已有的團隊動態不算未讀。
    expect(find.byKey(const ValueKey('team-lead-unread')), findsNothing);
    // 新的回報進來（送出訊息後重讀團隊事件）：「团队动态」旁寫 1。
    newer = [
      _ev(21, 'task_done', {'text': '接口已补全'}, sid: 's_be', task: 'task_1', at: _now - 1000),
    ];
    final field = find.byType(EditableText).last;
    await tester.tap(field);
    await tester.enterText(field, '继续推进');
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(find.byKey(const ValueKey('team-lead-unread')), findsOneWidget);
    expect(find.bySemanticsLabel('团队动态，1 条未读'), findsOneWidget);
    // 「团队动态」是一份清單：打開就看得到新的內容，未讀歸零；沒有輪次導覽。
    await _tab(tester, LeaderTab.team);
    expect(find.textContaining('接口已补全', findRichText: true), findsOneWidget);
    expect(find.byKey(const ValueKey('team-lead-unread')), findsNothing);
    expect(find.semantics.byLabel(RegExp('^第 \\d 轮：')), findsNothing);
    // 回到「对话」：看過的不再算，輪次導覽換回每一輪。
    await _tab(tester, LeaderTab.chat);
    expect(find.byKey(const ValueKey('team-lead-unread')), findsNothing);
    expect(find.semantics.byLabel(RegExp('^第 3 轮：先做登录页')), findsOne);
    expect(find.semantics.byLabel(RegExp('^第 2 轮：团队通知')), findsOne);
    expect(tester.takeException(), isNull);
  });

  for (final desktop in [true, false]) {
    final where = desktop ? '电脑' : '手机';
    testWidgets('「面板」只在伺服器有面板时出现，原地切换，对话保留捲动位置，电脑保留输入卡、手机隐藏输入卡，发给统筹后回到「对话」（$where）', (tester) async {
      _size(tester, desktop: desktop);
      // 舊伺服器：沒有「面板」。
      await tester.pumpWidget(_screen(_api(), desktop: desktop));
      await _settle(tester);
      expect(find.byKey(const ValueKey('leader-tab:team')), findsOneWidget);
      expect(find.byKey(const ValueKey('leader-tab:dashboard')), findsNothing);

      final fake = _api();
      final base = fake.answer!;
      fake.answer = (method, path) =>
          method == 'GET' && path.startsWith('/teams/team_1/dashboard') ? sampleDashboardJson() : base(method, path);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        _screen(
          fake,
          desktop: desktop,
          visible: true,
          capabilities: const {'teamLeaderControl': true, 'teamDashboard': true},
        ),
      );
      await _settle(tester);
      final conversation = find.byType(Scrollable, skipOffstage: false);
      final chatScroll = tester.state<ScrollableState>(
        find.descendant(of: find.byType(Conversation), matching: conversation).first,
      );
      final routes = <Route<dynamic>>[];
      Navigator.of(tester.element(find.byType(SessionScreen))).popUntil((route) {
        routes.add(route);
        return true;
      });
      await _tab(tester, LeaderTab.dashboard);
      // 原地切換：面板取代對話捲動區，沒有推入新的一頁；電腦保留輸入卡，手機隱藏輸入卡以釋放高度。
      expect(find.byType(TeamDashboardView), findsOneWidget);
      expect(find.byType(Conversation), findsNothing);
      expect(find.byKey(const ValueKey('leader-tab:chat')), findsOneWidget);
      expect(find.byType(Composer), desktop ? findsOneWidget : findsNothing);
      // 概览的指標卡：電腦保留三張卡，手機縮成一行「近 7 天：完成 N · 首次通过 N% · 返工 N%」。
      expect(desktop ? find.text('任务完成') : find.textContaining('近 7 天：完成'), findsOneWidget);
      expect(fake.requests.where((r) => r.$2.startsWith('/teams/team_1/dashboard?range=7d')), hasLength(1));
      final again = <Route<dynamic>>[];
      Navigator.of(tester.element(find.byType(SessionScreen))).popUntil((route) {
        again.add(route);
        return true;
      });
      expect(again, routes);
      // 切回「对话」：同一份對話（沒有拆掉重建），捲動位置照舊，手機輸入卡恢復。
      await _tab(tester, LeaderTab.chat);
      expect(find.byType(TeamDashboardView), findsNothing);
      expect(find.byType(Composer), findsOneWidget);
      final back = tester.state<ScrollableState>(
        find.descendant(of: find.byType(Conversation), matching: conversation).first,
      );
      expect(back, same(chatScroll));
      // 面板任務清單整列可點：換到「团队动态」（找得到任務卡片時定位到它，這裡沒有就到最新）。
      await _tab(tester, LeaderTab.dashboard);
      final look = find.byKey(const ValueKey('dashboard-needs-item:T311'));
      await tester.ensureVisible(look);
      await tester.tap(look);
      await _settle(tester);
      expect(find.byType(TeamDashboardView), findsNothing);
      expect(find.byType(Conversation), findsOneWidget);
      // 在「面板」發給統籌（電腦按 Enter 送出）：送出後回到「对话」。
      if (desktop) {
        await _tab(tester, LeaderTab.dashboard);
        final field = find.byType(EditableText).last;
        await tester.tap(field);
        await tester.enterText(field, '看一下 T311');
        await _settle(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await _settle(tester);
        expect(fake.posts.where((post) => post.$1 == '/teams/team_1/messages'), hasLength(1));
        expect(find.byType(TeamDashboardView), findsNothing);
        expect(find.byType(Conversation), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('藏起的一边拿不到焦点；切到别的会话时面板不读、回来时补读', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    final base = fake.answer!;
    fake.answer = (method, path) =>
        method == 'GET' && path.startsWith('/teams/team_1/dashboard') ? sampleDashboardJson() : base(method, path);
    final key = GlobalKey();
    Widget screen({required bool visible}) => _screen(
      fake,
      screenKey: key,
      desktop: true,
      visible: visible,
      capabilities: const {'teamLeaderControl': true, 'teamDashboard': true},
    );
    int reads() => fake.requests.where((r) => r.$2.startsWith('/teams/team_1/dashboard')).length;
    bool focusInside(Type type) {
      final context = FocusManager.instance.primaryFocus?.context;
      if (context == null) return false;
      var inside = false;
      context.visitAncestorElements((element) {
        if (element.widget.runtimeType == type) inside = true;
        return !inside;
      });
      return inside;
    }

    await tester.pumpWidget(screen(visible: true));
    await _settle(tester);
    await _tab(tester, LeaderTab.dashboard);
    // 面板上按 Tab 走一圈：焦點不會跑進藏起來的對話。
    for (var i = 0; i < 40; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(focusInside(Conversation), isFalse, reason: '第 ${i + 1} 次 Tab');
    }
    // 回到「对话」：焦點不會停在藏起來的面板上。
    await _tab(tester, LeaderTab.chat);
    for (var i = 0; i < 40; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(focusInside(TeamDashboardView), isFalse, reason: '第 ${i + 1} 次 Tab');
    }
    // 停在「面板」時切到別的會話（會話頁留著、不可見）：輪詢停止；回來時補讀。
    await _tab(tester, LeaderTab.dashboard);
    final before = reads();
    await tester.pumpWidget(screen(visible: false));
    await tester.pump(const Duration(minutes: 3));
    expect(reads(), before, reason: '不可见时不读');
    await tester.pumpWidget(screen(visible: true));
    await _settle(tester);
    expect(reads(), before + 1, reason: '回到画面时补读');
    expect(tester.takeException(), isNull);
  });

  testWidgets('「对话」往前读照轮数读、不带 own=（后端支持也一样），读到的通知那几轮画成小字并接着统筹的回复，读到开头为止', (tester) async {
    _size(tester, desktop: true, tall: true);
    final fake = _api();
    final base = fake.answer!;
    Map<String, Object> user(String uuid, String text, int at) => {
      'kind': 'user',
      'uuid': uuid,
      'at': at,
      'text': text,
    };
    Map<String, Object> reply(String uuid, String text, int at) => {
      'kind': 'assistant',
      'uuid': uuid,
      'at': at,
      'text': text,
    };
    final notice = '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 「后端开发」完成了 T01 的一轮工作';
    // 最新的一頁是你最近的一則提問；往前每一頁都只有通知（以前「对话」讀到這種頁看不到新的，要帶 own= 一直讀到你的訊息）。
    Map<String, Object?> page(int start, int cursor, bool more, List<Object> events) => {
      ..._transcript(),
      'start': start,
      'cursor': cursor,
      'size': 5100,
      'more': more,
      'events': events,
    };
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/sessions/s_lead/transcript') => page(5000, 5100, true, [
        user('u9', '最新的提问', _now - 10000),
        reply('a9', '已处理。', _now - 9000),
        {'kind': 'turn', 'at': _now - 8000, 'ms': 1000},
      ]),
      ('GET', final p) when p.startsWith('/sessions/s_lead/transcript/prompts') => {
        'agentSessionId': 'a1',
        'prompts': const <Object>[],
      },
      ('GET', final p) when p.startsWith('/sessions/s_lead/transcript?before=5000') => page(3000, 5000, true, [
        user('n1', notice, _now - 60000),
        reply('r1', '已处理第一则进展。', _now - 59500),
        {'kind': 'turn', 'at': _now - 59000, 'ms': 500},
      ]),
      ('GET', final p) when p.startsWith('/sessions/s_lead/transcript?before=3000') => page(1000, 3000, true, [
        user('n2', notice, _now - 80000),
        reply('r2', '已处理第二则进展。', _now - 79500),
        {'kind': 'turn', 'at': _now - 79000, 'ms': 500},
      ]),
      ('GET', final p) when p.startsWith('/sessions/s_lead/transcript?before=1000') => page(0, 1000, false, [
        user('u1', '最早的提问', _now - 95000),
        reply('a1', '已拆分任务。', _now - 94000),
        {'kind': 'turn', 'at': _now - 93000, 'ms': 500},
      ]),
      _ => base(method, path),
    };
    await tester.pumpWidget(
      _screen(
        fake,
        desktop: true,
        visible: true,
        capabilities: const {'teamLeaderControl': true, 'transcriptOwnPrompts': true},
      ),
    );
    await _settle(tester);
    final reads = [
      for (final (_, path) in fake.requests)
        if (path.contains('transcript?before=')) path,
    ];
    // 進入時自動往前讀：每一次都多出輪次，讀到開頭為止，一次也不帶 own=。
    expect(reads, [
      '/sessions/s_lead/transcript?before=5000&prompts=3',
      '/sessions/s_lead/transcript?before=3000&prompts=3',
      '/sessions/s_lead/transcript?before=1000&prompts=3',
    ]);
    // 讀到的通知那兩輪在「对话」：一行小字，下面是統籌的回覆，照時間接在你最新的提問前面。
    expect(find.byType(TeamNoticeLine), findsNWidgets(2));
    expect(find.byType(TeamNoticeCard), findsNothing);
    final second = find.text('已处理第二则进展。', findRichText: true);
    final first = find.text('已处理第一则进展。', findRichText: true);
    final latest = find.text('最新的提问', findRichText: true);
    expect(_top(tester, second), lessThan(_top(tester, first)));
    expect(_top(tester, first), lessThan(_top(tester, latest)));
    // 最早的提問在最上面（往上捲才畫出來），前面沒有更早的內容。
    await tester.drag(
      find.descendant(of: find.byType(Conversation), matching: find.byType(Scrollable)).first,
      const Offset(0, 3000),
    );
    await _settle(tester);
    final earliest = find.descendant(
      of: find.byType(CustomScrollView),
      matching: find.text('最早的提问', findRichText: true),
    );
    expect(earliest, findsOneWidget);
    expect(_top(tester, earliest), lessThan(_top(tester, second)));
    expect(find.textContaining('读取更早的内容', findRichText: true), findsNothing);
    // 「团队动态」的「团队通知」：同一份紀錄，只有兩張通知卡片，不再另外往前讀。
    await _tab(tester, LeaderTab.team);
    await _notices(tester);
    expect(find.byType(TeamNoticeCard), findsNWidgets(2));
    expect(find.text('已处理第一则进展。', findRichText: true), findsNothing);
    expect(fake.requests.where((r) => r.$2.contains('transcript?before=')), hasLength(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('插入的你的消息在一页开头、那一轮的开头在更早一页时，进入「对话」一次就看得到它', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    final base = fake.answer!;
    final notice = '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 「后端开发」完成了 T01 的一轮工作';
    Map<String, Object> reply(String uuid, int at) => {'kind': 'assistant', 'uuid': uuid, 'at': at, 'text': '已处理。'};
    // 那一輪的中間：回覆、你插入的訊息、回覆；之後再三則通知。
    final middle = <Object>[
      reply('m1', _now - 70000),
      {'kind': 'queued', 'uuid': 'q1', 'at': _now - 69000, 'text': '顺便看一下设置页'},
      reply('m2', _now - 68000),
      {'kind': 'turn', 'at': _now - 67000, 'ms': 3000},
      for (var i = 0; i < 3; i++) ...[
        {'kind': 'user', 'uuid': 'n$i', 'at': _now - 60000 + i * 1000, 'text': notice},
        reply('r$i', _now - 59500 + i * 1000),
        {'kind': 'turn', 'at': _now - 59000 + i * 1000, 'ms': 500},
      ],
    ];
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/sessions/s_lead/transcript') => {
        ..._transcript(),
        'start': 5000,
        'cursor': 5100,
        'size': 5100,
        'more': true,
        'events': [
          {'kind': 'user', 'uuid': 'u9', 'at': _now - 10000, 'text': '最新的提问'},
          reply('a9', _now - 9000),
          {'kind': 'turn', 'at': _now - 8000, 'ms': 1000},
        ],
      },
      ('GET', final p) when p.startsWith('/sessions/s_lead/transcript/prompts') => {
        'agentSessionId': 'a1',
        'prompts': const <Object>[],
      },
      // 讀到的一段從那一輪的中間開始：那一輪的開頭在更早一頁、這裡讀不到（「对话」照樣畫出讀到的那一段）。
      ('GET', final p) when p.startsWith('/sessions/s_lead/transcript?before=5000') => {
        ..._transcript(),
        'start': 2000,
        'cursor': 5000,
        'size': 5100,
        'more': true,
        'events': middle,
      },
      ('GET', final p) when p.startsWith('/sessions/s_lead/transcript?before=2000') => const ApiError('读取失败', 500),
      _ => base(method, path),
    };
    await tester.pumpWidget(
      _screen(
        fake,
        desktop: true,
        visible: true,
        capabilities: const {'teamLeaderControl': true, 'transcriptOwnPrompts': true},
      ),
    );
    await _settle(tester);
    final reads = [
      for (final (_, path) in fake.requests)
        if (path.contains('transcript?before=')) path,
    ];
    expect(reads.first, '/sessions/s_lead/transcript?before=5000&prompts=3');
    expect(reads.every((path) => !path.contains('own=')), isTrue, reason: '「对话」不再带 own=：$reads');
    // 往上捲到讀到的那一段開頭：插入的那則在「对话」，前面那一輪的開頭還沒讀進來。
    await tester.drag(
      find.descendant(of: find.byType(Conversation), matching: find.byType(Scrollable)).first,
      const Offset(0, 3000),
    );
    await _settle(tester);
    expect(find.text('顺便看一下设置页', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('停止自动读之后，往上捲超过上一次自动读的位置会再读一次', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    final base = fake.answer!;
    final notice = '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 「后端开发」完成了 T01 的一轮工作';
    fake.answer = (method, path) => switch ((method, path)) {
      // 最新的一頁：四輪你自己的訊息加上底部成員待處理審批卡，內容超過一屏且離頂端不到自動讀門檻（進入時自動讀一次）。
      ('GET', '/sessions/s_lead/transcript') => {
        ..._transcript(),
        'start': 50000,
        'cursor': 50100,
        'size': 50100,
        'more': true,
        'events': [
          for (var i = 0; i < 4; i++) ...[
            {'kind': 'user', 'uuid': 'u$i', 'at': _now - 40000 + i * 1000, 'text': '第 $i 则提问'},
            {'kind': 'assistant', 'uuid': 'a$i', 'at': _now - 39500 + i * 1000, 'text': '已处理。\n\n第二段说明。'},
            {'kind': 'turn', 'at': _now - 39000 + i * 1000, 'ms': 500},
          ],
        ],
      },
      ('GET', final p) when p.startsWith('/sessions/s_lead/transcript/prompts') => {
        'agentSessionId': 'a1',
        'prompts': const <Object>[],
      },
      // 每往前一頁都只有通知。
      ('GET', final p) when p.startsWith('/sessions/s_lead/transcript?before=') => () {
        final before = int.parse(RegExp(r'before=(\d+)').firstMatch(p)![1]!);
        return {
          ..._transcript(),
          'start': before - 1000,
          'cursor': before,
          'size': 50100,
          'more': true,
          'events': [
            {'kind': 'user', 'uuid': 'n$before', 'at': _now - 90000 + before ~/ 1000, 'text': notice},
            {'kind': 'assistant', 'uuid': 'r$before', 'at': _now - 89000 + before ~/ 1000, 'text': '已处理。'},
          ],
        };
      }(),
      _ => base(method, path),
    };
    int reads() => fake.requests.where((r) => r.$2.contains('transcript?before=')).length;
    await tester.pumpWidget(
      _screen(
        fake,
        desktop: true,
        visible: true,
        capabilities: const {'teamLeaderControl': true, 'transcriptOwnPrompts': true},
      ),
    );
    await _settle(tester);
    final first = reads();
    // 讀到的通知那幾輪在「对话」畫成小字與回覆，每次都多出內容：自動讀到上限（三次）或填滿一屏就停。
    expect(first, inInclusiveRange(1, 3), reason: '进入时自动读，读到上限或填满一屏就停');
    // 沒有往上捲：再等也不讀。
    await _settle(tester);
    expect(reads(), first);
    // 往上捲：超過上一次自動讀的位置，重新算次數再讀；每頁只多出一行小字與回覆，仍離頂端不遠就接著讀，最多再讀三次。
    final list = find.descendant(of: find.byType(Conversation), matching: find.byType(Scrollable)).first;
    await tester.drag(list, const Offset(0, 400));
    await _settle(tester);
    expect(reads(), inInclusiveRange(first + 1, first + 3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('统筹正在处理通知时，「对话」画那一轮（通知的小字、回复与工作中的胶囊），「团队动态」只有卡片、胶囊标示「对话」，点击切回', (tester) async {
    _size(tester, desktop: true, tall: true);
    final fake = _api();
    final base = fake.answer!;
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/sessions/s_lead/transcript') => {
        ..._transcript(),
        'events': [
          ...(_transcript()['events']! as List),
          _ownTasks(_now - 11000),
          {
            'kind': 'tool',
            'uuid': 't_team',
            'at': _now - 10000,
            'id': 'chk',
            'name': 'Bash',
            'summary': 'cargo test --lib',
          },
        ],
      },
      _ => base(method, path),
    };
    // 統籌在工作，最後一輪是 Tap-Code 送的進展通知且有正在執行的命令。
    await tester.pumpWidget(_screen(fake, desktop: true, session: _leader(cli: 'busy')));
    await _settle(tester);

    // 「对话」：那一輪照時間接在你的提問後面（通知只寫一行小字，下面是統籌的回覆），工作膠囊不標示別的分頁。
    expect(find.byKey(const ValueKey('leader-busy-elsewhere')), findsNothing);
    expect(find.text('统筹正在处理团队动态'), findsNothing);
    expect(find.byType(TeamNoticeCard), findsNothing);
    expect(find.byType(TeamNoticeLine), findsOneWidget);
    expect(find.text('请拆分任务', findRichText: true), findsOneWidget);
    expect(find.text('已检查，接口还在补全。', findRichText: true), findsOneWidget);
    final pillBefore = tester.state(find.byType(LivePill));
    final dockBefore = tester.state(find.byType(WorkDock));
    expect(find.byType(LivePill), findsOneWidget);
    expect(find.byType(WorkDock), findsOneWidget);
    expect(tester.widget<LivePill>(find.byType(LivePill)).elsewhereLabel, isNull);
    expect(find.bySemanticsLabel(RegExp('查看团队动态中的当前进展')), findsNothing);
    // 正在執行的命令寫在自動展開的步驟記錄裡（標題列寫類別統計），工作小卡只列任務清單。
    expect(
      find.descendant(of: find.byType(TraceHead), matching: find.textContaining('运行 1', findRichText: true)),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(TracePanel),
        matching: find.textContaining('cargo test --lib', findRichText: true),
      ),
      findsOneWidget,
    );
    expect(find.descendant(of: find.byType(WorkDock), matching: find.textContaining('核对接口')), findsOneWidget);
    expect(tester.widget<Composer>(find.byType(Composer)).flatTop, isTrue);

    // 切到「团队动态」：切到「团队通知」只有通知卡片、沒有統籌的回覆；同一個膠囊與任務小卡不消失、不重建，膠囊標示「对话」。
    await _tab(tester, LeaderTab.team);
    await _notices(tester);
    expect(find.byType(TeamNoticeCard), findsOneWidget);
    expect(find.text('已检查，接口还在补全。', findRichText: true), findsNothing);
    expect(find.byType(LivePill), findsOneWidget);
    expect(find.byType(WorkDock), findsOneWidget);
    expect(identical(tester.state(find.byType(LivePill)), pillBefore), isTrue);
    expect(identical(tester.state(find.byType(WorkDock)), dockBefore), isTrue);
    expect(tester.widget<LivePill>(find.byType(LivePill)).elsewhereLabel, '对话');
    expect(find.bySemanticsLabel(RegExp('查看对话中的当前进展')), findsOneWidget);
    // 膠囊內容固定：另一分頁只標示「对话」，前面的內容與本分頁相同，不改寫當前執行的命令。
    expect(
      find.descendant(of: find.byType(LivePill), matching: find.textContaining('cargo test --lib', findRichText: true)),
      findsNothing,
    );

    // 點擊膠囊切回「对话」：同一實例仍在，不再標示。
    await tester.tap(find.byType(LivePill));
    await _settle(tester);
    expect(find.byType(TeamNoticeLine), findsOneWidget);
    expect(find.text('已检查，接口还在补全。', findRichText: true), findsOneWidget);
    expect(identical(tester.state(find.byType(LivePill)), pillBefore), isTrue);
    expect(identical(tester.state(find.byType(WorkDock)), dockBefore), isTrue);
    expect(tester.widget<LivePill>(find.byType(LivePill)).elsewhereLabel, isNull);
    expect(tester.widget<Composer>(find.byType(Composer)).flatTop, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('「对话」里通知那一行小字写通知与时间，点击或用键盘按 Enter 切到「团队动态」并定位到那张卡片；筛选藏起卡片时先恢复全部', (tester) async {
    _size(tester, desktop: true, tall: true);
    final fake = _api();
    final base = fake.answer!;
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/sessions/s_lead/transcript') => {
        ..._transcript(),
        'events': [
          ...(_transcript()['events']! as List),
          {'kind': 'turn', 'at': _now - 57000, 'ms': 1000},
          {'kind': 'user', 'uuid': 'u3', 'at': _now - 30000, 'text': '先做登录页'},
          {'kind': 'assistant', 'uuid': 'a3', 'at': _now - 29000, 'text': '已安排前端开发。'},
          {'kind': 'turn', 'at': _now - 28000, 'ms': 1000},
        ],
      },
      _ => base(method, path),
    };
    await tester.pumpWidget(_screen(fake, desktop: true));
    await _settle(tester);
    // 照時間順序：你的提問、通知的小字、統籌處理通知的回覆、你的下一則提問。
    final line = find.text('收到团队通知：1 条成员进展');
    expect(line, findsOneWidget);
    // 只看清單裡的（捲出頁頂的那一句另外停一份在頁頂）。
    final asked = find.descendant(of: find.byType(CustomScrollView), matching: find.text('请拆分任务', findRichText: true));
    final handled = find.text('已检查，接口还在补全。', findRichText: true);
    final next = find.text('先做登录页', findRichText: true);
    expect(_top(tester, asked), lessThan(_top(tester, line)));
    expect(_top(tester, line), lessThan(_top(tester, handled)));
    expect(_top(tester, handled), lessThan(_top(tester, next)));
    // 小字寫送達的時間；讀屏念出通知、時間與去向。
    final time = format.clock(_now - 59000);
    expect(find.descendant(of: find.byType(TeamNoticeLine), matching: find.text(time)), findsOneWidget);
    expect(find.bySemanticsLabel('收到团队通知：1 条成员进展，$time，查看团队动态中的这条通知'), findsOneWidget);

    // 點擊：切到「团队动态」，那張通知卡片在畫面裡。
    await tester.tap(line);
    await _settle(tester);
    final card = find.byType(TeamNoticeCard);
    expect(card, findsOneWidget);
    expect(find.text('已检查，接口还在补全。', findRichText: true), findsNothing);
    final view = tester.getRect(find.byType(Conversation));
    expect(view.overlaps(tester.getRect(card)), isTrue);

    // 只看後端開發時通知不在清單裡；回到「对话」用鍵盤按小字：恢復全部動態後定位到那則通知。
    await _filter(tester, '后端开发');
    expect(find.byType(TeamNoticeCard), findsNothing);
    await _tab(tester, LeaderTab.chat);
    final focus = Focus.of(tester.element(find.text('收到团队通知：1 条成员进展')));
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(find.byType(TeamNoticeCard), findsOneWidget);
    expect(find.byType(TeamNoticeLine), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('非团队会话没有可显示的内容时照原本的「还没有对话」，团队模式的「对话」写统筹的说明', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    final base = fake.answer!;
    // 紀錄只有標題這類不產生項目的事件。
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/sessions/s_lead/transcript') => {
        ..._transcript(),
        'events': [
          {'kind': 'title', 'text': '整理依赖'},
        ],
      },
      _ => base(method, path),
    };
    await tester.pumpWidget(_screen(fake, desktop: true, team: false));
    await _settle(tester);
    expect(find.textContaining('还没有对话。在下面输入第一条消息'), findsOneWidget);
    expect(find.textContaining('与统筹对话'), findsNothing);
    expect(find.byKey(const ValueKey('leader-tab:chat')), findsNothing);
    await tester.pumpWidget(_screen(fake, screenKey: const ValueKey('team'), desktop: true));
    await _settle(tester);
    expect(find.text('尚未与统筹对话。在下方输入消息后，统筹的回复将显示在这里。'), findsOneWidget);
    expect(find.textContaining('还没有对话。'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('在「团队动态」发给统筹的「/」命令直达 CLI 且送出后停留当前分页，不强行跳回「对话」', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    await tester.pumpWidget(_screen(fake, desktop: true));
    await _settle(tester);
    await _tab(tester, LeaderTab.team);
    expect(find.byType(TeamChatGlanceBar), findsOneWidget);
    final field = find.byType(EditableText).last;
    // 後端回失敗：留在「团队动态」。
    _submitFails = true;
    await tester.tap(field);
    await tester.enterText(field, '/zzz-check');
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(_submits, ['/zzz-check']);
    expect(find.byType(TeamChatGlanceBar), findsOneWidget);
    // 送成功：命令直接送進統籌的 CLI，不經團隊的發送接口，且停留在「团队动态」不強行跳回「对话」。
    _submitFails = false;
    await tester.tap(field);
    await tester.enterText(field, '/zzz-check');
    await _settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(_submits, ['/zzz-check', '/zzz-check']);
    expect(find.byType(TeamChatGlanceBar), findsOneWidget);
    expect(fake.posts.where((post) => post.$1 == '/teams/team_1/messages'), isEmpty);
    await _tab(tester, LeaderTab.chat);
    expect(find.byType(TeamChatGlanceBar), findsNothing);
    expect(find.text('请拆分任务', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('统筹处理团队动态时在「团队动态」按 ⚡ 插入当前回合，送出后停留当前分页，手动切回「对话」可见待插入消息', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    await tester.pumpWidget(_screen(fake, desktop: true, session: _leader(cli: 'busy')));
    await _settle(tester);
    await _tab(tester, LeaderTab.team);
    expect(find.byType(TeamChatGlanceBar), findsOneWidget);
    final field = find.byType(EditableText).last;
    await tester.tap(field);
    await tester.enterText(field, '顺便检查日志');
    await _settle(tester);
    await tester.tap(find.bySemanticsLabel('插入当前回合'));
    await _settle(tester);
    expect(_submits, ['顺便检查日志']);
    expect(fake.posts.where((post) => post.$1 == '/teams/team_1/messages'), isEmpty);
    // 送出後留在「团队动态」不強行跳頁；手動切回「对话」看得到待插入的那一則，共用工作膠囊照常顯示且不標示「团队动态」。
    expect(find.byType(TeamChatGlanceBar), findsOneWidget);
    await _tab(tester, LeaderTab.chat);
    expect(find.byType(TeamChatGlanceBar), findsNothing);
    // 問的那句已經捲出頁頂時，頁頂另停著一份。
    expect(find.text('请拆分任务', findRichText: true), findsWidgets);
    expect(find.text('顺便检查日志', findRichText: true), findsOneWidget);
    expect(find.byType(LivePill), findsOneWidget);
    expect(find.descendant(of: find.byType(LivePill), matching: find.text('团队动态')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('统筹在「对话」那一轮执行命令时，两个分页共用同一个工作胶囊与同一张任务小卡，胶囊在「团队动态」写目前的命令并标示「对话」，点击切回', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    final base = fake.answer!;
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/sessions/s_lead/transcript') => {
        ..._transcript(),
        'events': [
          ...(_transcript()['events']! as List),
          {'kind': 'user', 'uuid': 'u3', 'at': _now - 30000, 'text': '先做登录页'},
          _ownTasks(_now - 29500),
          {'kind': 'tool', 'uuid': 't3', 'at': _now - 29000, 'id': 'ls', 'name': 'Bash', 'summary': 'npm ls'},
        ],
      },
      _ => base(method, path),
    };
    await tester.pumpWidget(_screen(fake, desktop: true, session: _leader(cli: 'busy')));
    await _settle(tester);

    final pillState = tester.state(find.byType(LivePill));
    final dockState = tester.state(find.byType(WorkDock));
    expect(find.byType(LivePill), findsOneWidget);
    expect(find.byType(WorkDock), findsOneWidget);
    // 對話上方的目標列也寫著同一句：兩處各一則，切走再切回來不會多出一則。
    final asked = find.text('先做登录页', findRichText: true);
    expect(asked, findsExactly(2));
    expect(find.descendant(of: find.byType(GoalBar), matching: asked), findsOneWidget);
    expect(find.descendant(of: find.byType(LivePill), matching: find.text('对话')), findsNothing);
    expect(tester.widget<Composer>(find.byType(Composer)).flatTop, isTrue);

    // 切到「团队动态」：同一個工作膠囊與同一張任務小卡保持存在且不重置，膠囊標示「对话」，輸入卡維持平頂。
    await _tab(tester, LeaderTab.team);
    expect(find.byType(TeamChatGlanceBar), findsOneWidget);
    expect(find.byType(LivePill), findsOneWidget);
    expect(find.byType(WorkDock), findsOneWidget);
    expect(identical(tester.state(find.byType(LivePill)), pillState), isTrue);
    expect(identical(tester.state(find.byType(WorkDock)), dockState), isTrue);
    expect(tester.widget<LivePill>(find.byType(LivePill)).elsewhereLabel, '对话');
    expect(find.bySemanticsLabel(RegExp('查看对话中的当前进展')), findsOneWidget);
    expect(find.descendant(of: find.byType(LivePill), matching: find.text('对话')), findsAtLeastNWidgets(1));
    // 膠囊內容固定：另一分頁前面的內容與本分頁相同，不改寫當前執行的命令。
    expect(
      find.descendant(of: find.byType(LivePill), matching: find.textContaining('npm ls', findRichText: true)),
      findsNothing,
    );
    expect(tester.widget<Composer>(find.byType(Composer)).flatTop, isTrue);

    // 點擊膠囊直接切回「对话」，同一實例仍在且不再標示「对话」。
    await tester.tap(find.byType(LivePill));
    await _settle(tester);
    expect(find.byType(TeamNoticeCard), findsNothing);
    expect(asked, findsExactly(2));
    expect(identical(tester.state(find.byType(LivePill)), pillState), isTrue);
    expect(identical(tester.state(find.byType(WorkDock)), dockState), isTrue);
    expect(tester.widget<LivePill>(find.byType(LivePill)).elsewhereLabel, isNull);
    expect(find.descendant(of: find.byType(LivePill), matching: find.text('对话')), findsNothing);
    expect(tester.widget<Composer>(find.byType(Composer)).flatTop, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空分页（「团队动态」尚无记录）在统筹处理「对话」一轮时仍显示共用工作胶囊与任务小卡', (tester) async {
    _size(tester, desktop: false);
    final fake = _api();
    final base = fake.answer!;
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/teams/team_1?slim=1') => {..._detail(), 'tasks': const <Object>[], 'events': const <Object>[]},
      ('GET', '/sessions/s_lead/transcript') => {
        'parser': 1,
        'available': true,
        'agentSessionId': 'a1',
        'start': 0,
        'cursor': 100,
        'size': 100,
        'more': false,
        'events': [
          {'kind': 'user', 'uuid': 'u1', 'at': _now - 10000, 'text': '请先检查依赖'},
          _ownTasks(_now - 9500),
          {'kind': 'tool', 'uuid': 't1', 'at': _now - 9000, 'id': 'ls', 'name': 'Bash', 'summary': 'npm ls'},
        ],
      },
      _ => base(method, path),
    };
    await tester.pumpWidget(_screen(fake, desktop: false, session: _leader(cli: 'busy')));
    await _settle(tester);
    final pillState = tester.state(find.byType(LivePill));
    final dockState = tester.state(find.byType(WorkDock));

    await _tab(tester, LeaderTab.team);
    expect(find.text('暂无团队动态。派工、回报与需要你处理的事项将显示在这里。'), findsOneWidget);
    expect(find.byType(LivePill), findsOneWidget);
    expect(find.byType(WorkDock), findsOneWidget);
    expect(identical(tester.state(find.byType(LivePill)), pillState), isTrue);
    expect(identical(tester.state(find.byType(WorkDock)), dockState), isTrue);
    expect(tester.widget<LivePill>(find.byType(LivePill)).elsewhereLabel, '对话');
    expect(find.bySemanticsLabel(RegExp('查看对话中的当前进展')), findsOneWidget);
    expect(find.descendant(of: find.byType(LivePill), matching: find.text('对话')), findsAtLeastNWidgets(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('搜索结果的目标在另一个分页时先换过去再跳', (tester) async {
    _size(tester, desktop: true);
    await tester.pumpWidget(_screen(_api(), desktop: true, visible: true));
    await _settle(tester);
    expect(find.byType(TeamNoticeCard), findsNothing);
    // 進展通知那一則在「团队动态」。
    SessionRequests.instance.requestJump('s_lead', (at: null, uuid: 'u2', kind: 'prompt'));
    await _settle(tester);
    expect(find.byType(TeamNoticeCard), findsOneWidget);
    expect(SessionRequests.instance.jumpOf('s_lead'), isNull);
    // 你的提問在「对话」。
    SessionRequests.instance.requestJump('s_lead', (at: null, uuid: 'u1', kind: 'prompt'));
    await _settle(tester);
    expect(find.byType(TeamNoticeCard), findsNothing);
    expect(find.text('请拆分任务', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('统筹会话将评价请求（含续段）、团队看守与旧版验证结果均画成通知卡片并按 Markdown 显示原文', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    final base = fake.answer!;
    const reviewPart1 =
        '$teamNoticeHead用户请求评价成员（请求 ID：req_1）。\n'
        '成员「后端开发」（会话 ID：s_be）：\n'
        '- T01 登录接口：已完成；送达 2026-12-04T08:00:00Z；结束 2026-12-04T09:00:00Z；重试 0 次；转派 0 次；最新结论：已完成 **登录接口** 与 `auth.rs` ### 细节 - 补齐测试 - 更新文档\n'
        '成员「前端开发」（会话 ID：s_fe）：';
    const reviewPart2 =
        '$teamNoticeHead用户请求评价成员（请求 ID：req_1）。\n'
        '（续）\n'
        '成员「前端开发」（会话 ID：s_fe）：\n'
        '- T02 登录页面：已完成；送达 2026-12-04T08:10:00Z；结束 2026-12-04T09:20:00Z；重试 0 次；转派 0 次；最新结论：完成 **页面交互**\n'
        '请按成员的近期工作逐一提交，仅供用户查看。命令：\ntap team review --request req_1';
    const watchdogNotice =
        '$teamWatchdogHead\n'
        '以下任务需要关注。请先核对状态，再决定是否人工重送或转派。\n'
        '- 任务 T01：成员已停止，尚未汇报任务结果\n'
        '查看任务：tap team status';
    const legacyVerify =
        '[验证结果] 后端测试 · 失败 · 用时 3 分钟\nerror[E0425]: cannot find value\n日志：/var/lib/tap-code/verify/v1.log';

    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/sessions/s_lead/transcript') => {
        ..._transcript(),
        'events': [
          ...(_transcript()['events']! as List),
          {'kind': 'user', 'uuid': 'u_rev1', 'at': _now - 35000, 'text': reviewPart1},
          {'kind': 'assistant', 'uuid': 'a_rev1', 'at': _now - 34000, 'text': '收到第一部分。'},
          {'kind': 'turn', 'at': _now - 33000, 'ms': 1000},
          {'kind': 'user', 'uuid': 'u_rev2', 'at': _now - 25000, 'text': reviewPart2},
          {'kind': 'assistant', 'uuid': 'a_rev2', 'at': _now - 24000, 'text': '已提交评价。'},
          {'kind': 'turn', 'at': _now - 23000, 'ms': 1000},
          {'kind': 'user', 'uuid': 'u_wd', 'at': _now - 15000, 'text': watchdogNotice},
          {'kind': 'assistant', 'uuid': 'a_wd', 'at': _now - 14000, 'text': '已检查看守任务。'},
          {'kind': 'turn', 'at': _now - 13000, 'ms': 1000},
          {'kind': 'user', 'uuid': 'u_ver', 'at': _now - 8000, 'text': legacyVerify},
          {'kind': 'assistant', 'uuid': 'a_ver', 'at': _now - 7000, 'text': '正在查看失败日志。'},
          {'kind': 'turn', 'at': _now - 6000, 'ms': 1000},
        ],
      },
      _ => base(method, path),
    };

    await tester.pumpWidget(_screen(fake, desktop: true, visible: true));
    await _settle(tester);

    // 「对话」分頁只保留使用者的提問，四則自動通知全部歸入「团队动态」。
    expect(find.byType(TeamNoticeCard), findsNothing);
    await _tab(tester, LeaderTab.team);
    await _notices(tester);

    Finder cardWithTitle(String t) => find.byWidgetPredicate((w) => w is TeamNoticeCard && w.title == t);
    expect(cardWithTitle('团队看守'), findsOneWidget);
    expect(cardWithTitle('验证结果'), findsOneWidget);
    // 看守通知自動補齊 T01 對應的成員名稱與任務標題。
    expect(find.bySemanticsLabel(RegExp('^后端开发 T01 .+，需要关注 · 成员已停止，尚未汇报任务结果')), findsOneWidget);

    // 捲動定位至「评价请求（续）」與「评价请求」第一段卡片，確認空殼前端開發標題不產生「0 项任务」列，且展開原文按 Markdown 渲染。
    SessionRequests.instance.requestJump('s_lead', (at: null, uuid: 'u_rev2', kind: 'prompt'));
    await _settle(tester);
    expect(cardWithTitle('评价请求（续）'), findsOneWidget);

    SessionRequests.instance.requestJump('s_lead', (at: null, uuid: 'u_rev1', kind: 'prompt'));
    await _settle(tester);
    final reviewCard = cardWithTitle('评价请求');
    expect(reviewCard, findsOneWidget);
    expect(find.textContaining('0 项任务', findRichText: true), findsNothing);
    await tester.ensureVisible(reviewCard);
    await _settle(tester);
    await tester.tap(find.descendant(of: reviewCard, matching: find.bySemanticsLabel('展开原文')));
    await _settle(tester);
    expect(find.descendant(of: reviewCard, matching: find.textContaining('### 细节', findRichText: true)), findsNothing);
    expect(
      find.descendant(of: reviewCard, matching: find.textContaining('**登录接口**', findRichText: true)),
      findsNothing,
    );
    expect(find.descendant(of: reviewCard, matching: find.textContaining('细节', findRichText: true)), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('通知事件带 markdown 新格式时透传给卡片，点击原文相对路径按对应成员会话解析独立工作树档案', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    final base = fake.answer!;
    final locatedPaths = <String>[];

    const worktreeNotice =
        '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n'
        '1. 「后端开发」完成了任务 T01「补全 teams 接口」的一轮工作。结论：\n'
        '   已修改 `server/src/teams/notice.rs` 并补齐测试。\n'
        '   验收通过：tap team report --task T01 --status done\n'
        '接下来：\n- 检查结果';

    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/teams/team_1?slim=1') => {
        ..._detail(),
        'events': [
          ...(_detail()['events']! as List),
          _ev(
            12,
            'system',
            {
              'text': '已通知统筹：「后端开发」完成了 T01 的一轮工作',
              'notice': true,
              'withMessage': false,
              'markdown': true,
              'deliveredAt': _now - 10000,
              'entries': [
                {'sessionId': 's_be', 'member': '后端开发', 'taskId': 'task_1', 'taskCode': 'T01', 'kind': 'turn'},
              ],
            },
            sid: 's_lead',
            at: _now - 10000,
          ),
          // 直接驗證送達收據（不帶 notice: true，帶 directVerification: true）不在對話時間線或成員卡片重複顯示。
          _ev(
            13,
            'system',
            {
              'markdown': true,
              'directVerification': true,
              'jobId': 'job_v1',
              'deliveredAt': _now - 5000,
              'text': '[验证结果] 重复收据文字不应出现在时间线 · 失败 · 用时 1 分钟',
              'entries': [
                {'kind': 'verify', 'detail': '重复收据文字不应出现在时间线 · 失败 · 用时 1 分钟'},
              ],
            },
            sid: 's_lead',
            at: _now - 5000,
          ),
        ],
      },
      ('GET', '/sessions/s_lead/transcript') => {
        ..._transcript(),
        'events': [
          ...(_transcript()['events']! as List),
          {'kind': 'user', 'uuid': 'u_wt', 'at': _now - 9500, 'text': worktreeNotice},
          {'kind': 'assistant', 'uuid': 'a_wt', 'at': _now - 9000, 'text': '正在检查改动文件。'},
          {'kind': 'turn', 'at': _now - 8500, 'ms': 500},
        ],
      },
      ('POST', '/sessions/s_be/locate') => () {
        locatedPaths.add(path);
        return {'path': '/tmp/worktree-be/server/src/teams/notice.rs'};
      }(),
      ('POST', '/sessions/s_lead/locate') => () {
        locatedPaths.add(path);
        return {'path': '/tmp/main/server/src/teams/notice.rs'};
      }(),
      ('POST', '/sessions/s_lead/preview') => {'url': '/preview/nonce/notice.rs', 'mime': 'text/plain', 'size': 12},
      _ => base(method, path),
    };

    await tester.pumpWidget(_screen(fake, desktop: true, visible: true));
    await _settle(tester);
    await _tab(tester, LeaderTab.team);
    await _notices(tester);

    // 「团队动态」的「团队通知」只有卡片，一屏畫得下好幾張：照原文挑出最新那則通知的卡片，不靠建出來的先後。
    final latestFinder = find.byWidgetPredicate((w) => w is TeamNoticeCard && w.text.contains('补全 teams 接口'));
    expect(latestFinder, findsOneWidget);
    expect(tester.widget<TeamNoticeCard>(latestFinder).markdown, isTrue);

    final expandBtn = find.descendant(of: latestFinder, matching: find.bySemanticsLabel('展开原文'));
    await tester.ensureVisible(expandBtn);
    await _settle(tester);
    await tester.tap(expandBtn);
    await _settle(tester);

    // 觸發展開原文 MarkdownView 的 onFile 回呼，確認相對路徑向成員 s_be 而非統籌 s_lead 定位獨立工作樹路徑。
    final mdWidget = tester.widget<MarkdownView>(
      find.descendant(of: latestFinder, matching: find.byType(MarkdownView)),
    );
    mdWidget.onFile!('server/src/teams/notice.rs');
    await _settle(tester);

    expect(locatedPaths, ['/sessions/s_be/locate']);
    expect(fake.posts.where((p) => p.$1 == '/sessions/s_be/locate').single.$2, {'path': 'server/src/teams/notice.rs'});
    expect(find.text('notice.rs', findRichText: true), findsWidgets);
    expect(find.textContaining('/tmp/worktree-be/server/src/teams', findRichText: true), findsWidgets);
    // 確認 seq 13 的 directVerification 系統收據未在時間線重複畫出。
    expect(find.textContaining('重复收据文字不应出现在时间线', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  // ── 統籌對話頁的團隊工作膠囊 ──

  /// 整合中的批次 B2，同一份快照的驗證：後端測試已通過，整套測試在跑，網頁版排隊（「整合验证 1/3」）。
  _Api pillApi({bool batch = true}) {
    final fake = _api();
    final base = fake.answer!;
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/teams/team_1/verify') => {
        'verify': [
          for (final name in ['后端测试', 'Flutter 整套测试', 'Flutter 网页版']) {'name': name, 'command': 'true', 'group': 'g'},
        ],
        'jobs': [
          {'jobId': 'v1', 'name': '后端测试', 'status': 'passed', 'commit': 'c1', 'queuedAt': _now - 50000},
          {'jobId': 'v2', 'name': 'Flutter 整套测试', 'status': 'running', 'commit': 'c1', 'queuedAt': _now - 50000},
          {'jobId': 'v3', 'name': 'Flutter 网页版', 'status': 'queued', 'commit': 'c1', 'queuedAt': _now - 50000},
        ],
      },
      ('GET', final p) when batch && p.startsWith('/teams/team_1') && !p.startsWith('/teams/team_1/') => {
        ...(base(method, path)! as Map<String, Object?>),
        'stats': {'totalTasks': 1, 'doneTasks': 0, 'runningMembers': 1, 'verifyRunning': 1, 'verifyQueued': 1},
        'batches': [
          {
            'id': 'B2',
            'teamId': 'team_1',
            'title': '登录页与设置页',
            'status': 'integrating',
            'startedAt': _now - 900000,
            'updatedAt': _now - 60000,
          },
        ],
      },
      _ => base(method, path),
    };
    return fake;
  }

  testWidgets('统筹停下、团队有活动时，工作胶囊的位置是团队工作胶囊；没有批次时写成员工作中', (tester) async {
    _size(tester, desktop: true);
    final fake = pillApi(batch: false);
    await tester.pumpWidget(_screen(fake, desktop: true));
    await _settle(tester);
    // 後端開發在工作；前端開發在等你批准（狀態列另有「待处理」，膠囊不重複提）。
    final pill = find.byType(TeamPill);
    expect(pill, findsOneWidget);
    expect(find.descendant(of: pill, matching: find.text('1 位成员工作中')), findsOneWidget);
    // 舊伺服器沒有面板：讀屏照實際去向念（沒有整合中的批次、沒有驗證在跑時打開任務）。
    expect(find.bySemanticsLabel('团队工作：1 位成员工作中，打开团队的任务'), findsOneWidget);
    expect(find.byType(LivePill), findsNothing);
    // 沒有整合中的批次：不讀驗證清單。
    expect(fake.requests.where((r) => r.$2 == '/teams/team_1/verify'), isEmpty);
    // 點了打開右側欄「团队」的任務。
    await tester.tap(pill);
    await _settle(tester);
    expect(tester.widget<TeamInspector>(find.byType(TeamInspector)).tab, TeamInspectorTab.tasks);
    expect(tester.takeException(), isNull);
  });

  testWidgets('有整合中的批次时读一次验证清单，写「整合验证 1/3」；点击打开面板的概览', (tester) async {
    _size(tester, desktop: true);
    final fake = pillApi();
    final base = fake.answer!;
    fake.answer = (method, path) =>
        method == 'GET' && path.startsWith('/teams/team_1/dashboard') ? sampleDashboardJson() : base(method, path);
    await tester.pumpWidget(
      _screen(
        fake,
        desktop: true,
        visible: true,
        capabilities: const {'teamLeaderControl': true, 'teamDashboard': true},
      ),
    );
    await _settle(tester);
    expect(fake.requests.where((r) => r.$2 == '/teams/team_1/verify'), hasLength(1));
    final pill = find.byType(TeamPill);
    expect(find.descendant(of: pill, matching: find.text('B2 登录页与设置页')), findsOneWidget);
    expect(find.descendant(of: pill, matching: find.text('整合验证 1/3')), findsOneWidget);
    expect(find.bySemanticsLabel('团队工作：B2 登录页与设置页 · 整合验证 1/3，打开面板概览'), findsOneWidget);
    // 先在面板換到「质量」再回到「对话」：點膠囊要切回概览（面板預設就是概览，不先換證明不了有切換）。
    await _tab(tester, LeaderTab.dashboard);
    await tester.tap(find.descendant(of: find.byType(TeamDashboardView), matching: find.text('质量')).first);
    await _settle(tester);
    final view = tester.widget<TeamDashboardView>(find.byType(TeamDashboardView));
    expect(view.controller.tab, DashboardTab.quality);
    await _tab(tester, LeaderTab.chat);
    await tester.tap(pill);
    await _settle(tester);
    expect(find.byType(TeamDashboardView), findsOneWidget);
    expect(view.controller.tab, DashboardTab.overview);
    expect(find.text('任务完成'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有面板时，有整合中的批次点胶囊打开团队的验证', (tester) async {
    _size(tester, desktop: true);
    await tester.pumpWidget(_screen(pillApi(), desktop: true));
    await _settle(tester);
    expect(find.bySemanticsLabel('团队工作：B2 登录页与设置页 · 整合验证 1/3，打开团队的验证'), findsOneWidget);
    await tester.tap(find.byType(TeamPill));
    await _settle(tester);
    expect(tester.widget<TeamInspector>(find.byType(TeamInspector)).tab, TeamInspectorTab.verify);
    expect(find.byType(TeamDashboardView), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final (what, cli, status) in [
    ('统筹在等你批准或回答', 'waiting', 'running'),
    ('统筹在等子代理回来', 'background', 'running'),
    ('会话已结束', 'idle', 'exited'),
  ]) {
    testWidgets('$what时不显示团队工作胶囊', (tester) async {
      _size(tester, desktop: true);
      if (status != 'running') streamStatus = status;
      await tester.pumpWidget(
        _screen(
          pillApi(batch: false),
          desktop: true,
          session: _leader(cli: cli, status: status),
        ),
      );
      await _settle(tester);
      expect(find.byType(TeamPill), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('统筹正在压缩上下文时不显示团队工作胶囊，显示压缩中的工作胶囊', (tester) async {
    _size(tester, desktop: true);
    final sockets = <_FakeStreamSocket>[];
    SessionStream.debugConnect = (url, timeout) async {
      final socket = _FakeStreamSocket(mine: streamMine, status: streamStatus);
      sockets.add(socket);
      return socket;
    };
    await tester.pumpWidget(_screen(pillApi(batch: false), desktop: true));
    await _settle(tester);
    expect(find.byType(TeamPill), findsOneWidget);
    expect(sockets, isNotEmpty);
    // 終端畫面最下面出現 Claude Code 的壓縮提示（壓縮判斷只看畫面最後 14 行）。
    for (final socket in sockets) {
      socket.output('${'\r\n' * 22}✻ Compacting conversation… (12s)');
    }
    await _settle(tester);
    expect(find.byType(TeamPill), findsNothing);
    // 統籌最後一輪在「团队动态」：壓縮中的工作膠囊畫在那一頁，兩頁都沒有團隊工作膠囊。
    await _tab(tester, LeaderTab.team);
    expect(find.byType(LivePill), findsOneWidget);
    expect(find.byType(TeamPill), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('键盘聚焦团队工作胶囊后按 Enter 也会打开面板', (tester) async {
    _size(tester, desktop: true);
    final fake = pillApi();
    final base = fake.answer!;
    fake.answer = (method, path) =>
        method == 'GET' && path.startsWith('/teams/team_1/dashboard') ? sampleDashboardJson() : base(method, path);
    await tester.pumpWidget(
      _screen(
        fake,
        desktop: true,
        visible: true,
        capabilities: const {'teamLeaderControl': true, 'teamDashboard': true},
      ),
    );
    await _settle(tester);
    final focus = Focus.of(tester.element(find.byKey(const ValueKey('team-pill'))));
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(find.byType(TeamDashboardView), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('统筹工作中仍是原本的工作中胶囊；成员与一般会话页不显示团队工作胶囊', (tester) async {
    _size(tester, desktop: true);
    await tester.pumpWidget(_screen(pillApi(), desktop: true, session: _leader(cli: 'busy')));
    await _settle(tester);
    expect(find.byType(TeamPill), findsNothing);
    // 統籌正在處理的那一輪在「团队动态」：換過去看得到工作中的膠囊。
    await _tab(tester, LeaderTab.team);
    expect(find.byType(LivePill), findsOneWidget);
    expect(find.byType(TeamPill), findsNothing);

    // 不是統籌頁（成員的會話、一般會話）：沒有 TeamLead，不顯示。
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(_screen(pillApi(), desktop: true, team: false));
    await _settle(tester);
    expect(find.byType(TeamPill), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('统筹收到「团队前言＋只送图片」归「对话」分页并画成用户图片消息加附带说明，无图纯前言仍画说明卡', (tester) async {
    _size(tester, desktop: true);
    final api = _api();
    final base = api.answer!;
    api.answer = (method, path) => method == 'GET' && path.startsWith('/sessions/s_lead/transcript')
        ? {
            'available': true,
            'agentSessionId': 'c_lead',
            'start': 0,
            'cursor': 3,
            'size': 3,
            'events': [
              {'kind': 'user', 'uuid': 'u0', 'at': 1000, 'text': '$teamBriefingHead拆分的前置说明'},
              {'kind': 'user', 'uuid': 'u1', 'at': 2000, 'text': '$teamBriefingHead团队背景\n\n$teamUserLine', 'images': 1},
              {'kind': 'assistant', 'uuid': 'a1', 'at': 3000, 'text': '收到图片，开始处理。'},
            ],
          }
        : base(method, path);
    await tester.pumpWidget(_screen(api, desktop: true));
    await _settle(tester);

    // 帶圖片的前言歸「对话」分頁：呈現附在圖片下方的折疊說明（非「团队发送」獨立說明卡），且有統籌回覆。
    expect(find.text('收到图片，开始处理。', findRichText: true), findsOneWidget);
    final notes = tester.widgetList<TeamPrefaceNote>(find.byType(TeamPrefaceNote)).toList();
    expect(notes.any((n) => n.source == '团队随你的消息发送'), isTrue);
    // 無圖純前言仍以獨立說明卡呈現（「团队发送」）。
    expect(notes.any((n) => n.source == '团队发送'), isTrue);
    expect(find.byType(TeamNoticeCard), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('S13：SessionScreen 流程分頁整合（Offstage/ExcludeFocus、手機保留輸入卡、送出停留提示、重開還原與未讀不清零）', (tester) async {
    _size(tester, desktop: false);
    final prefs = Prefs.memory()..useWorkspace('ws-flow-int');
    final fake = _api();
    final base = fake.answer!;
    var newer = <Map<String, Object?>>[];
    fake.answer = (method, path) {
      if (method == 'GET' && path.startsWith('/teams/team_1/flow')) {
        return {
          'schema': 1,
          'teamId': 'team_1',
          'revision': 9,
          'lastSeq': 9,
          'asOf': _now,
          'digest': 'sha256:s13',
          'complete': true,
          'gaps': [],
          'capabilities': {
            'requirements': true,
            'batches': true,
            'executionEvidence': true,
            'reviewVerdicts': true,
            'reworkChain': true,
            'retryAttempts': true,
            'stages': 'derived',
            'verifyMatch': 'integratingWindow',
            'explicitDependencies': false,
            'sharedWaits': false,
            'deliveryRecords': false,
            'decisions': 'locate',
          },
          'access': {'scope': 'team', 'hiddenCount': 0},
          'summary': {
            'openRequirements': 1,
            'executingMembers': 1,
            'queuedMembers': 0,
            'userPending': {'items': 0, 'targets': 0, 'unknownTargets': 0},
            'failures': 0,
            'attentionRequirements': 0,
            'unownedTasks': 0,
          },
          'members': [],
          'requirements': [
            {
              'id': 'R1',
              'title': '流程整合测试',
              'status': 'open',
              'attention': 'running',
              'rank': [3, 1, 'R1'],
              'stages': {
                'plan': {'state': 'notRecorded', 'nodes': []},
                'develop': {'state': 'notRecorded', 'nodes': []},
                'review': {'state': 'notRecorded', 'nodes': []},
                'verify': {'state': 'notStarted', 'nodes': []},
                'deliver': {'state': 'notStarted', 'nodes': []},
                'other': {'state': 'running', 'nodes': []},
              },
              'counts': {'tasks': 1, 'open': 1, 'done': 0, 'cancelled': 0, 'reworks': 0},
              'nodes': [],
              'waitIds': [],
            },
          ],
          'ended': {'count': 0, 'limit': 20, 'requirements': []},
          'unowned': {'count': 0, 'nodes': []},
          'dependencies': [],
          'waits': [],
          'deliveries': [],
        };
      }
      if (method == 'GET' && path.startsWith('/teams/team_1') && path.contains('afterSeq')) {
        return {..._detail(), 'events': newer};
      }
      if (method == 'POST' && path == '/teams/team_1/messages') {
        return {'queued': false, 'targetName': '统筹'};
      }
      return base(method, path);
    };

    const caps = {'teamLeaderControl': true, 'teamFlow': 1};
    await tester.pumpWidget(_screen(fake, desktop: false, visible: true, capabilities: caps, prefs: prefs));
    await _settle(tester);

    // 切到「流程」：流程掛起可見、對話 Offstage 且 ExcludeFocus、手機仍保留輸入卡。
    await _tab(tester, LeaderTab.flow);
    expect(find.byType(TeamFlowView), findsOneWidget);
    expect(find.text('流程整合测试'), findsOneWidget);
    expect(find.byType(Composer), findsOneWidget);

    final flowOffstage = tester.widget<Offstage>(
      find
          .ancestor(
            of: find.byType(TeamFlowView, skipOffstage: false),
            matching: find.byType(Offstage, skipOffstage: false),
          )
          .first,
    );
    final flowExclude = tester.widget<ExcludeFocus>(
      find
          .ancestor(
            of: find.byType(TeamFlowView, skipOffstage: false),
            matching: find.byType(ExcludeFocus, skipOffstage: false),
          )
          .first,
    );
    expect(flowOffstage.offstage, isFalse);
    expect(flowExclude.excluding, isFalse);

    final convOffstage = tester.widget<Offstage>(
      find
          .ancestor(
            of: find.byType(Conversation, skipOffstage: false),
            matching: find.byType(Offstage, skipOffstage: false),
          )
          .first,
    );
    final convExclude = tester.widget<ExcludeFocus>(
      find
          .ancestor(
            of: find.byType(Conversation, skipOffstage: false),
            matching: find.byType(ExcludeFocus, skipOffstage: false),
          )
          .first,
    );
    expect(convOffstage.offstage, isTrue);
    expect(convExclude.excluding, isTrue);

    // 停留在「流程」時，新的團隊事件進來後「团队动态」出現未讀角標且不清零；從「流程」送出給統籌後停留並彈提示。
    newer = [
      _ev(21, 'task_done', {'text': '接口已补全'}, sid: 's_be', task: 'task_1', at: _now - 1000),
    ];
    await tester.enterText(find.byType(EditableText).last, '请更新流程进展');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await _settle(tester);
    expect(fake.posts.any((p) => p.$1 == '/teams/team_1/messages'), isTrue);
    expect(find.text('已发送给统筹'), findsOneWidget);
    expect(find.text('查看对话 ›'), findsOneWidget);
    expect(find.byKey(const ValueKey('team-lead-unread')), findsOneWidget);
    expect(find.bySemanticsLabel('团队动态，1 条未读'), findsOneWidget);
    expect(
      tester
          .widget<Offstage>(
            find
                .ancestor(
                  of: find.byType(TeamFlowView, skipOffstage: false),
                  matching: find.byType(Offstage, skipOffstage: false),
                )
                .first,
          )
          .offstage,
      isFalse,
    );

    // 點擊提示的「查看对话 ›」切回「对话」，確認 TeamFlowView 轉為 Offstage 與 ExcludeFocus。
    await tester.tap(find.text('查看对话 ›'));
    await _settle(tester);
    expect(
      tester
          .widget<Offstage>(
            find
                .ancestor(
                  of: find.byType(TeamFlowView, skipOffstage: false),
                  matching: find.byType(Offstage, skipOffstage: false),
                )
                .first,
          )
          .offstage,
      isTrue,
    );
    expect(
      tester
          .widget<ExcludeFocus>(
            find
                .ancestor(
                  of: find.byType(TeamFlowView, skipOffstage: false),
                  matching: find.byType(ExcludeFocus, skipOffstage: false),
                )
                .first,
          )
          .excluding,
      isTrue,
    );

    // 等待提示收起後切回「流程」寫入偏好，經 SessionScreen 重建後自動還原至「流程」分頁。
    await tester.pump(const Duration(seconds: 4));
    await _tab(tester, LeaderTab.flow);
    expect(prefs.teamLeaderTab('team_1'), 'flow');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(
      _screen(
        fake,
        screenKey: const ValueKey('reopen'),
        desktop: false,
        visible: true,
        capabilities: caps,
        prefs: prefs,
      ),
    );
    await _settle(tester);
    expect(find.byType(TeamFlowView), findsOneWidget);
    expect(
      tester
          .widget<Offstage>(
            find
                .ancestor(
                  of: find.byType(TeamFlowView, skipOffstage: false),
                  matching: find.byType(Offstage, skipOffstage: false),
                )
                .first,
          )
          .offstage,
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('R1：先打开「面板」并展开需求，再首次打开「流程」后切回「面板」，面板元件不重建且展开状态保留', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    final base = fake.answer!;
    fake.answer = (method, path) {
      if (method == 'GET' && path.startsWith('/teams/team_1/dashboard')) return sampleDashboardJson();
      if (method == 'GET' && path.startsWith('/teams/team_1/flow')) {
        return {
          'schema': 1,
          'teamId': 'team_1',
          'revision': 1,
          'asOf': _now,
          'stages': 'derived',
          'access': {'scope': 'team', 'hiddenCount': 0},
          'summary': {
            'openRequirements': 0,
            'executingMembers': 0,
            'queuedMembers': 0,
            'userPending': {'items': 0, 'targets': 0, 'unknownTargets': 0},
            'failures': 0,
            'attentionRequirements': 0,
            'unownedTasks': 0,
          },
          'requirements': const <Object>[],
          'waits': const <Object>[],
          'ended': {'count': 0, 'requirements': const <Object>[]},
          'unowned': const <Object>[],
          'gaps': const <Object>[],
        };
      }
      return base(method, path);
    };
    const caps = {'teamLeaderControl': true, 'teamDashboard': true, 'teamFlow': true};
    await tester.pumpWidget(_screen(fake, desktop: true, visible: true, capabilities: caps));
    await _settle(tester);

    // 1. 先打開「面板」並記錄元件 State 實例與展開一項需求（R3）。
    await _tab(tester, LeaderTab.dashboard);
    expect(find.byType(TeamDashboardView), findsOneWidget);
    final dashStateBefore = tester.state(find.byType(TeamDashboardView));
    final dashGetsBefore = fake.requests.where((r) => r.$2.startsWith('/teams/team_1/dashboard')).length;
    final reqRow = find.byKey(const ValueKey('dashboard-progress:R:R3'));
    await tester.ensureVisible(reqRow);
    await tester.tap(reqRow);
    await _settle(tester);
    expect(find.byKey(const ValueKey('dashboard-req-detail:R3')), findsOneWidget);

    // 2. 第一次打開「流程」分頁（插入 leader-pane-flow）。
    await _tab(tester, LeaderTab.flow);
    expect(find.byType(TeamFlowView), findsOneWidget);
    expect(find.byKey(const ValueKey('leader-pane-flow')), findsOneWidget);
    expect(find.byKey(const ValueKey('leader-pane-dashboard')), findsOneWidget);

    // 3. 切回「面板」：必須是同一個 State 實例、沒有重建也沒有重複讀取、剛才展開的需求仍保持展開。
    await _tab(tester, LeaderTab.dashboard);
    final dashStateAfter = tester.state(find.byType(TeamDashboardView));
    expect(identical(dashStateAfter, dashStateBefore), isTrue);
    expect(fake.requests.where((r) => r.$2.startsWith('/teams/team_1/dashboard')).length, dashGetsBefore);
    expect(find.byKey(const ValueKey('dashboard-req-detail:R3')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final desktop in [true, false]) {
    for (final brightness in lightOnly) {
      final name = 'team_pill_${desktop ? 'desktop' : 'phone'}_${brightness.name}';
      testWidgets('截图：团队工作胶囊（$name）', (tester) async {
        if (desktop) {
          _size(tester, desktop: true);
        } else {
          tester.view.physicalSize = const Size(390, 844);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
        }
        await tester.pumpWidget(_screen(pillApi(), desktop: desktop, brightness: brightness));
        await _settle(tester);
        expect(find.byType(TeamPill), findsOneWidget);
        expect(tester.takeException(), isNull);
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/$name.png'));
      });
    }
  }

  for (final brightness in Brightness.values) {
    testWidgets('截图：团队模式（mobile-${brightness.name}）', (tester) async {
      _size(tester, desktop: false);
      await tester.pumpWidget(_screen(_api(), brightness: brightness));
      await _settle(tester);
      expect(find.text('请拆分任务', findRichText: true), findsOneWidget);
      expect(find.byType(TeamNoticeCard), findsNothing);
      await _tab(tester, LeaderTab.team);
      expect(find.byType(TeamChatGlanceBar), findsOneWidget);
      await _notices(tester);
      expect(find.byType(TeamNoticeCard), findsOneWidget);
      expect(tester.takeException(), isNull);
      if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('$dir/team-session-mobile-${brightness.name}.png'),
        );
      }
    });
  }

  testWidgets('团队动态只有一份清单：概况列、筛选与跳转；跳转的目标被筛选藏起时先恢复全部，筛选不跨会话记住', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    await tester.pumpWidget(_screen(fake, desktop: true, visible: true));
    await _settle(tester);
    await _tab(tester, LeaderTab.team);
    final dispatched = find.descendant(
      of: find.byType(TeamChatMessageView),
      matching: find.textContaining('补全 teams 接口', findRichText: true),
    );
    expect(dispatched, findsOneWidget);
    expect(find.byType(TeamChatWaitingView), findsOneWidget);

    // 1. 概況列：只看等你處理的，再點一次還原。
    await tester.tap(find.text('1 项等你处理'));
    await _settle(tester);
    expect(dispatched, findsNothing);
    expect(find.byType(TeamChatWaitingView), findsOneWidget);
    await tester.tap(find.text('1 项等你处理'));
    await _settle(tester);
    expect(dispatched, findsOneWidget);

    // 2. 只看團隊通知：沒有成員的往來；換到「对话」再回來時照舊。
    await _notices(tester);
    expect(find.byType(TeamNoticeCard), findsOneWidget);
    expect(find.byType(TeamChatMessageView), findsNothing);
    await _tab(tester, LeaderTab.chat);
    await _tab(tester, LeaderTab.team);
    expect(find.byType(TeamChatMessageView), findsNothing);

    // 3. 點通知裡的成員進度：派工被篩選藏起，先恢復全部再定位。
    await tester.tap(find.bySemanticsLabel('后端开发 T01 补全 teams 接口，完成一轮工作'));
    await _settle(tester);
    expect(dispatched, findsOneWidget);
    expect(find.text('筛选'), findsOneWidget);

    // 4. 只看一位成員時經搜尋跳到通知：恢復全部，收著的那則通知展開。
    await _filter(tester, '前端开发');
    expect(dispatched, findsNothing);
    SessionRequests.instance.requestJump('s_lead', (at: null, uuid: 'u2', kind: 'prompt'));
    await _settle(tester);
    expect(find.byType(TeamNoticeCard), findsOneWidget);
    expect(dispatched, findsOneWidget);

    // 5. 重新打開團隊頁：篩選不保留。
    await _filter(tester, '前端开发');
    await tester.pumpWidget(_screen(fake, screenKey: const ValueKey('reopen-team'), desktop: true, visible: true));
    await _settle(tester);
    await _tab(tester, LeaderTab.team);
    expect(find.text('筛选'), findsOneWidget);
    expect(dispatched, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('統籌長紀錄首頁 more=true 時，團隊動態照常顯示；篩選來回、流程定位與狀態列待處理跳轉皆不空白', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    final base = fake.answer!;
    // 模擬正式環境長紀錄：首頁 24 輪且 more=true，成員卡片時間早於首頁第一輪；即使往前讀仍保持 more=true。
    final longEvents = <Map<String, Object?>>[
      for (var i = 0; i < 24; i++) ...[
        {
          'kind': 'user',
          'uuid': 'long_u_$i',
          'at': _now - (24 - i) * 1000,
          'text': '第 ${i + 1} 轮讨论：确认当前进度',
          'origin': {'source': 'user'},
        },
        {'kind': 'assistant', 'uuid': 'long_a_$i', 'at': _now - (24 - i) * 1000 + 300, 'text': '第 ${i + 1} 轮统筹回复。'},
      ],
      {
        'kind': 'user',
        'uuid': 'long_notice',
        'at': _now - 500,
        'text': '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不代表用户发话）：\n\n1. 「后端开发」完成了任务 T01（补全 teams 接口）。',
        'origin': {'source': 'tapcode', 'kind': 'notice'},
      },
      {'kind': 'assistant', 'uuid': 'long_notice_a', 'at': _now - 200, 'text': '已收到 T01 进展。'},
    ];
    final flowSnapshot = <String, dynamic>{
      'schema': 1,
      'teamId': 'team_1',
      'revision': 10,
      'lastSeq': 10,
      'asOf': _now,
      'digest': 'sha256:m1',
      'complete': true,
      'gaps': const <Object>[],
      'capabilities': {
        'requirements': true,
        'batches': true,
        'executionEvidence': true,
        'reviewVerdicts': true,
        'reworkChain': true,
        'retryAttempts': true,
        'stages': 'derived',
        'verifyMatch': 'integratingWindow',
        'explicitDependencies': false,
        'sharedWaits': false,
        'deliveryRecords': false,
        'decisions': 'locate',
      },
      'access': {'scope': 'team', 'hiddenCount': 0},
      'summary': {
        'openRequirements': 1,
        'executingMembers': 1,
        'queuedMembers': 0,
        'userPending': {'items': 1, 'targets': 1, 'unknownTargets': 0},
        'failures': 0,
        'attentionRequirements': 1,
        'unownedTasks': 0,
      },
      'requirements': [
        {
          'id': 'R1',
          'title': '后端接口重构',
          'status': 'open',
          'rank': [0, 1, 'R1'],
          'stages': {
            'plan': {'state': 'notRecorded', 'nodes': const <Object>[]},
            'develop': {'state': 'notRecorded', 'nodes': const <Object>[]},
            'review': {'state': 'notApplicable', 'nodes': const <Object>[]},
            'verify': {'state': 'notStarted', 'nodes': const <Object>[]},
            'deliver': {'state': 'notStarted', 'nodes': const <Object>[]},
            'other': {
              'state': 'waiting',
              'nodes': const ['task:T01'],
            },
          },
          'nodes': [
            {
              'id': 'task:T01',
              'kind': 'task',
              'taskId': 'task_1',
              'taskCode': 'T01',
              'title': '补全 teams 接口',
              'state': 'waiting',
              'owner': {'memberId': 's_be', 'name': '后端开发', 'agent': 'claude'},
            },
          ],
        },
      ],
      'waits': [
        {
          'id': 'watchdog:inc_m1',
          'kind': 'watchdog',
          'source': {'sessionId': 's_be', 'incidentId': 'inc_m1', 'nodeId': 'task:T01', 'seq': 5},
          'reason': '持续无进展',
          'since': _now - 10000,
          'userPending': true,
          'targets': [
            {'id': 'R1', 'title': '后端接口重构'},
          ],
          'targetsKnown': true,
          'action': {'kind': 'locate', 'sessionId': 's_be', 'seq': 5},
          'state': 'open',
        },
      ],
      'ended': {'count': 0, 'limit': 20, 'requirements': const <Object>[]},
      'unowned': {'count': 0, 'nodes': const <Object>[]},
      'dependencies': const <Object>[],
      'deliveries': const <Object>[],
    };

    final m1Detail = {
      ..._detail(),
      'stats': {
        'totalTasks': 1,
        'doneTasks': 0,
        'runningMembers': 1,
        'waitingApprovals': 0,
        'blockedTasks': 0,
        'attentionTasks': 1,
      },
      'members': [
        _member('s_lead', '统筹', role: 'leader', live: 'idle', order: 0),
        _member('s_be', '后端开发', live: 'running', taskId: 'task_1'),
      ],
      'tasks': [
        {
          'id': 'task_1',
          'teamId': 'team_1',
          'code': 'T01',
          'title': '补全 teams 接口',
          'assigneeSessionId': 's_be',
          'status': 'running',
          'createdAt': _now - 95000,
          'updatedAt': _now - 95000,
          'deliveredAt': _now - 94000,
          'attention': {
            'id': 'inc_m1',
            'kind': 'noProgress',
            'since': _now - 60000,
            'summary': '持续无进展',
            'actions': const ['remind'],
          },
        },
      ],
      'events': [
        _ev(1, 'user_msg', {'text': '请拆分任务', 'targetSessionId': 's_lead', 'targetName': '统筹'}, sid: 's_lead'),
        _ev(
          5,
          'dispatch',
          {
            'text': '已将任务 T01 分派给「后端开发」：补全 teams 接口',
            'assignments': [
              {'code': 'T01', 'title': '补全 teams 接口', 'sessionId': 's_be', 'memberName': '后端开发'},
            ],
          },
          sid: 's_lead',
          task: 'task_1',
        ),
        _ev(6, 'reply', {'text': '开始补全接口，先读路由。', 'key': 'b1'}, sid: 's_be', task: 'task_1'),
      ],
    };

    var beforeReads = 0;
    fake.answer = (method, path) {
      if (method == 'GET' && path == '/sessions/s_lead/transcript') {
        return {
          'parser': 1,
          'available': true,
          'agentSessionId': 'a1',
          'start': 100,
          'cursor': 200,
          'size': 200,
          'events': longEvents,
          'more': true,
        };
      }
      if (method == 'GET' && path.startsWith('/sessions/s_lead/transcript/prompts')) {
        return {'agentSessionId': 'a1', 'prompts': const <Object>[]};
      }
      if (method == 'GET' && path.startsWith('/sessions/s_lead/transcript?before=')) {
        beforeReads++;
        final nextStart = beforeReads < 5 ? 100 - beforeReads * 10 : 50;
        return {
          'parser': 1,
          'available': true,
          'agentSessionId': 'a1',
          'start': nextStart,
          'cursor': nextStart + 10,
          'size': 200,
          'events': const <Object>[],
          'more': true,
        };
      }
      if (method == 'GET' && path.startsWith('/teams/team_1/flow')) {
        return flowSnapshot;
      }
      if (method == 'GET' && path.startsWith('/teams/team_1') && !path.contains('afterSeq')) {
        return m1Detail;
      }
      if (method == 'GET' && path.startsWith('/teams/team_1')) {
        return {...m1Detail, 'events': const <Object>[]};
      }
      return base(method, path);
    };

    await tester.pumpWidget(
      _screen(
        fake,
        desktop: true,
        visible: true,
        capabilities: const {'teamLeaderControl': true, 'teamFlow': 1, 'teamWatchdog': true},
        link: Link.online,
      ),
    );
    await _settle(tester);

    // 1. 即使首頁 more=true，派工與看守異常照常顯示，且不觸發往前讀；最上面給一個往前讀的按鈕。
    await _tab(tester, LeaderTab.team);
    final dispatched = find.descendant(
      of: find.byType(TeamChatMessageView),
      matching: find.textContaining('补全 teams 接口', findRichText: true),
    );
    expect(dispatched, findsOneWidget);
    expect(find.byType(TeamChatIssueView), findsOneWidget);
    expect(find.textContaining('暂无'), findsNothing);
    expect(beforeReads, 0);

    // 2. 只看團隊通知再恢復全部。
    await _notices(tester);
    expect(find.byType(TeamNoticeCard), findsOneWidget);
    await _filter(tester, '全部动态');
    expect(dispatched, findsOneWidget);

    // 3. 切到「流程」，點擊待決定橫條的「定位」：回到「团队动态」並顯示那一項異常。
    await _tab(tester, LeaderTab.flow);
    expect(find.byType(TeamFlowView), findsOneWidget);
    final locateBtn = find.byKey(const ValueKey('flow-wait-action:watchdog:inc_m1'));
    expect(locateBtn, findsOneWidget);
    await tester.tap(locateBtn);
    await _settle(tester);
    expect(find.byType(TeamChatIssueView), findsOneWidget);

    // 4. 只看團隊通知時點狀態列「1 待处理」：恢復全部並定位到異常。
    await _notices(tester);
    expect(find.byType(TeamChatIssueView), findsNothing);
    final pendingStatus = find.bySemanticsLabel('1 项待处理');
    expect(pendingStatus, findsOneWidget);
    await tester.tap(pendingStatus);
    await _settle(tester);
    expect(find.byType(TeamChatIssueView), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('團隊動態的空狀態：沒有任何動態、只看團隊通知時各寫各的說明', (tester) async {
    _size(tester, desktop: true);
    final fake = _api();
    final base = fake.answer!;
    final emptyDetail = {
      ..._detail(),
      'tasks': const <Object>[],
      'events': const <Object>[],
      'members': [
        {
          'sessionId': 's_lead',
          'displayName': '统筹',
          'role': 'leader',
          'useWorktree': false,
          'sortOrder': 0,
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
        },
      ],
      'stats': {
        'totalTasks': 0,
        'doneTasks': 0,
        'runningMembers': 0,
        'waitingApprovals': 0,
        'blockedTasks': 0,
        'attentionTasks': 0,
      },
    };
    final chatOnlyTranscript = {
      'parser': 1,
      'available': true,
      'agentSessionId': 'a1',
      'start': 0,
      'cursor': 100,
      'size': 100,
      'events': [
        {
          'kind': 'user',
          'uuid': 'u_only',
          'at': _now - 5000,
          'text': '先规划一下方向',
          'origin': {'source': 'user'},
        },
        {'kind': 'assistant', 'uuid': 'a_only', 'at': _now - 4000, 'text': '好的，稍后拆任务。'},
      ],
      'more': false,
    };
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', '/sessions/s_lead/transcript') => chatOnlyTranscript,
      ('GET', final p) when p.startsWith('/teams/team_1') => emptyDetail,
      _ => base(method, path),
    };

    await tester.pumpWidget(_screen(fake, desktop: true, visible: true));
    await _settle(tester);

    await _tab(tester, LeaderTab.team);
    expect(find.text('暂无团队动态。派工、回报与需要你处理的事项将显示在这里。'), findsOneWidget);

    await _filter(tester, '团队通知');
    expect(find.text('已读取的对话记录中没有团队通知。'), findsOneWidget);
    await _filter(tester, '团队通知（仅异常）');
    expect(find.text('已读取的对话记录中没有异常通知。'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机「团队动态」不画搜索圆钮，顶端不预留圆钮的空间', (tester) async {
    _size(tester, desktop: false);
    final fake = _api();
    final base = fake.answer!;
    // 無待處理卡片：僅一張成員工作卡與一條統籌通知卡片。
    final cleanDetail = <String, Object?>{
      ..._detail(),
      'members': [
        _member('s_lead', '统筹', role: 'leader', live: 'idle', order: 0),
        _member('s_be', '后端开发', live: 'idle', taskId: 'task_1'),
      ],
      'tasks': [
        {
          'id': 'task_1',
          'teamId': 'team_1',
          'code': 'T01',
          'title': '补全 teams 接口',
          'assigneeSessionId': 's_be',
          'status': 'done',
          'createdAt': _now - 95000,
          'updatedAt': _now - 60000,
          'deliveredAt': _now - 94000,
          'finishedAt': _now - 60000,
        },
      ],
      'events': [
        _ev(1, 'user_msg', {'text': '请拆分任务', 'targetSessionId': 's_lead', 'targetName': '统筹'}, sid: 's_lead'),
        _ev(
          5,
          'dispatch',
          {
            'text': '已将任务 T01 分派给「后端开发」：补全 teams 接口',
            'assignments': [
              {'code': 'T01', 'title': '补全 teams 接口', 'sessionId': 's_be', 'memberName': '后端开发'},
            ],
          },
          sid: 's_lead',
          task: 'task_1',
        ),
        _ev(6, 'reply', {'text': '开始补全接口，先读路由。', 'key': 'b1'}, sid: 's_be', task: 'task_1'),
      ],
    };
    fake.answer = (method, path) => switch ((method, path)) {
      ('GET', final p) when p.startsWith('/teams/team_1') && !p.contains('afterSeq') => cleanDetail,
      ('GET', final p) when p.startsWith('/teams/team_1') => {...cleanDetail, 'events': const <Object>[]},
      _ => base(method, path),
    };

    await tester.pumpWidget(_screen(fake, desktop: false, visible: true));
    await _settle(tester);

    // 「团队动态」只畫插入的項目，沒有可搜尋的紀錄項目：第一列靠上放。
    await _tab(tester, LeaderTab.team);
    final convFinder = find.byType(Conversation).last;
    expect(find.descendant(of: convFinder, matching: find.bySemanticsLabel('搜索对话')), findsNothing);
    final rows = find.descendant(of: convFinder, matching: find.byType(TeamChatEnter));
    final top = [for (var i = 0; i < rows.evaluate().length; i++) tester.getRect(rows.at(i)).top].reduce(min);
    expect(top - tester.getRect(convFinder).top, lessThan(24));
    expect(tester.takeException(), isNull);
  });

  testWidgets('从 SessionScreen 组装的流程页不额外传 onOpenNode 时，同需求依赖、关联任务与下一步皆可点击并高亮目标节点', (tester) async {
    _size(tester, desktop: true);
    final prefs = Prefs.memory()..useWorkspace('ws-flow-open-node');
    final stepsJson = jsonDecode(File('test/fixtures/flow/steps.json').readAsStringSync()) as Map<String, dynamic>;
    final fake = _api();
    final base = fake.answer!;
    fake.answer = (method, path) {
      if (method == 'GET' && path.startsWith('/teams/team_1/flow')) {
        return {...stepsJson, 'teamId': 'team_1', 'asOf': _now};
      }
      return base(method, path);
    };

    const caps = {'teamLeaderControl': true, 'teamFlow': 1};
    await tester.pumpWidget(
      _screen(fake, desktop: true, visible: true, capabilities: caps, prefs: prefs, link: Link.online),
    );
    await _settle(tester);

    await _tab(tester, LeaderTab.flow);
    expect(find.byType(TeamFlowView), findsOneWidget);

    // 展開 R3，點擊同需求依賴 L10 的「S8 复审断线恢复」（落點 task:T48），驗證 T48 節點卡高亮。
    final toggleR3 = find.byKey(const ValueKey('flow-req-toggle:R3'));
    await tester.ensureVisible(toggleR3);
    await _settle(tester);
    await tester.tap(toggleR3);
    await _settle(tester);

    final depT48 = find.byKey(const ValueKey('flow-dep-jump:L10:task:T48'));
    expect(depT48, findsOneWidget);
    await tester.ensureVisible(depT48);
    await _settle(tester);
    await tester.tap(depT48);
    await _settle(tester);
    expect(
      tester.widgetList<FlowNodeCard>(find.byType(FlowNodeCard)).firstWhere((w) => w.node.id == 'task:T48').highlighted,
      isTrue,
    );

    // 點擊步驟 S7 的「关联任务 T47」，驗證 T47 節點卡高亮。
    final linkedT47 = find.bySemanticsLabel('定位关联任务 T47');
    expect(linkedT47, findsOneWidget);
    await tester.ensureVisible(linkedT47);
    await _settle(tester);
    await tester.tap(linkedT47);
    await _settle(tester);
    expect(
      tester.widgetList<FlowNodeCard>(find.byType(FlowNodeCard)).firstWhere((w) => w.node.id == 'task:T47').highlighted,
      isTrue,
    );

    // 點擊 R3 展開區的「下一步：整合验证 · S9 弱网回归」，驗證 step:S9 節點卡高亮。
    final nextS9 = find.bySemanticsLabel('定位下一步 整合验证 · S9 弱网回归');
    expect(nextS9, findsOneWidget);
    await tester.ensureVisible(nextS9);
    await _settle(tester);
    await tester.tap(nextS9);
    await _settle(tester);
    expect(
      tester.widgetList<FlowNodeCard>(find.byType(FlowNodeCard)).firstWhere((w) => w.node.id == 'step:S9').highlighted,
      isTrue,
    );

    // 等待高亮自動清除計時器結束，避免測試收尾殘留未結束計時器。
    await tester.pump(const Duration(seconds: 3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('SessionScreen 流程頁共同等待：無輸入權停用並可切換控制權，取得後送出帶 page 與 ownerKey 的 resolve 請求', (tester) async {
    _size(tester, desktop: true);
    final prefs = Prefs.memory()..useWorkspace('ws-flow-shared-wait');
    var resolved = false;
    var flowRev = 20;

    Map<String, dynamic> flowPayload() => {
      'schema': 1,
      'teamId': 'team_1',
      'revision': flowRev,
      'lastSeq': flowRev,
      'asOf': _now,
      'digest': 'sha256:ss-wait-$flowRev',
      'complete': true,
      'gaps': [],
      'capabilities': {
        'requirements': true,
        'batches': true,
        'executionEvidence': true,
        'reviewVerdicts': true,
        'reworkChain': true,
        'retryAttempts': true,
        'stages': 'explicit',
        'verifyMatch': 'integratingWindow',
        'explicitDependencies': true,
        'sharedWaits': true,
        'deliveryRecords': false,
        'decisions': 'sharedWait',
      },
      'access': {'scope': 'team', 'hiddenCount': 0},
      'summary': {
        'openRequirements': 1,
        'executingMembers': 0,
        'queuedMembers': 0,
        'userPending': {'items': resolved ? 0 : 1, 'targets': resolved ? 0 : 1, 'unknownTargets': 0},
        'failures': 0,
        'attentionRequirements': resolved ? 0 : 1,
        'unownedTasks': 0,
      },
      'members': [
        {'memberId': 's_lead', 'name': '统筹', 'agent': 'claude', 'role': 'leader', 'state': 'idle'},
      ],
      'requirements': [
        {
          'id': 'R1',
          'title': '跨平台安装测试',
          'status': 'open',
          'attention': resolved ? 'undispatched' : 'userPending',
          'rank': [resolved ? 5 : 0, 1, 'R1'],
          'stages': {
            'verify': {
              'state': resolved ? 'planned' : 'waiting',
              'nodes': ['step:S2'],
            },
          },
          'next': ['step:S2'],
          'nodes': [
            {
              'id': 'step:S2',
              'kind': 'step',
              'stepId': 'S2',
              'name': '安装测试',
              'requirementId': 'R1',
              'stage': 'verify',
              'stageSource': 'explicit',
              'state': resolved ? 'planned' : 'waiting',
              'stateReason': resolved ? null : 'sharedWait',
              if (!resolved) 'waitIds': ['wait:D1'],
            },
          ],
          'waitIds': resolved ? [] : ['wait:D1'],
        },
      ],
      'ended': {'count': 0, 'limit': 20, 'requirements': []},
      'unowned': {'count': 0, 'nodes': []},
      'dependencies': [
        {
          'id': 'L1',
          'kind': 'requires',
          'when': 'decided',
          'before': resolved ? null : 'wait:D1',
          'beforeAnchor': resolved ? null : 'wait:D1',
          'beforeRef': 'wait:D1',
          'beforeRequirementId': null,
          'beforeState': resolved ? 'resolved' : 'open',
          'after': 'step:S2',
          'afterAnchor': 'step:S2',
          'afterRef': 'step:S2',
          'afterRequirementId': 'R1',
          'satisfied': resolved,
        },
      ],
      'waits': [
        if (!resolved)
          {
            'id': 'wait:D1',
            'waitId': 'D1',
            'kind': 'shared',
            'source': {'sessionId': 's_lead', 'role': 'leader'},
            'reason': '需要支持 Windows 10 吗？',
            'since': _now - 600000,
            'userPending': true,
            'options': [
              {'id': 'o1', 'label': 'Windows 10 和 11'},
              {'id': 'o2', 'label': '仅 Windows 11'},
            ],
            'targets': [
              {'requirementId': 'R1', 'nodeId': 'step:S2', 'impact': 'direct'},
            ],
            'targetsKnown': true,
            'related': [],
            'action': {'kind': 'resolveWait', 'path': '/teams/team_1/waits/D1/resolve', 'revision': 1},
            'state': 'open',
            'revision': 1,
          },
      ],
      'deliveries': [],
    };

    final fake = _api();
    final base = fake.answer!;
    fake.answer = (method, path) {
      if (method == 'GET' && path.startsWith('/teams/team_1/flow')) {
        return flowPayload();
      }
      if (method == 'POST' && path == '/teams/team_1/waits/D1/resolve') {
        resolved = true;
        flowRev = 21;
        return {
          'ok': true,
          'wait': {
            'id': 'wait:D1',
            'waitId': 'D1',
            'state': 'resolved',
            'revision': 2,
            'resolution': {'optionId': 'o1', 'label': 'Windows 10 和 11', 'via': 'page'},
          },
          'flowRevision': 21,
        };
      }
      return base(method, path);
    };

    const caps = {'teamLeaderControl': true, 'teamFlow': 1};
    // 初始 streamMine = false（統籌輸入權在別台裝置）。
    streamMine = false;
    await tester.pumpWidget(
      _screen(fake, desktop: true, visible: true, capabilities: caps, prefs: prefs, link: Link.online),
    );
    await _settle(tester);

    await _tab(tester, LeaderTab.flow);
    expect(find.byType(TeamFlowView), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('flow-wait-action:wait:D1')));
    await _settle(tester);
    expect(find.byKey(const ValueKey('flow-decision-no-control:wait:D1')), findsOneWidget);

    // 無輸入權時點擊選項不發送 POST。
    await tester.tap(find.byKey(const ValueKey('flow-wait-option:wait:D1:o1')));
    await _settle(tester);
    expect(fake.posts.where((p) => p.$1.contains('/waits/')), isEmpty);

    // 點擊「切换到这台」取得輸入權後，選項解鎖並可送出帶 page 的 resolve 請求。
    await tester.tap(
      find.descendant(of: find.byKey(const ValueKey('flow-decision-no-control:wait:D1')), matching: find.text('切换到这台')),
    );
    await _settle(tester);
    expect(find.byKey(const ValueKey('flow-decision-no-control:wait:D1')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('flow-wait-option:wait:D1:o1')));
    await _settle(tester);
    final resolvePosts = fake.posts.where((p) => p.$1 == '/teams/team_1/waits/D1/resolve').toList();
    expect(resolvePosts.length, 1);
    final sentBody = resolvePosts.single.$2 as Map<String, Object?>;
    expect(sentBody['optionId'], 'o1');
    expect(sentBody['revision'], 1);
    expect((sentBody['requestId'] as String).isNotEmpty, isTrue);
    expect((sentBody['page'] as String?)?.isNotEmpty, isTrue);
    expect(find.text('已选择「Windows 10 和 11」，已通知统筹'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
