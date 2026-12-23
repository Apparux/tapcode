// R21 前端：任務最新進度、交接檔摘要解析與渲染，以及時間線 task_progress 按 taskId 去重測試。
import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_session.dart';
import 'package:tap_code/pages/team/team_event_card.dart';
import 'package:tap_code/pages/team/team_inspector.dart';
import 'package:tap_code/pages/team/team_member_detail.dart';
import 'package:tap_code/pages/team/team_work_card.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/teams.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'test_now.dart';

class _StubApi extends Api {
  _StubApi() : super('http://fake', 'tok');

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => <String, Object?>{} as T;
}

class _StubSpace extends ServerSpace {
  _StubSpace(this.fake) : super(const Server(id: 'srv1', name: 'srv1', address: 'http://fake', token: 'tok'));

  final _StubApi fake;

  @override
  Api get api => fake;
}

Widget _wrap(Widget child, {bool dark = false}) => MaterialApp(
  home: TapTheme(
    dark: dark,
    colors: dark ? TapColors.dark : TapColors.light,
    shadows: dark ? TapShadows.dark : TapShadows.light,
    child: UiScale(touch: false, child: child),
  ),
);

TeamSummary _summary({List<TeamMember>? members}) => TeamSummary(
  id: 'team_1',
  name: '开发团队',
  projectId: 'proj_1',
  status: 'active',
  autoWorktree: false,
  createdAt: testNow - 3600 * 1000,
  updatedAt: testNow,
  members:
      members ??
      [
        const TeamMember(
          sessionId: 's_lead',
          role: 'leader',
          displayName: '统筹',
          agent: 'claude',
          sortOrder: 0,
          status: 'running',
          liveState: 'idle',
          useWorktree: false,
        ),
        const TeamMember(
          sessionId: 's_fe',
          role: 'member',
          displayName: '前端主力',
          agent: 'claude',
          sortOrder: 1,
          status: 'running',
          liveState: 'working',
          useWorktree: false,
          taskId: 't1',
          taskCode: 'T101',
          taskTitle: '显示任务最新进度与交接档',
        ),
      ],
  stats: const TeamStats(runningMembers: 2, totalTasks: 2, doneTasks: 0),
  lastSeq: 20,
  revision: 3,
);

void main() {
  final today = DateTime(2026, 12, 16, 10, 0);
  final at0811 = DateTime(2026, 12, 16, 8, 11).millisecondsSinceEpoch;
  final at0825 = DateTime(2026, 12, 16, 8, 25).millisecondsSinceEpoch;

  test('TeamTask.fromJson 正確解析 latestProgress 與 handoff 的正常值、null 與空字串', () {
    final full = TeamTask.fromJson({
      'id': 't1',
      'teamId': 'team_1',
      'code': 'T101',
      'title': '实现进度卡片',
      'status': 'running',
      'createdAt': at0811,
      'updatedAt': at0825,
      'latestProgress': {'text': '  已完成模型与去重逻辑  ', 'at': at0811},
      'handoff': {'firstLine': '  # T101 交接：模型已完成  ', 'modifiedAt': at0825},
    });
    expect(full.latestProgress, TeamTaskProgress(text: '已完成模型与去重逻辑', at: at0811));
    expect(full.handoff, TeamTaskHandoff(firstLine: '# T101 交接：模型已完成', modifiedAt: at0825));
    expect(full.handoff!.hasContent, isTrue);
    expect(taskShowsLatestProgress(full), isTrue);

    // null 與缺欄位：解析為 null。
    final missing = TeamTask.fromJson({
      'id': 't2',
      'teamId': 'team_1',
      'code': 'T102',
      'title': '无进度任务',
      'status': 'running',
      'createdAt': at0811,
      'updatedAt': at0811,
      'latestProgress': null,
      'handoff': null,
    });
    expect(missing.latestProgress, isNull);
    expect(missing.handoff, isNull);
    expect(taskShowsLatestProgress(missing), isFalse);

    // 空字串：latestProgress 視為 null；交接檔空檔 firstLine="" 視為無內容（hasContent == false）。
    final emptyStrings = TeamTask.fromJson({
      'id': 't3',
      'teamId': 'team_1',
      'code': 'T103',
      'title': '空内容任务',
      'status': 'running',
      'createdAt': at0811,
      'updatedAt': at0811,
      'latestProgress': {'text': '   ', 'at': at0811},
      'handoff': {'firstLine': '', 'modifiedAt': at0825},
    });
    expect(emptyStrings.latestProgress, isNull);
    expect(emptyStrings.handoff, isNotNull);
    expect(emptyStrings.handoff!.hasContent, isFalse);
    expect(emptyStrings.handoff!.modifiedAt, at0825);

    // firstLine 為空且無有效 modifiedAt：視為 null。
    final zeroHandoff = TeamTask.fromJson({
      'id': 't4',
      'teamId': 'team_1',
      'code': 'T104',
      'title': '无时间戳空交接',
      'status': 'running',
      'createdAt': at0811,
      'updatedAt': at0811,
      'handoff': {'firstLine': '', 'modifiedAt': 0},
    });
    expect(zeroHandoff.handoff, isNull);

    // 已完成與已取消任務不顯示進行中進度。
    final done = TeamTask.fromJson({
      'id': 't5',
      'teamId': 'team_1',
      'code': 'T105',
      'title': '已完成任务',
      'status': 'done',
      'createdAt': at0811,
      'updatedAt': at0825,
      'latestProgress': {'text': '上一次进度', 'at': at0811},
    });
    expect(done.latestProgress?.text, '上一次进度');
    expect(taskShowsLatestProgress(done), isFalse);
  });

  test('同一任務多筆 task_progress 在去重、增量合併與 teamSessionLayout 中皆只保留序號最大一筆', () {
    final evDispatch = TeamEvent(
      seq: 1,
      teamId: 'team_1',
      kind: 'dispatch',
      sessionId: 's_lead',
      taskId: 't1',
      createdAt: at0811,
      payload: {
        'taskCode': 'T101',
        'taskTitle': '实现进度卡片',
        'assignments': [
          {'code': 'T101', 'title': '实现进度卡片', 'sessionId': 's_fe'},
        ],
      },
    );
    final evP1 = TeamEvent(
      seq: 2,
      teamId: 'team_1',
      kind: 'task_progress',
      sessionId: 's_fe',
      taskId: 't1',
      createdAt: at0811,
      payload: {'text': '第一步进度', 'taskCode': 'T101', 'taskTitle': '实现进度卡片', 'status': 'running', 'progress': true},
    );
    final evOtherTask = TeamEvent(
      seq: 3,
      teamId: 'team_1',
      kind: 'task_progress',
      sessionId: 's_fe',
      taskId: 't2',
      createdAt: at0811,
      payload: {'text': '另一任务进度', 'taskCode': 'T102', 'taskTitle': '另一任务', 'status': 'running', 'progress': true},
    );
    final evP2 = TeamEvent(
      seq: 5,
      teamId: 'team_1',
      kind: 'task_progress',
      sessionId: 's_fe',
      taskId: 't1',
      createdAt: at0825,
      payload: {'text': '第二步最新进度', 'taskCode': 'T101', 'taskTitle': '实现进度卡片', 'status': 'running', 'progress': true},
    );
    final evReminder = TeamEvent(
      seq: 6,
      teamId: 'team_1',
      kind: 'system',
      sessionId: 's_fe',
      taskId: 't1',
      createdAt: at0825,
      payload: {'text': '已提醒「前端主力」汇报当前进度', 'heartbeatReminder': true},
    );

    final deduped = latestTaskProgressOnly([evDispatch, evP1, evOtherTask, evP2, evReminder]);
    expect(deduped.map((e) => e.seq).toList(), [1, 3, 5, 6]);

    // 增量合併：頁面已持有 seq 2，後續增量收到 seq 5 時自動移除 seq 2。
    final merged = mergeTeamEvents([evDispatch, evP1, evOtherTask], [evP2, evReminder]);
    expect(merged.map((e) => e.seq).toList(), [1, 3, 5, 6]);

    // teamSessionLayout：同任務多筆 task_progress 只進 card.log 最新一筆。
    final task1 = TeamTask(
      id: 't1',
      teamId: 'team_1',
      code: 'T101',
      title: '实现进度卡片',
      status: 'running',
      assigneeSessionId: 's_fe',
      createdAt: at0811,
      updatedAt: at0825,
      latestProgress: TeamTaskProgress(text: '第二步最新进度', at: at0825),
    );
    final layout = teamSessionLayout([evDispatch, evP1, evP2], {'t1': task1}, _summary());
    expect(layout.cards, hasLength(1));
    final progressLogs = layout.cards.single.log.where((e) => e.isTaskProgress).toList();
    expect(progressLogs, hasLength(1));
    expect(progressLogs.single.seq, 5);
    expect(teamWorkLogText(progressLogs.single), '进度：第二步最新进度');
  });

  testWidgets('TeamWorkCardView 顯示進行中任務的最新進度與交接檔，無進度／空檔／已完成不誤顯示', (tester) async {
    final summary = _summary();
    final runningTask = TeamTask(
      id: 't1',
      teamId: 'team_1',
      code: 'T101',
      title: '显示任务最新进度与交接档',
      status: 'running',
      assigneeSessionId: 's_fe',
      createdAt: at0811,
      updatedAt: at0825,
      latestProgress: TeamTaskProgress(text: '已完成模型解析，正在写界面', at: at0811),
      handoff: TeamTaskHandoff(firstLine: '# T101 交接：前端完成一半', modifiedAt: at0825),
    );
    final dispatch = TeamEvent(
      seq: 1,
      teamId: 'team_1',
      kind: 'dispatch',
      sessionId: 's_lead',
      taskId: 't1',
      createdAt: at0811,
      payload: {
        'taskCode': 'T101',
        'taskTitle': '显示任务最新进度与交接档',
        'assignments': [
          {'code': 'T101', 'title': '显示任务最新进度与交接档', 'sessionId': 's_fe'},
        ],
      },
    );
    final card = teamSessionLayout([dispatch], {'t1': runningTask}, summary).cards.single;

    await tester.pumpWidget(_wrap(TeamWorkCardView(card: card, member: summary.members[1], now: at0825, today: today)));
    expect(find.byKey(const ValueKey('work-card-progress:t1')), findsOneWidget);
    expect(find.textContaining('最新进度 08:11：已完成模型解析，正在写界面', findRichText: true), findsOneWidget);
    expect(find.byKey(const ValueKey('work-card-handoff:t1')), findsOneWidget);
    expect(find.textContaining('交接档最后更新 08:25：# T101 交接：前端完成一半', findRichText: true), findsOneWidget);

    // 空交接檔（firstLine == ""）且進行中任務：交接檔只寫時間不接空內容。
    final runningEmptyHandoff = TeamTask(
      id: 't1',
      teamId: 'team_1',
      code: 'T101',
      title: '显示任务最新进度与交接档',
      status: 'running',
      assigneeSessionId: 's_fe',
      createdAt: at0811,
      updatedAt: at0825,
      latestProgress: TeamTaskProgress(text: '进行中进度', at: at0811),
      handoff: TeamTaskHandoff(firstLine: '', modifiedAt: at0825),
    );
    final emptyHandoffCard = teamSessionLayout([dispatch], {'t1': runningEmptyHandoff}, summary).cards.single;
    await tester.pumpWidget(
      _wrap(TeamWorkCardView(card: emptyHandoffCard, member: summary.members[1], now: at0825, today: today)),
    );
    expect(find.text('交接档最后更新 08:25', findRichText: true), findsOneWidget);
    expect(find.textContaining('交接档最后更新 08:25：', findRichText: true), findsNothing);

    // 已完成任務：進度列與交接檔列一併隱藏。
    final doneWithHandoff = TeamTask(
      id: 't1',
      teamId: 'team_1',
      code: 'T101',
      title: '显示任务最新进度与交接档',
      status: 'done',
      assigneeSessionId: 's_fe',
      createdAt: at0811,
      updatedAt: at0825,
      latestProgress: TeamTaskProgress(text: '旧的进行中进度', at: at0811),
      handoff: TeamTaskHandoff(firstLine: '已完成摘要', modifiedAt: at0825),
    );
    final doneCard = teamSessionLayout([dispatch], {'t1': doneWithHandoff}, summary).cards.single;
    await tester.pumpWidget(
      _wrap(TeamWorkCardView(card: doneCard, member: summary.members[1], now: at0825, today: today)),
    );
    expect(find.byKey(const ValueKey('work-card-progress:t1')), findsNothing);
    expect(find.textContaining('旧的进行中进度', findRichText: true), findsNothing);
    expect(find.byKey(const ValueKey('work-card-handoff:t1')), findsNothing);
    expect(find.textContaining('交接档最后更新', findRichText: true), findsNothing);
  });

  testWidgets('右側欄任務卡與成員詳情顯示最新進度與交接檔', (tester) async {
    await withClock(Clock.fixed(today), () async {
      final api = _StubApi();
      final space = _StubSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(() {
        controller.dispose();
        space.dispose();
      });

      final summary = _summary();
      final tRunning = TeamTask(
        id: 't1',
        teamId: 'team_1',
        code: 'T101',
        title: '显示任务最新进度与交接档',
        status: 'running',
        assigneeSessionId: 's_fe',
        createdAt: at0811,
        updatedAt: at0825,
        latestProgress: TeamTaskProgress(text: '已接好卡片与详情页', at: at0811),
        handoff: TeamTaskHandoff(firstLine: '进度摘要第一行', modifiedAt: at0825),
      );
      final tEmpty = TeamTask(
        id: 't2',
        teamId: 'team_1',
        code: 'T102',
        title: '暂无进度任务',
        status: 'running',
        assigneeSessionId: 's_fe',
        createdAt: at0811,
        updatedAt: at0811,
      );

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 360,
            height: 700,
            child: TeamInspector(
              controller: controller,
              summary: summary,
              tasks: [tRunning, tEmpty],
              quota: const [],
              changes: null,
              changesError: null,
              loadingChanges: false,
              merging: false,
              wakingMembers: const {},
              taskActions: const {},
              canCancel: false,
              onClose: () {},
              onOpenSession: (_) {},
              onWakeMember: (_, {bool openAfter = false}) {},
              onRemoveMember: (_) {},
              onAddMember: () {},
              onLoadChanges: () {},
              onMergeBranches: (_, _) {},
              onStopTask: (_) {},
              onRetryTask: (_) {},
              onCancelTask: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('task-latest-progress:t1')), findsOneWidget);
      expect(find.textContaining('最新进度 08:11：已接好卡片与详情页', findRichText: true), findsOneWidget);
      expect(find.byKey(const ValueKey('task-handoff:t1')), findsOneWidget);
      expect(find.textContaining('交接档最后更新 08:25：进度摘要第一行', findRichText: true), findsOneWidget);
      expect(find.byKey(const ValueKey('task-latest-progress:t2')), findsNothing);
      expect(find.byKey(const ValueKey('task-handoff:t2')), findsNothing);

      // 成員詳情裡的目前任務。
      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 360,
            height: 700,
            child: TeamMemberDetail(
              member: summary.members[1],
              quota: const [],
              waking: false,
              currentTask: tRunning,
              today: today,
              onBack: () {},
              onOpenSession: (_) {},
              onWakeMember: (_, {bool openAfter = false}) {},
              onRemoveMember: (_) {},
              onSaveRolePrompt: (_) async {},
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('member-current-task-progress')), findsOneWidget);
      expect(find.textContaining('最新进度 08:11：已接好卡片与详情页', findRichText: true), findsOneWidget);
      expect(find.byKey(const ValueKey('member-current-task-handoff')), findsOneWidget);
      expect(find.textContaining('交接档最后更新 08:25：进度摘要第一行', findRichText: true), findsOneWidget);

      // TeamEventCard：task_progress 與系統心跳提醒皆可正常呈現。
      final progressEvent = TeamEvent(
        seq: 10,
        teamId: 'team_1',
        kind: 'task_progress',
        sessionId: 's_fe',
        taskId: 't1',
        createdAt: at0811,
        payload: {'text': '已接好卡片与详情页', 'taskCode': 'T101', 'taskTitle': '显示任务最新进度与交接档', 'status': 'running'},
      );
      final reminderEvent = TeamEvent(
        seq: 11,
        teamId: 'team_1',
        kind: 'system',
        sessionId: 's_fe',
        taskId: 't1',
        createdAt: at0825,
        payload: {'text': '已提醒「前端主力」汇报当前进度', 'heartbeatReminder': true},
      );
      await tester.pumpWidget(
        _wrap(
          ListView(
            children: [
              TeamEventCard(
                event: progressEvent,
                summary: summary,
                quota: const [],
                task: tRunning,
                showTaskActions: true,
                approving: null,
                taskAction: null,
                agent: 'claude',
                fieldAddons: null,
                onOpenSession: (_) {},
                onDecideApproval: null,
                onRetryTask: (_) {},
                onStopTask: (_) {},
                onReassignTask: (_, _) {},
              ),
              TeamEventCard(
                event: reminderEvent,
                summary: summary,
                quota: const [],
                task: tRunning,
                showTaskActions: false,
                approving: null,
                taskAction: null,
                agent: 'claude',
                fieldAddons: null,
                onOpenSession: (_) {},
                onDecideApproval: null,
                onRetryTask: (_) {},
                onStopTask: (_) {},
                onReassignTask: (_, _) {},
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      expect(find.text('最新进度 08:11'), findsOneWidget);
      expect(find.textContaining('交接档最后更新 08:25：进度摘要第一行', findRichText: true), findsOneWidget);
      expect(find.text('已提醒「前端主力」汇报当前进度'), findsOneWidget);
    });
  });

  test('改派與重試後：pending 與新派送尚未回報前不顯示舊進度；新回報與無 deliveredAt 的舊任務正常顯示', () {
    final at1000 = DateTime(2026, 12, 16, 10, 0).millisecondsSinceEpoch;
    final at1030 = DateTime(2026, 12, 16, 10, 30).millisecondsSinceEpoch;
    final at1045 = DateTime(2026, 12, 16, 10, 45).millisecondsSinceEpoch;

    // 改派後尚未送出（pending、deliveredAt 為 null）：不顯示上一位負責人的進度。
    final pendingReassigned = TeamTask.fromJson({
      'id': 't_re',
      'code': 'T05',
      'title': '修复登录页',
      'status': 'pending',
      'deliveredAt': null,
      'latestProgress': {'text': '正在改登录页', 'at': at1000},
    });
    expect(taskShowsLatestProgress(pendingReassigned), isFalse);

    // 已送出給新負責人（deliveredAt = 10:30），但 latestProgress 仍是 10:00 的舊進度：不顯示。
    final runningBeforeReport = TeamTask.fromJson({
      'id': 't_re',
      'code': 'T05',
      'title': '修复登录页',
      'status': 'running',
      'deliveredAt': at1030,
      'latestProgress': {'text': '正在改登录页', 'at': at1000},
    });
    expect(taskShowsLatestProgress(runningBeforeReport), isFalse);

    // 新負責人回報後（progress.at >= deliveredAt）：顯示新進度。
    final runningAfterReport = TeamTask.fromJson({
      'id': 't_re',
      'code': 'T05',
      'title': '修复登录页',
      'status': 'running',
      'deliveredAt': at1030,
      'latestProgress': {'text': '已接手并开始补测试', 'at': at1045},
    });
    expect(taskShowsLatestProgress(runningAfterReport), isTrue);

    // 與派送時間同一毫秒回報亦應顯示。
    final sameMs = TeamTask.fromJson({
      'id': 't_re',
      'code': 'T05',
      'title': '修复登录页',
      'status': 'running',
      'deliveredAt': at1030,
      'latestProgress': {'text': '刚开始处理', 'at': at1030},
    });
    expect(taskShowsLatestProgress(sameMs), isTrue);

    // 進行中但後端未帶 deliveredAt 的舊任務照舊顯示。
    final legacyRunning = TeamTask.fromJson({
      'id': 't_old',
      'code': 'T04',
      'title': '旧任务',
      'status': 'running',
      'latestProgress': {'text': '继续收尾', 'at': at1000},
    });
    expect(taskShowsLatestProgress(legacyRunning), isTrue);

    // 已完成與已取消任務不顯示交接檔列。
    final doneWithHandoff = TeamTask.fromJson({
      'id': 't_done',
      'code': 'T06',
      'title': '已完成任务',
      'status': 'done',
      'handoff': {'firstLine': '已完成交接', 'modifiedAt': at1045},
    });
    final cancelledWithHandoff = TeamTask.fromJson({
      'id': 't_cancel',
      'code': 'T07',
      'title': '已取消任务',
      'status': 'cancelled',
      'handoff': {'firstLine': '取消前交接', 'modifiedAt': at1045},
    });
    expect(taskShowsHandoff(doneWithHandoff), isFalse);
    expect(taskShowsHandoff(cancelledWithHandoff), isFalse);
    expect(taskShowsHandoff(runningAfterReport), isFalse);
  });

  test('latestTaskProgressOnly 無重複時直接回傳原列表，亂序到達、往前翻頁與空 taskId 皆正確', () {
    TeamEvent progress(int seq, String? taskId, String text) => TeamEvent(
      seq: seq,
      teamId: 'team_1',
      kind: 'task_progress',
      sessionId: 's_fe',
      taskId: taskId,
      createdAt: seq * 1000,
      payload: {'text': text},
    );

    // 無重複時直接回傳同一個實例（不配置新陣列）。
    final unique = [progress(1, 't1', '甲'), progress(2, 't2', '乙')];
    expect(identical(latestTaskProgressOnly(unique), unique), isTrue);

    // 亂序到達：較舊序號（seq=3）晚於較新序號（seq=5）抵達，仍只留 seq=5。
    final outOfOrder = mergeTeamEvents([progress(5, 't1', '较新进度')], [progress(3, 't1', '较旧进度')]);
    expect(outOfOrder.map((e) => e.seq).toList(), [5]);

    // 往前翻頁（beforeSeq 載入較早的一批事件）：舊的 task_progress 被過濾，不蓋過新進度。
    final olderPage = [progress(2, 't1', '第一阶段'), progress(4, 't2', '其他任务')];
    final current = [progress(8, 't1', '第三阶段')];
    final paged = mergeTeamEvents(current, olderPage);
    expect(paged.map((e) => (e.taskId, e.seq)).toList(), [('t2', 4), ('t1', 8)]);

    // 沒有 taskId 或空字串的 task_progress 彼此不去重。
    final noTaskId = [progress(1, null, '无任务1'), progress(2, '', '无任务2'), progress(3, null, '无任务3')];
    expect(identical(latestTaskProgressOnly(noTaskId), noTaskId), isTrue);
    expect(latestTaskProgressOnly(noTaskId).length, 3);
  });

  testWidgets('改派任務卡、已完成工作卡不顯示交接檔、成員詳情長進度與交接檔皆限制 2 行省略', (tester) async {
    final today = DateTime(2026, 12, 16, 11, 0);
    final at1000 = DateTime(2026, 12, 16, 10, 0).millisecondsSinceEpoch;
    final at1030 = DateTime(2026, 12, 16, 10, 30).millisecondsSinceEpoch;
    final at1045 = DateTime(2026, 12, 16, 10, 45).millisecondsSinceEpoch;
    final summary = _summary();

    final reassignedBeforeReport = TeamTask(
      id: 't_re',
      teamId: 'team_1',
      code: 'T201',
      title: '改派后的任务',
      assigneeSessionId: 's_fe',
      status: 'running',
      createdAt: at1000,
      updatedAt: at1030,
      deliveredAt: at1030,
      latestProgress: TeamTaskProgress(text: '上一位负责人的旧进度', at: at1000),
    );
    final doneWithHandoff = TeamTask(
      id: 't_done',
      teamId: 'team_1',
      code: 'T202',
      title: '已完成的任务',
      assigneeSessionId: 's_fe',
      status: 'done',
      createdAt: at1000,
      updatedAt: at1045,
      latestProgress: TeamTaskProgress(text: '完成前进度', at: at1030),
      handoff: TeamTaskHandoff(firstLine: '已完成任务的交接档首行', modifiedAt: at1045),
    );

    TeamWorkCard cardOf(TeamTask t, int seq) {
      final dispatch = TeamEvent(
        seq: seq,
        teamId: 'team_1',
        kind: 'dispatch',
        sessionId: 's_lead',
        taskId: t.id,
        createdAt: at1000,
        payload: {
          'taskCode': t.code,
          'taskTitle': t.title,
          'assignments': [
            {'code': t.code, 'title': t.title, 'sessionId': 's_fe'},
          ],
        },
      );
      return teamSessionLayout([dispatch], {t.id: t}, summary).cards.single;
    }

    await tester.pumpWidget(
      _wrap(
        ListView(
          children: [
            TeamWorkCardView(
              card: cardOf(reassignedBeforeReport, 1),
              member: summary.members[1],
              now: at1045,
              today: today,
            ),
            TeamWorkCardView(card: cardOf(doneWithHandoff, 2), member: summary.members[1], now: at1045, today: today),
          ],
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('work-card-progress:t_re')), findsNothing);
    expect(find.textContaining('上一位负责人的旧进度', findRichText: true), findsNothing);
    expect(find.byKey(const ValueKey('work-card-progress:t_done')), findsNothing);
    expect(find.byKey(const ValueKey('work-card-handoff:t_done')), findsNothing);

    // 成員詳情的長進度與長交接檔：限制 2 行並帶省略號。
    final longText = List.filled(16, '已完成长段进度说明并持续验证手机端两行截断表现').join('，');
    final longHandoff = List.filled(16, '交接档首行包含大量上下文与验证摘要说明').join('，');
    final longTask = TeamTask(
      id: 't_long',
      teamId: 'team_1',
      code: 'T203',
      title: '长文案测试任务',
      assigneeSessionId: 's_fe',
      status: 'running',
      createdAt: at1000,
      updatedAt: at1045,
      deliveredAt: at1030,
      latestProgress: TeamTaskProgress(text: longText, at: at1045),
      handoff: TeamTaskHandoff(firstLine: longHandoff, modifiedAt: at1045),
    );

    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 360,
          height: 700,
          child: TeamMemberDetail(
            member: summary.members[1],
            quota: const [],
            waking: false,
            currentTask: longTask,
            today: today,
            onBack: () {},
            onOpenSession: (_) {},
            onWakeMember: (_, {bool openAfter = false}) {},
            onRemoveMember: (_) {},
            onSaveRolePrompt: (_) async {},
          ),
        ),
      ),
    );
    await tester.pump();

    final progressWidget = tester.widget<Text>(find.byKey(const ValueKey('member-current-task-progress')));
    expect(progressWidget.maxLines, 2);
    expect(progressWidget.overflow, TextOverflow.ellipsis);

    final handoffText = tester.widget<Text>(
      find.descendant(of: find.byKey(const ValueKey('member-current-task-handoff')), matching: find.byType(Text)),
    );
    expect(handoffText.maxLines, 2);
    expect(handoffText.overflow, TextOverflow.ellipsis);
    expect(tester.takeException(), isNull);
  });
}
