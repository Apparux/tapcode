// 「团队动态」群聊樣式的元件（pages/team/team_chat.dart）：展開收合、讀屏標籤、進行中泡泡的固定高度、窄屏不溢出。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/ansi.dart' show contrastRatio;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_chat.dart';
import 'package:tap_code/logic/team_pending.dart' show teamPendingItems;
import 'package:tap_code/logic/team_session.dart';
import 'package:tap_code/pages/team/team_approval_card.dart';
import 'package:tap_code/pages/team/team_chat.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show phone, wrap;

import 'package:material_ui/material_ui.dart' show Brightness, Scaffold;

const _longName = '名称非常长的前端开发与界面审查成员';

TeamSummary _team(String command) => TeamSummary.fromJson({
  'id': 'team',
  'name': '示例团队',
  'projectId': 'p',
  'status': 'active',
  'createdAt': 0,
  'updatedAt': 0,
  'members': [
    for (final (order, id, name) in [(0, 'lead', '统筹'), (1, 'a', _longName)])
      {
        'sessionId': id,
        'displayName': name,
        'role': order == 0 ? 'leader' : 'member',
        'useWorktree': false,
        'sortOrder': order,
        'agent': 'claude',
        'status': 'running',
        'liveState': order == 0 ? 'idle' : 'running',
        if (order == 1) 'taskId': 't1',
        if (order == 1) 'activity': {'kind': 'command', 'text': command, 'at': 1},
      },
  ],
});

TeamEvent _event(int seq, String kind, Map<String, Object?> payload, {String sid = 'a', String? task = 't1'}) =>
    TeamEvent.fromJson({
      'seq': seq,
      'teamId': 'team',
      'kind': kind,
      'sessionId': sid,
      'taskId': ?task,
      'createdAt': seq * 1000,
      'payload': payload,
    });

final _dispatch = _event(1, 'dispatch', {
  'prompt': [for (var i = 1; i <= 6; i++) '第 $i 行说明'].join('\n'),
  'assignments': [
    {'code': 'T1', 'title': '调整布局', 'sessionId': 'a'},
  ],
}, sid: 'lead');

TeamChatPeople _people(TeamSummary team, [List<String>? opened]) =>
    TeamChatPeople(summary: team, onOpenSession: (id) => opened?.add(id));

Widget _show(
  List<TeamEvent> events, {
  String command = 'npm test',
  List<String>? opened,
  Brightness brightness = Brightness.light,
  bool touch = true,
}) {
  final team = _team(command);
  final people = _people(team, opened);
  final rows = teamChatRows(
    teamSessionLayout(events, const {}, team),
    team,
    now: 60000,
    pending: teamPendingItems(summary: team, events: events, tasks: const {}, nowMs: 60000),
  );
  return wrap(
    UiScale(
      touch: touch,
      child: Scaffold(
        body: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final row in rows)
                switch (row) {
                  TeamChatDayRow() => TeamChatDayView(label: teamChatDayLabel(row.at, now: 60000)),
                  TeamChatMessageRow() => TeamChatMessageView(row: row, people: people),
                  TeamChatProcessRow() => TeamChatProcessView(row: row, people: people),
                  TeamChatSystemRow() => TeamChatSystemView(
                    row: row,
                    detail: row.event.kind == 'verify'
                        ? (_) => TeamChatVerifyDetail(
                            job: row.event.verifyJob,
                            summary: team,
                            onOpen: (id) => opened?.add(id),
                          )
                        : null,
                  ),
                  TeamChatWorkingRow() => TeamChatWorkingView(row: row, people: people, elapsed: '3 分'),
                  TeamChatIssueRow() => TeamChatIssueView(row: row, people: people, child: const SizedBox()),
                  TeamChatWaitingRow() => TeamChatWaitingView(
                    row: row,
                    people: people,
                    child: TeamApprovalCard(
                      event: row.item.event!,
                      agent: 'claude',
                      approving: null,
                      embedded: true,
                      onOpenSession: () {},
                      onDecide: (decision, {message, answers, option, persist = false}) => opened?.add(decision.name),
                    ),
                  ),
                },
            ],
          ),
        ),
      ),
    ),
    brightness,
  );
}

void main() {
  testWidgets('派工預設只露出一行內容，點擊展開全文、再收起；讀屏念誰對誰說', (tester) async {
    final semantics = tester.ensureSemantics();
    await phone(tester);
    await tester.pumpWidget(_show([_dispatch]));
    expect(find.bySemanticsLabel(RegExp('^统筹对$_longName说：调整布局')), findsOneWidget);
    expect(tester.widget<Text>(find.textContaining('第 1 行说明')).maxLines, 1);
    final folded = tester.getSize(find.byType(TeamChatMessageView)).height;
    await tester.tap(find.textContaining('第 1 行说明'));
    await tester.pumpAndSettle();
    expect(find.textContaining('第 6 行说明', findRichText: true), findsOneWidget);
    expect(tester.getSize(find.byType(TeamChatMessageView)).height, greaterThan(folded));
    await tester.tap(find.bySemanticsLabel('收起全文'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(TeamChatMessageView)).height, folded);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('舊版執行內核沒有派工說明：只寫任務名稱，不能展開，也不留空的一行', (tester) async {
    final semantics = tester.ensureSemantics();
    await phone(tester);
    await tester.pumpWidget(_show([_dispatch]));
    final withPrompt = tester.getSize(find.byType(TeamChatMessageView)).height;
    await tester.pumpWidget(
      _show([
        _event(1, 'dispatch', {
          'assignments': [
            {'code': 'T1', 'title': '调整布局', 'sessionId': 'a'},
          ],
        }, sid: 'lead'),
      ]),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('调整布局', findRichText: true), findsWidgets);
    expect(find.bySemanticsLabel(RegExp('展开全文|收起全文')), findsNothing);
    expect(tester.getSize(find.byType(TeamChatMessageView)).height, lessThan(withPrompt - 10));
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('短的回報直接寫全文，長的先露出兩行', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      _show([
        _dispatch,
        _event(2, 'task_done', {'text': '已完成，测试通过。'}),
        _event(400, 'task_done', {'text': List.filled(20, '这一段说明很长。').join()}),
      ]),
    );
    expect(find.text('已完成，测试通过。', findRichText: true), findsOneWidget);
    expect(tester.widget<Text>(find.textContaining('这一段说明很长。')).maxLines, 2);
  });

  testWidgets('已完成的任務，派工只露出標題，點擊才看內容', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      _show([
        _dispatch,
        _event(2, 'task_done', {'text': '已完成'}),
      ]),
    );
    expect(find.textContaining('第 1 行说明', findRichText: true), findsNothing);
    await tester.tap(find.textContaining('T1  调整布局', findRichText: true));
    await tester.pumpAndSettle();
    expect(find.textContaining('第 1 行说明', findRichText: true), findsOneWidget);
  });

  testWidgets('只有一項執行紀錄時直接寫那一項，點擊看全文', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      _show([
        _dispatch,
        _event(2, 'reply', {'text': '**先读代码**\n再改布局', 'key': 'r'}),
      ]),
    );
    expect(find.textContaining('项执行记录'), findsNothing);
    expect(find.textContaining('再改布局', findRichText: true), findsNothing);
    await tester.tap(find.text('先读代码'));
    await tester.pumpAndSettle();
    expect(find.textContaining('再改布局', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('新到的一列淡入且不改變高度；舊的列、減少動態效果時直接顯示', (tester) async {
    Widget enter({required bool fresh, bool still = false}) => MediaQuery(
      data: MediaQueryData(disableAnimations: still),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          child: TeamChatEnter(key: UniqueKey(), fresh: fresh, child: const SizedBox(height: 40)),
        ),
      ),
    );
    double opacity() => tester.widget<Opacity>(find.byType(Opacity)).opacity;
    await tester.pumpWidget(enter(fresh: true));
    expect(opacity(), 0);
    expect(tester.getSize(find.byType(TeamChatEnter)).height, 40);
    await tester.pumpAndSettle();
    expect(opacity(), 1);
    await tester.pumpWidget(enter(fresh: false));
    expect(opacity(), 1);
    await tester.pumpWidget(enter(fresh: true, still: true));
    expect(opacity(), 1);
  });

  testWidgets('執行紀錄收成一列，點擊就地展開', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      _show([
        _dispatch,
        _event(2, 'reply', {'text': '先读代码', 'key': 'r'}),
        _event(3, 'task_progress', {'text': '已完成一半'}),
      ]),
    );
    expect(find.text('先读代码', findRichText: true), findsNothing);
    await tester.tap(find.textContaining('2 项执行记录'));
    await tester.pumpAndSettle();
    expect(find.text('先读代码', findRichText: true), findsOneWidget);
    expect(find.text('进度：已完成一半'), findsOneWidget);
  });

  testWidgets('執行紀錄的項數與展開後的條數一致；放不下時底部漸隱，捲到底就拿掉', (tester) async {
    await phone(tester);
    final more = find.byKey(const ValueKey('team-chat-more'));
    List<TeamEvent> events(int count) => [
      _dispatch,
      for (var i = 0; i < count; i++) _event(2 + i, 'reply', {'text': '第 ${i + 1} 条回复', 'key': 'r$i'}),
    ];
    await tester.pumpWidget(_show(events(3)));
    await tester.tap(find.textContaining('3 项执行记录'));
    await tester.pumpAndSettle();
    expect(find.textContaining('条回复', findRichText: true), findsNWidgets(3));
    expect(more, findsNothing);

    await tester.pumpWidget(_show(events(12)));
    await tester.pumpAndSettle();
    expect(find.textContaining('12 项执行记录'), findsOneWidget);
    expect(find.textContaining('条回复', findRichText: true), findsNWidgets(12));
    expect(more, findsOneWidget);
    await tester.drag(find.text('第 3 条回复', findRichText: true), const Offset(0, -2000));
    await tester.pumpAndSettle();
    expect(more, findsNothing);
  });

  testWidgets('連續兩件派工：編號各自寫在泡泡裡，標頭不寫', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      _show([
        _dispatch,
        _event(
          2,
          'dispatch',
          {
            'prompt': '第二件的说明',
            'promptTruncated': true,
            'assignments': [
              {'code': 'T2', 'title': '补充说明', 'sessionId': 'a'},
            ],
          },
          sid: 'lead',
          task: 't2',
        ),
      ]),
    );
    expect(find.text('T1'), findsNothing);
    expect(find.text('$_longName · T1'), findsOneWidget, reason: '進行中的那一行另寫編號');
    expect(find.text('T2'), findsNothing);
    expect(find.textContaining('T1  调整布局', findRichText: true), findsOneWidget);
    expect(find.textContaining('T2  补充说明', findRichText: true), findsOneWidget);
    expect(find.text('内容已截断，进入会话查看全文'), findsOneWidget, reason: '只有一行、不用展開的那一件直接提示');
  });

  testWidgets('進行中的一行以任務名稱為主：手機不寫命令，電腦把命令接在編號後面', (tester) async {
    await phone(tester);
    await tester.pumpWidget(_show([_dispatch]));
    expect(
      tester.getRect(find.byType(TeamChatWorkingView)).right - tester.getRect(find.text('3 分')).right,
      lessThan(30),
      reason: '已進行的時間靠右',
    );
    final before = tester.getSize(find.byType(TeamChatWorkingView)).height;
    await tester.pumpWidget(_show([_dispatch], command: '${'cargo test --lib ' * 12}\n--nocapture'));
    await tester.pump();
    expect(tester.getSize(find.byType(TeamChatWorkingView)).height, before);
    expect(find.textContaining('cargo test'), findsNothing);
    await tester.tap(find.text('$_longName · T1'));
    await tester.pumpAndSettle();
    expect(find.textContaining('--nocapture'), findsOneWidget);
    expect(tester.takeException(), isNull);

    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(_show([_dispatch], command: 'cargo test\n--nocapture', touch: false));
    expect(find.textContaining('调整布局  T1   cargo test', findRichText: true), findsOneWidget);
    expect(find.textContaining('--nocapture', findRichText: true), findsNothing);
  });

  testWidgets('驗證失敗寫出項目名稱，展開看日誌最後幾行，可到完整日誌', (tester) async {
    await phone(tester);
    final opened = <String>[];
    await tester.pumpWidget(
      _show([
        _event(2, 'verify', {
          'jobId': 'v1',
          'name': '完整测试',
          'status': 'failed',
          'exitCode': 1,
          'durationMs': 61000,
          'tail': '按钮换行未通过',
        }, task: null),
      ], opened: opened),
    );
    await tester.tap(find.text('验证失败：完整测试 · 用时 1 分 1 秒'));
    await tester.pumpAndSettle();
    expect(find.text('按钮换行未通过'), findsOneWidget);
    await tester.tap(find.text('查看完整日志'));
    expect(opened, ['v1']);
  });

  testWidgets('等你批准：直接在泡泡裡處理，窄屏與長名稱不溢出', (tester) async {
    await phone(tester);
    final opened = <String>[];
    await tester.pumpWidget(
      _show([
        _dispatch,
        _event(2, 'approval', {'approvalId': 'x', 'tool': 'Bash', 'summary': 'npm run build', 'resolved': false}),
      ], opened: opened),
    );
    expect(find.textContaining('等你批准'), findsOneWidget, reason: '只在標頭寫一次');
    expect(find.text('待批准'), findsNothing);
    await tester.ensureVisible(find.text('允许'));
    await tester.tap(find.text('允许'));
    expect(opened, ['allow']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('概況列：只寫有的項目，點一項只看那一項、再點還原；正在看的變成 0 時仍留著', (tester) async {
    await phone(tester);
    final team = _team('npm test');
    final glance = teamChatGlance(teamChatRows(teamSessionLayout([_dispatch], const {}, team), team, now: 60000));
    const none = (
      waiting: <TeamChatWaitingRow>[],
      failed: <TeamChatRow>[],
      working: <TeamChatWorkingRow>[],
      noted: <TeamChatRow>[],
    );
    final picked = <TeamChatFocus?>[];
    Widget bar(TeamChatGlance glance, TeamChatFocus? focus) => wrap(
      Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: TeamChatGlanceBar(glance: glance, focus: focus, onFocus: picked.add),
        ),
      ),
      Brightness.light,
    );
    await tester.pumpWidget(bar(glance, null));
    expect(find.textContaining('失败'), findsNothing);
    final height = tester.getSize(find.byType(TeamChatGlanceBar)).height;
    await tester.tap(find.text('1 人正在执行'));
    await tester.pumpWidget(bar(glance, TeamChatFocus.working));
    expect(tester.getSize(find.byType(TeamChatGlanceBar)).height, height);
    await tester.tap(find.text('1 人正在执行'));
    expect(picked, [TeamChatFocus.working, null]);
    await tester.pumpWidget(bar(none, TeamChatFocus.working));
    expect(find.text('0 人正在执行'), findsOneWidget);
    await tester.pumpWidget(bar(none, null));
    expect(tester.getSize(find.byType(TeamChatGlanceBar)).height, 0);
  });

  testWidgets('狀態標記、失敗的系統事項：字與淡底的對比至少 4.5:1', (tester) async {
    for (final brightness in Brightness.values) {
      await phone(tester);
      await tester.pumpWidget(
        _show([
          _dispatch,
          _event(2, 'approval', {'approvalId': 'x', 'tool': 'Bash', 'summary': 'npm run build', 'resolved': false}),
          _event(3, 'verify', {'jobId': 'v1', 'name': '完整测试', 'status': 'failed'}, task: null),
        ], brightness: brightness),
      );
      for (final label in ['等你批准', '验证失败：完整测试']) {
        final box = tester.widget<Container>(
          find.ancestor(of: find.text(label), matching: find.byType(Container)).first,
        );
        final color = tester.widget<Text>(find.text(label)).style!.color!;
        expect(contrastRatio(color, (box.decoration! as BoxDecoration).color!), greaterThan(4.5), reason: label);
      }
    }
  });

  testWidgets('篩選：通知、只有異常的通知與每位成員各一項；選了成員後寫出名稱，可取消', (tester) async {
    final team = _team('');
    final picked = <Object?>[];
    Widget filter({String? member, TeamChatFocus? focus, bool noted = false}) => wrap(
      Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: TeamChatFilterButton(
            people: _people(team),
            members: team.members,
            member: member,
            focus: focus,
            noted: noted,
            onMember: picked.add,
            onFocus: picked.add,
          ),
        ),
      ),
      Brightness.light,
    );
    Future<void> pick(String current, String label) async {
      await tester.tap(find.text(current));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }

    await phone(tester);
    await tester.pumpWidget(filter());
    await tester.tap(find.text('筛选'));
    await tester.pumpAndSettle();
    expect(find.text('验证失败与额度用完'), findsNothing, reason: '没有就不放');
    await tester.tap(find.text('团队通知（仅异常）'));
    await tester.pumpAndSettle();
    await pick('筛选', '团队通知');
    await pick('筛选', '统筹');
    expect(picked, [TeamChatFocus.issueNotices, TeamChatFocus.notices, 'lead']);
    picked.clear();
    await tester.pumpWidget(filter(noted: true));
    await pick('筛选', '验证失败与额度用完');
    expect(picked, [TeamChatFocus.noted]);
    picked.clear();
    await tester.pumpWidget(filter(member: 'lead'));
    await pick('统筹', '全部动态');
    await tester.pumpWidget(filter(focus: TeamChatFocus.notices));
    await pick('团队通知', '全部动态');
    expect(picked, [null, null]);
  });

  testWidgets('全部信任：按钮自成一个读屏节点，处理中不重复发送', (tester) async {
    final semantics = tester.ensureSemantics();
    var sent = 0;
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        Scaffold(
          body: TeamChatTrustAll(
            count: 2,
            path: '/work/demo',
            onTrust: () {
              sent++;
              return Future.delayed(const Duration(seconds: 1));
            },
          ),
        ),
        Brightness.light,
      ),
    );
    final button = find.bySemanticsLabel('全部信任（2）');
    expect(button, findsOneWidget, reason: '不与左边的说明并成一个节点');
    await tester.tap(button);
    await tester.pump();
    await tester.tap(find.byType(TeamChatTrustAll).last, warnIfMissed: false);
    await tester.tap(find.textContaining('全部信任'), warnIfMissed: false);
    await tester.pump(const Duration(seconds: 2));
    expect(sent, 1);
    semantics.dispose();
  });
}
