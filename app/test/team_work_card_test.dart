// 團隊統籌會話頁卡片測試：對話裡照時間插入的項目（Conversation.inserts）、你的訊息的畫法掛勾
// （Conversation.userItem）、成員卡片（pages/team/team_work_card.dart）與成員的過程頁（team_member_process.dart）。
// 設 TAP_TEAM_SHOTS 時另存卡片的截圖（電腦與手機、淺色與深色），不進 test/goldens/。
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_session.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/team/team_member_process.dart';
import 'package:tap_code/pages/team/team_work_card.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show phone, wrap;

class _Feed extends ChangeNotifier implements TranscriptSource {
  _Feed(this._all, {this.page})
    : events = EventLog.of(page == null ? _all : _all.sublist(_all.length - page)),
      timeline = buildTimeline(page == null ? _all : _all.sublist(_all.length - page));

  final List<TranscriptEvent> _all;

  /// 先只讀最後幾則（往前讀一次讀完）。
  int? page;
  var reads = 0;

  /// 往前讀讀不進來（對話視圖自動往前讀時）：測試要看前面還沒讀進來的樣子。
  var held = false;

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => page != null;
  @override
  bool get older => false;
  @override
  EventLog events;
  @override
  Timeline timeline;
  @override
  List<Subagent> get subagents => const [];
  @override
  Future<void> loadOlder() async {
    reads++;
    if (held) return;
    page = null;
    events = EventLog.of(_all);
    timeline = buildTimeline(_all);
    notifyListeners();
  }

  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('沒有圖'));
}

/// 統籌的對話：第一輪有工具（做完收成「工作了 X」）與回覆，第二輪一則訊息與回覆。
final _leader = [
  UserEvent(uuid: 'u1', at: 1000, text: '第一轮的需求'),
  ToolEvent(uuid: 't1', at: 1200, id: 'b1', name: 'Bash', summary: 'team assign', description: '分派任务'),
  ResultEvent(uuid: 'r1', at: 2600, id: 'b1', ok: true, text: '已分派任务 T01'),
  AssistantEvent(uuid: 'a1', at: 3000, text: '第一轮的回复'),
  TurnEvent(at: 3100, ms: 2100),
  UserEvent(uuid: 'u2', at: 5000, text: '第二轮的需求'),
  AssistantEvent(uuid: 'a2', at: 5500, text: '第二轮的回复'),
];

Widget _chat(TranscriptSource feed, {List<ChatInsert> inserts = const [], ChatUserView? Function(UserItem)? user}) =>
    Builder(
      builder: (context) => ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: Conversation(
          feed: feed,
          agent: 'claude',
          live: false,
          running: false,
          onMissing: (_) {},
          inserts: inserts,
          userItem: user,
        ),
      ),
    );

ChatInsert _insert(String key, int at) => ChatInsert(key: key, at: at, builder: (_) => Text('插入 $key'));

double _top(WidgetTester tester, String text) => tester.getTopLeft(find.text(text, findRichText: true)).dy;

Map<String, Object?> _member(String sid, String name, {String live = 'idle', String? taskId, int order = 1}) => {
  'sessionId': sid,
  'displayName': name,
  'role': order == 0 ? 'leader' : 'member',
  'useWorktree': false,
  'sortOrder': order,
  'agent': 'claude',
  'status': 'running',
  'liveState': live,
  'taskId': ?taskId,
  'taskCode': ?(taskId == null ? null : 'T01'),
  'cliStatus': {'model': 'claude-opus-5-5', 'effort': 'high', 'contextTokens': 120000, 'contextWindow': 1000000},
  if (live == 'running')
    'activity': {
      'kind': 'command',
      'text': 'cargo test --lib teams::tests::verify_queue_keeps_order \\\n  --features integration-tests \\\n  -- --nocapture',
      'at': 9000,
    },
};

final _team = TeamSummary.fromJson({
  'id': 'team_1',
  'name': '登录与设置重构组',
  'projectId': 'p1',
  'status': 'active',
  'createdAt': 0,
  'updatedAt': 0,
  'members': [
    _member('s_lead', '统筹', live: 'running', order: 0),
    _member('s_be', '后端开发', live: 'running', taskId: 'task_1'),
    _member('s_fe', '前端开发', live: 'waiting_approval', order: 2),
  ],
});

TeamEvent _ev(int seq, String kind, Map<String, Object?> payload, {String? sid, String? task}) => TeamEvent.fromJson({
  'seq': seq,
  'teamId': 'team_1',
  'kind': kind,
  'sessionId': ?sid,
  'taskId': ?task,
  'createdAt': seq * 1000,
  'payload': payload,
});

const _longLine = '已补全 teams 接口的增量推送与重连后的序号校验，接口返回的事件现在按序号严格递增，重连后从上次的序号继续读取，不会重复也不会遗漏任何一条事件';

final _events = [
  _ev(
    4,
    'dispatch',
    {
      'text': '已将任务 T01 分派给「后端开发」：补全 teams 接口与增量推送',
      'assignments': [
        {'code': 'T01', 'title': '补全 teams 接口与增量推送', 'sessionId': 's_be', 'memberName': '后端开发'},
      ],
    },
    sid: 's_lead',
    task: 'task_1',
  ),
  _ev(5, 'reply', {'text': '开始补全 **teams** 接口，先读路由与存储层。', 'key': 'b1'}, sid: 's_be', task: 'task_1'),
  _ev(6, 'reply', {'text': '$_longLine\n\n- 第二段：单测 18 项通过\n- 第三段：接下来跑集成测试', 'key': 'b2'}, sid: 's_be', task: 'task_1'),
  _ev(
    7,
    'member_update',
    {'text': '已补全接口', 'autoProjected': true, 'replyKey': 'b2', 'filesChanged': 3, 'filesScope': 'turn'},
    sid: 's_be',
    task: 'task_1',
  ),
  _ev(8, 'user_msg', {'text': '@前端开发 先看登录页', 'targetSessionId': 's_fe'}, sid: 's_fe'),
  _ev(9, 'reply', {'text': '登录页的按钮在窄屏下换行了，需要你确认是否保留。', 'key': 'f1'}, sid: 's_fe'),
  _ev(10, 'approval', {
    'approvalId': 'ap1',
    'tool': 'Bash',
    'summary': 'npm run build',
    'resolved': false,
  }, sid: 's_fe'),
];

final _tasks = {
  'task_1': TeamTask.fromJson({
    'id': 'task_1',
    'teamId': 'team_1',
    'code': 'T01',
    'title': '补全 teams 接口与增量推送',
    'assigneeSessionId': 's_be',
    'status': 'running',
    'createdAt': 4000,
    'updatedAt': 4000,
  }),
};

Widget _cards({List<String>? opened, List<String>? sessions, List<String>? pending}) {
  final cards = teamWorkCards(_events, _tasks, _team);
  return Builder(
    builder: (context) => ColoredBox(
      color: TapTheme.colorsOf(context).sessionBg,
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final card in cards)
              TeamWorkCardView(
                card: card,
                member: _team.memberBySession(card.sessionId),
                now: 20000,
                today: DateTime.fromMillisecondsSinceEpoch(4000),
                onOpenProcess: () => opened?.add(card.key),
                onOpenSession: () => sessions?.add(card.sessionId),
                onPending: () => pending?.add(card.key),
                onStop: (_) {},
                onCancel: (_) {},
              ),
          ],
        ),
      ),
    ),
  );
}

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  group('Conversation.inserts', () {
    testWidgets('照时间排进对话：落在一段过程里的排在那一段后面，比最早的还早时放在最上面', (tester) async {
      await phone(tester);
      await tester.pumpWidget(
        wrap(
          _chat(
            _Feed(_leader),
            inserts: [_insert('c', 9000), _insert('a', 1300), _insert('d', 500), _insert('b', 4000)],
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(_top(tester, '插入 d'), lessThan(_top(tester, '第一轮的需求')));
      // 1300 在第一輪的工具之後（收成「工作了 X」那一段）、回覆之前。
      expect(_top(tester, '插入 a'), greaterThan(_top(tester, '第一轮的需求')));
      expect(_top(tester, '插入 a'), lessThan(_top(tester, '第一轮的回复')));
      expect(_top(tester, '插入 b'), greaterThan(_top(tester, '第一轮的回复')));
      expect(_top(tester, '插入 b'), lessThan(_top(tester, '第二轮的需求')));
      expect(_top(tester, '插入 c'), greaterThan(_top(tester, '第二轮的回复')));
      expect(tester.takeException(), isNull);
    });

    testWidgets('前面还有更早的记录时，比最早一项还早的先不放；读进来之后放在它的位置', (tester) async {
      await phone(tester);
      final feed = _Feed(_leader, page: 2)..held = true;
      await tester.pumpWidget(wrap(_chat(feed, inserts: [_insert('a', 1300), _insert('b', 5200)]), Brightness.light));
      await tester.pumpAndSettle();
      expect(find.text('插入 a'), findsNothing);
      expect(find.text('插入 b'), findsOneWidget);
      // 畫面沒填滿時自動往前讀過一次；沒讀進來就停下，不一直重試。
      expect(feed.reads, 1);
      feed.held = false;
      await feed.loadOlder();
      await tester.pumpAndSettle();
      expect(_top(tester, '插入 a'), lessThan(_top(tester, '第一轮的回复')));
      expect(tester.takeException(), isNull);
    });

    testWidgets('插入项有稳定的键：新内容进来时状态跟着它', (tester) async {
      await phone(tester);
      final feed = _Feed(_leader);
      var inserts = [ChatInsert(key: 'card', at: 4000, builder: (_) => const _Counter())];
      late StateSetter rebuild;
      await tester.pumpWidget(
        wrap(
          StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return _chat(feed, inserts: inserts);
            },
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('点了 0 次'));
      await tester.pump();
      expect(find.text('点了 1 次'), findsOneWidget);
      rebuild(() => inserts = [_insert('new', 1500), ...inserts]);
      await tester.pumpAndSettle();
      expect(find.text('插入 new'), findsOneWidget);
      expect(find.text('点了 1 次'), findsOneWidget);
    });
  });

  testWidgets('Conversation.userItem：换掉泡泡里的字并在上面加一段，或整个换掉', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        _chat(
          _Feed(_leader),
          user: (item) => switch (item.text) {
            '第一轮的需求' => (text: '只写你的字', above: const Text('附带团队说明'), below: const Text('泡泡下面'), replace: null),
            '第二轮的需求' => (text: null, above: null, below: null, replace: const Text('团队通知 · 2 条成员进展')),
            _ => null,
          },
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('第一轮的需求', findRichText: true), findsNothing);
    expect(find.text('只写你的字', findRichText: true), findsOneWidget);
    expect(_top(tester, '附带团队说明'), lessThan(_top(tester, '只写你的字')));
    expect(_top(tester, '泡泡下面'), greaterThan(_top(tester, '只写你的字')));
    expect(find.text('第二轮的需求', findRichText: true), findsNothing);
    expect(find.text('团队通知 · 2 条成员进展'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  group('成员卡片', () {
    testWidgets('收着：标题、完整的命令、最新回复的第一行完整换行不加省略号、等你处理的提示', (tester) async {
      await phone(tester);
      final opened = <String>[];
      final sessions = <String>[];
      final pending = <String>[];
      await tester.pumpWidget(wrap(_cards(opened: opened, sessions: sessions, pending: pending), Brightness.light));
      await tester.pumpAndSettle();
      expect(find.text('后端开发'), findsOneWidget);
      expect(find.text('T01'), findsOneWidget);
      expect(find.text('补全 teams 接口与增量推送'), findsOneWidget);
      expect(find.text('工作中'), findsOneWidget);
      // 命令完整、照原文換行。
      expect(find.textContaining('--features integration-tests'), findsOneWidget);
      // 最新回覆的第一行：完整、可換行，不加「…」。
      final line = find.textContaining(_longLine, findRichText: true);
      expect(line, findsOneWidget);
      final rich = tester.widget<RichText>(line);
      expect(rich.maxLines, isNull);
      expect(rich.overflow, isNot(TextOverflow.ellipsis));
      expect(tester.getSize(line).height, greaterThan(30));
      expect(find.textContaining('第二段'), findsNothing);
      expect(find.text('2 条回复'), findsOneWidget);
      expect(find.text('本轮改动 3 个文件'), findsOneWidget);
      // 直接訊息卡：等你批准，在下方處理。
      expect(find.text('直接消息'), findsOneWidget);
      expect(find.text('等你批准 · 在下方处理'), findsOneWidget);
      await tester.tap(find.text('等你批准 · 在下方处理'));
      await tester.tap(find.text('查看过程').first);
      await tester.tap(find.text('后端开发'));
      await tester.pump();
      expect(pending, ['msg:8']);
      expect(opened, ['task:task_1']);
      expect(sessions, ['s_be']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('展开回复：这张卡的全部回复全文显示', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(_cards(), Brightness.light));
      await tester.pumpAndSettle();
      await tester.tap(find.text('展开回复').first);
      await tester.pumpAndSettle();
      expect(find.textContaining('开始补全 teams 接口', findRichText: true), findsOneWidget);
      expect(find.textContaining('第二段：单测 18 项通过', findRichText: true), findsOneWidget);
      expect(find.text('收起回复'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    for (final (device, brightness) in [
      ('desktop', Brightness.light),
      ('desktop', Brightness.dark),
      ('mobile', Brightness.light),
      ('mobile', Brightness.dark),
    ]) {
      testWidgets('截图：成员卡片（$device-${brightness.name}）', (tester) async {
        if (device == 'mobile') {
          await phone(tester);
        } else {
          await _desktop(tester);
        }
        final page = device == 'mobile' ? _cards() : UiScale(touch: false, child: _cards());
        await tester.pumpWidget(wrap(page, brightness));
        await tester.pumpAndSettle();
        await tester.tap(find.text('展开回复').last);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('$dir/work-card-$device-${brightness.name}.png'),
          );
        }
      });
    }
  });

  group('成员的过程', () {
    final member = _team.memberBySession('s_be')!;
    final card = teamWorkCards(_events, _tasks, _team).first;
    // 成員的對話：分派之前的一輪、任務送進來的那一則（4000 之後）、後面再一輪。
    final process = [
      UserEvent(uuid: 'm0', at: 1000, text: '更早的一轮'),
      AssistantEvent(uuid: 'm1', at: 1500, text: '更早的回复'),
      TurnEvent(at: 1600, ms: 600),
      UserEvent(uuid: 'm2', at: 4200, text: 'T01 补全 teams 接口与增量推送'),
      AssistantEvent(uuid: 'm3', at: 5000, text: '开始补全。'),
      TurnEvent(at: 5100, ms: 900),
      for (var i = 0; i < 12; i++) ...[
        UserEvent(uuid: 'x$i', at: 6000 + i * 100, text: '后面的第 $i 轮\n\n${List.filled(6, '一行说明').join('\n\n')}'),
        AssistantEvent(uuid: 'y$i', at: 6050 + i * 100, text: '第 $i 轮的回复'),
      ],
    ];
    final space = ServerSpace(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

    testWidgets('读成员的对话，往前读到任务开始的那一则并卷过去；进入会话是另一个按钮', (tester) async {
      await phone(tester);
      final feed = _Feed(process, page: 8);
      final opened = <String>[];
      await tester.pumpWidget(
        wrap(
          TeamMemberProcess(
            space: space,
            member: member,
            card: card,
            source: feed,
            onOpenSession: opened.add,
            onMissing: (_) {},
          ),
          Brightness.light,
        ),
      );
      // 成員在工作：對話裡工作中的膠囊一直在動，不等它停（pumpAndSettle 會逾時）。
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(feed.reads, 1);
      final prompt = find.text('T01 补全 teams 接口与增量推送', findRichText: true);
      expect(prompt, findsOneWidget);
      final top = tester.getTopLeft(prompt).dy;
      expect(top, greaterThanOrEqualTo(0));
      expect(top, lessThan(874));
      // 上面那一行寫成員此刻的狀態（對話裡工作中的膠囊也寫「工作中」）。
      expect(find.text('工作中'), findsWidgets);
      await tester.tap(find.text('进入会话'));
      await tester.pump();
      expect(opened, ['s_be']);
      expect(teamProcessTitle(member, card), '后端开发 · T01 补全 teams 接口与增量推送');
      expect(tester.takeException(), isNull);
    });

    testWidgets('读不到时写一句说明', (tester) async {
      await phone(tester);
      await tester.pumpWidget(
        wrap(
          TeamMemberProcess(space: space, member: member, source: _Missing(), onOpenSession: (_) {}, onMissing: (_) {}),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('读不到这位成员的对话记录'), findsOneWidget);
    });
  });
}

class _Missing extends _Feed {
  _Missing() : super(const []);

  @override
  String? get reason => 'missing';
}

class _Counter extends StatefulWidget {
  const _Counter();

  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> {
  var _count = 0;

  @override
  Widget build(BuildContext context) =>
      GestureDetector(onTap: () => setState(() => _count++), child: Text('点了 $_count 次'));
}
