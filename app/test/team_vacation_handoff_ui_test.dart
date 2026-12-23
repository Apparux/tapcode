// 成員休假分組預設折疊、交接包與交接詳情 Markdown 預覽渲染、最近交接詳情入口與休假提示折疊測試。
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, SelectionArea, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/steer.dart' show isLeaderSystemOnly;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_dashboard.dart' show DashboardRange, DashboardWindow;
import 'package:tap_code/logic/team_dashboard_blocks.dart';
import 'package:tap_code/logic/team_session.dart';
import 'package:tap_code/logic/transcript.dart' show UserItem;
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/pages/team/team_dashboard.dart' show DashboardLayout, dashboardMembersForTest;
import 'package:tap_code/pages/team/team_inspector.dart';
import 'package:tap_code/pages/team/team_lead.dart';
import 'package:tap_code/pages/team/team_leader_leave_sheet.dart';
import 'package:tap_code/pages/team/team_live.dart';
import 'package:tap_code/pages/team/team_member_detail.dart';
import 'package:tap_code/pages/team/team_member_menu.dart';
import 'package:tap_code/pages/team/team_member_options.dart' show clearTeamModelCaches;
import 'package:tap_code/pages/team/team_notice.dart';
import 'package:tap_code/pages/team/team_tap.dart' show TeamTap;
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/teams.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/pages/session/addon_field.dart' show AddonField;
import 'package:tap_code/ui/markdown.dart' show MarkdownView;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'test_now.dart';

class _TestApi extends Api {
  _TestApi() : super('http://fake', 'token');

  final requests = <(String method, String path, Object? body)>[];
  Map<String, Object?> detailJson = <String, Object?>{};
  final drafts = <String, Map<String, Object?>?>{'outbound': null, 'inbound': null};
  final termDetails = <String, Map<String, Object?>>{};

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    requests.add(('GET', path, null));
    if (path.startsWith('/agents/') && path.endsWith('/models')) {
      return {
        'models': [
          {
            'id': 'claude-opus-4',
            'name': 'Opus',
            'efforts': [
              {'id': 'high', 'description': '高'},
            ],
            'defaultEffort': 'high',
          },
        ],
        'default': {'model': 'claude-opus-4', 'effort': 'high'},
      } as T;
    }
    if (path.startsWith('/teams/team_1/leader-leave/drafts/current')) {
      final dir = Uri.parse('http://fake$path').queryParameters['direction'] ?? 'outbound';
      return {'draft': drafts[dir]} as T;
    }
    if (path.startsWith('/teams/team_1/leader-leave/')) {
      final termId = Uri.parse('http://fake$path').pathSegments.last;
      final hit = termDetails[termId];
      if (hit != null) return hit as T;
      return {
        'termId': termId,
        'phase': 'ended',
        'revision': 2,
        'leadershipEpoch': 3,
        'since': testNow - 7200000,
        'until': testNow - 3600000,
        'endedAt': testNow - 3600000,
        'primarySessionId': 's_lead',
        'deputySessionId': 's_deputy',
        'effectiveLeaderSessionId': 's_lead',
        'handoff': {
          'direction': 'inbound',
          'revision': 1,
          'asOfSeq': 20,
          'note': '## 交接标题\n\n- **重点项**已完成\n\n```dart\nfinal ok = true;\n```',
          'items': const [],
          'nextCursor': null,
          'compactSummary': {
            'status': 'available',
            'createdAt': testNow - 4000000,
            'turnsCovered': 6,
            'text': '### 压缩背景\n\n- 已完成**接口对齐**',
          },
        },
      } as T;
    }
    if (path.startsWith('/teams/team_1')) {
      return detailJson as T;
    }
    return <String, dynamic>{} as T;
  }

  @override
  Future<T> put<T>(String path, [Object? body]) async {
    requests.add(('PUT', path, body));
    return <String, dynamic>{} as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    requests.add(('POST', path, body));
    return <String, dynamic>{} as T;
  }
}

class _TestSpace extends ServerSpace {
  _TestSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 'token'));

  final _TestApi fake;

  @override
  Api get api => fake;

  void seed({
    required TeamSummary team,
    required List<Session> sessions,
    Map<String, dynamic> capabilities = const {'teamVacation': true, 'teamLeaderLeave': true, 'teamWatchdog': true},
  }) {
    loaded = true;
    projectsLoaded = true;
    link = Link.online;
    projects = [Project(id: team.projectId, name: 'Tap-Code', path: '/repo/Tap-Code')];
    this.sessions = sessions;
    teams = [team];
    this.capabilities = capabilities;
    notifyListeners();
  }
}

class _TestWorkspace extends Workspace {
  _TestWorkspace(this.space) : super(Servers(MemoryStore())) {
    space.addListener(notifyListeners);
  }

  final _TestSpace space;

  @override
  List<ServerSpace> get spaces => [space];

  @override
  List<ServerSpace> get groups => const [];

  @override
  void dispose() {
    space.removeListener(notifyListeners);
    super.dispose();
  }
}

Widget _app(Widget child, {bool mobile = false}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => UiScale(
    touch: mobile,
    child: TapThemeScope(brightness: Brightness.light, child: inner!),
  ),
  home: child,
);

Map<String, Object?> _memberJson({
  required String sessionId,
  required String displayName,
  String role = 'member',
  String? leadershipSeat,
  bool? isEffectiveLeader,
  int sortOrder = 1,
  String status = 'idle',
  Map<String, Object?>? vacation,
}) => {
  'sessionId': sessionId,
  'displayName': displayName,
  'role': role,
  'leadershipSeat': ?leadershipSeat,
  'isEffectiveLeader': ?isEffectiveLeader,
  'agent': 'claude',
  'sortOrder': sortOrder,
  'status': status,
  'state': status,
  'liveState': status,
  'rolePrompt': '负责模块开发',
  'vacation': ?vacation,
};

Map<String, Object?> _teamJson({
  int revision = 1,
  Map<String, Object?>? leaderVacation,
  String? lastLeaderTermId,
  List<Map<String, Object?>>? members,
  bool activeLeave = false,
}) {
  final effectiveLeaderId = activeLeave ? 's_deputy' : 's_lead';
  return {
    'id': 'team_1',
    'name': '开发组',
    'projectId': 'p_1',
    'status': 'active',
    'createdAt': testNow - 7200000,
    'updatedAt': testNow - 10000,
    'revision': revision,
    'leadershipEpoch': activeLeave ? 2 : 1,
    'primaryLeaderSessionId': 's_lead',
    'effectiveLeaderSessionId': effectiveLeaderId,
    if (activeLeave) 'actingLeader': {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'codex'},
    'leaderVacation': leaderVacation,
    'lastLeaderTermId': ?lastLeaderTermId,
    'members':
        members ??
        [
          _memberJson(
            sessionId: 's_lead',
            displayName: '统筹',
            role: activeLeave ? 'member' : 'leader',
            leadershipSeat: 'primary',
            isEffectiveLeader: !activeLeave,
            sortOrder: 0,
            status: 'idle',
          ),
          if (activeLeave)
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'leader',
              leadershipSeat: 'deputy',
              isEffectiveLeader: true,
              sortOrder: 1,
              status: 'running',
            ),
          _memberJson(sessionId: 's_front', displayName: '前端主力', sortOrder: 2, status: 'running'),
          _memberJson(
            sessionId: 's_back',
            displayName: '后端主力',
            sortOrder: 3,
            status: 'waiting_approval',
            vacation: {'since': testNow - 3600000, 'until': null},
          ),
          _memberJson(
            sessionId: 's_qa',
            displayName: '测试成员',
            sortOrder: 4,
            status: 'blocked',
            vacation: {'since': testNow - 1800000, 'until': testNow + 3600000},
          ),
        ],
    'stats': const {'totalTasks': 0, 'doneTasks': 0, 'runningTasks': 0, 'blockedTasks': 1, 'waitingApprovals': 1},
  };
}

Session _session(String id, String name, {String? teamId}) => Session.fromJson({
  'id': id,
  'projectId': 'p_1',
  'agent': 'claude',
  'status': 'running',
  'title': name,
  'createdAt': testNow - 3600000,
  'lastActivityAt': testNow - 10000,
  'seenAt': testNow,
  'teamId': ?teamId,
  'memberName': name,
});

void main() {
  setUp(() {
    clearTeamModelCaches();
    debugVacationNowMs = testNow;
    debugVacationUtcOffset = const Duration(hours: 8);
  });

  tearDown(() {
    clearTeamModelCaches();
    debugVacationNowMs = null;
    debugVacationUtcOffset = null;
  });

  group('純函式：休假分組、最近任期 ID 與系統交接包識別', () {
    test('splitTeamMembersByVacation 與 vacationGroupAlerts 正確區分在崗、一般休假與生效休假原統籌', () {
      final teamActiveLeave = TeamSummary.fromJson(
        _teamJson(
          activeLeave: true,
          leaderVacation: {
            'id': 'term_1',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 3600000,
            'until': testNow + 3600000,
            'deputySessionId': 's_deputy',
          },
        ),
      );
      final split = splitTeamMembersByVacation(teamActiveLeave.activeMembers, teamActiveLeave, canLeaderLeave: true);
      expect(split.onDuty.map((m) => m.sessionId).toList(), ['s_deputy', 's_front']);
      expect(split.onVacation.map((m) => m.sessionId).toList(), ['s_lead', 's_back', 's_qa']);

      // canLeaderLeave == false 時原統籌不歸入休假組。
      final splitLegacy = splitTeamMembersByVacation(
        teamActiveLeave.activeMembers,
        teamActiveLeave,
        canLeaderLeave: false,
      );
      expect(splitLegacy.onDuty.map((m) => m.sessionId).toList(), ['s_lead', 's_deputy', 's_front']);
      expect(splitLegacy.onVacation.map((m) => m.sessionId).toList(), ['s_back', 's_qa']);

      final alerts = vacationGroupAlerts(split.onVacation);
      expect(alerts.waitingApproval, 1);
      expect(alerts.blocked, 1);
      expect(alerts.total, 2);
      expect(alerts.destructive, isTrue);
      expect(vacationGroupSemanticsLabel(3, open: false, alertCount: 2), '已休假（3），已折叠，2 人需处理，点击展开');
      expect(vacationGroupSemanticsLabel(3, open: true, alertCount: 2), '已休假（3），已展开，点击收起');
    });

    test('TeamSummary 解析 lastLeaderTermId 並於 withServer 與 == 維持一致', () {
      final summary = TeamSummary.fromJson(_teamJson(lastLeaderTermId: 'term_last_9'));
      expect(summary.lastLeaderTermId, 'term_last_9');
      expect(summary.withServer('srv_a').lastLeaderTermId, 'term_last_9');

      final empty = TeamSummary.fromJson(_teamJson(lastLeaderTermId: '   '));
      expect(empty.lastLeaderTermId, isNull);
      expect(summary == empty, isFalse);
    });

    test('leaderPrompt／leaderTabOf／leaderRailLabel 正確識別系統交接包且不誤判使用者手打文字', () {
      const outbound =
          '[团队交接包 | 团队：开发组 (team_1) | 任期：term_1 | 方向：去程（休假交接） (outbound) | 版本：r1 | 快照 seq=12 | 分段：1/2]\n\n## 交接说明\n- 检查进度';
      final prompt = leaderPrompt(outbound);
      expect(prompt.kind, LeaderPromptKind.handoff);
      expect(prompt.label, '团队交接包（1/2）');
      expect(leaderTabOf(prompt), LeaderTab.chat);
      expect(leaderRailLabel(prompt, outbound), '团队交接包（1/2）');

      final item = teamHandoffNoticeItem(outbound);
      expect(item.result, '去程（休假交接）');
      expect(item.detail, '分段 1/2');

      // 回程無分段時
      const inbound = '[团队交接包 | 团队：开发组 (team_1) | 任期：term_1 | 方向：回程（销假归还） (inbound) | 版本：r2]\n正文';
      final inboundPrompt = leaderPrompt(inbound);
      expect(inboundPrompt.kind, LeaderPromptKind.handoff);
      expect(inboundPrompt.label, '团队交接包');
      expect(teamHandoffNoticeItem(inbound).result, '回程（销假归还）');
      expect(teamHandoffNoticeItem(inbound).detail, '版本 r2');

      // 使用者自己手打相同開頭不應識別為系統交接包。
      final typedPrompt = leaderPrompt(outbound, typed: (body) => body == outbound);
      expect(typedPrompt.kind, LeaderPromptKind.plain);
      expect(leaderRailText(outbound, typed: (body) => body == outbound), outbound);

      // isLeaderSystemOnly 納入系統交接包，手打時仍為 false。
      expect(isLeaderSystemOnly(outbound), isTrue);
      expect(isLeaderSystemOnly(outbound, typed: (body) => body == outbound), isFalse);
    });

    test('resolveMemberStatus 對休假生效原統籌顯示休假中狀態（即使 state.vacation 為空且 liveState 為 idle）', () {
      final teamActiveLeave = TeamSummary.fromJson(
        _teamJson(
          activeLeave: true,
          leaderVacation: {
            'id': 'term_1',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 3600000,
            'until': testNow + 3600000,
            'deputySessionId': 's_deputy',
          },
        ),
      );
      final primary = DashboardMember.fromJson({
        'sessionId': 's_lead',
        'displayName': '统筹',
        'role': 'member',
        'state': const {'liveState': 'idle'},
      });
      final st = resolveMemberStatus(primary, now: testNow, tz: 480, team: teamActiveLeave);
      expect(st.iconKind, 'vacation');
      expect(st.text, contains('休假中'));
      expect(st.vacationNote, isNull);
    });
  });

  group('R45：三處成員休假分組預設折疊、展開保留與警示提醒', () {
    testWidgets('左側欄：預設折疊顯示提醒、點擊展開並於輪詢刷新後保留、無休假不顯示標頭', (tester) async {
      tester.view.physicalSize = const Size(640, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final api = _TestApi();
      final space = _TestSpace(api);
      final team = TeamSummary.fromJson(
        _teamJson(
          activeLeave: true,
          leaderVacation: {
            'id': 'term_1',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 3600000,
            'until': testNow + 3600000,
            'deputySessionId': 's_deputy',
          },
        ),
      );
      space.seed(
        team: team,
        sessions: [
          _session('s_lead', '统筹', teamId: 'team_1'),
          _session('s_deputy', '临时统筹', teamId: 'team_1'),
          _session('s_front', '前端主力', teamId: 'team_1'),
          _session('s_back', '后端主力', teamId: 'team_1'),
          _session('s_qa', '测试成员', teamId: 'team_1'),
        ],
      );
      final workspace = _TestWorkspace(space);
      addTearDown(() {
        workspace.dispose();
        space.dispose();
      });

      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 280,
            height: 760,
            child: Sidebar(
              workspace: workspace,
              activeId: 's_deputy',
              activeTeamId: 'team_1',
              openIds: const {'s_deputy'},
              mobile: false,
              onSelect: (_) {},
              onSelectTeam: (_) {},
              onClose: () {},
              onNew: (_) {},
              onMissing: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 在崗成員可見，休假組預設折疊。
      expect(find.byKey(const ValueKey('team-member:team_1:s_deputy')), findsOneWidget);
      expect(find.byKey(const ValueKey('team-member:team_1:s_front')), findsOneWidget);
      expect(find.byKey(const ValueKey('team-member:team_1:s_lead')), findsNothing);
      expect(find.byKey(const ValueKey('team-member:team_1:s_back')), findsNothing);
      expect(find.byKey(const ValueKey('team-member:team_1:s_qa')), findsNothing);
      final groupHeader = find.byKey(const ValueKey('team-vacation-group:team_1'));
      expect(groupHeader, findsOneWidget);
      expect(find.text('已休假（3）'), findsOneWidget);
      // 折疊時顯示 2 位待批准／受阻提醒數量。
      expect(find.descendant(of: groupHeader, matching: find.text('2')), findsOneWidget);

      // 點擊展開後三位休假成員出現，且提醒數字收起。
      await tester.tap(groupHeader);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('team-member:team_1:s_lead')), findsOneWidget);
      expect(find.byKey(const ValueKey('team-member:team_1:s_back')), findsOneWidget);
      expect(find.byKey(const ValueKey('team-member:team_1:s_qa')), findsOneWidget);
      expect(find.descendant(of: groupHeader, matching: find.text('2')), findsNothing);

      // 模擬團隊摘要輪詢刷新（revision 推進）：展開狀態不得重置。
      space.putTeam(
        TeamSummary.fromJson(
          _teamJson(
            revision: 2,
            activeLeave: true,
            leaderVacation: {
              'id': 'term_1',
              'phase': 'active',
              'revision': 1,
              'since': testNow - 3600000,
              'until': testNow + 3600000,
              'deputySessionId': 's_deputy',
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('team-member:team_1:s_back')), findsOneWidget);

      // 無休假成員時不顯示分組標頭。
      space.putTeam(
        TeamSummary.fromJson(
          _teamJson(
            revision: 3,
            members: [
              _memberJson(sessionId: 's_lead', displayName: '统筹', role: 'leader', sortOrder: 0),
              _memberJson(sessionId: 's_front', displayName: '前端主力', sortOrder: 1),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('team-vacation-group:team_1')), findsNothing);
      expect(find.textContaining('已休假'), findsNothing);
    });

    testWidgets('右側欄「成员」：休假組預設折疊、點擊展開並在輪詢更新後保留', (tester) async {
      final api = _TestApi();
      final space = _TestSpace(api);
      final team = TeamSummary.fromJson(_teamJson());
      api.detailJson = _teamJson();
      space.seed(
        team: team,
        sessions: [
          _session('s_lead', '统筹', teamId: 'team_1'),
          _session('s_front', '前端主力', teamId: 'team_1'),
          _session('s_back', '后端主力', teamId: 'team_1'),
          _session('s_qa', '测试成员', teamId: 'team_1'),
        ],
      );
      final controller = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(() {
        controller.dispose();
        space.dispose();
      });

      Widget buildInspector(TeamSummary current) => _app(
        SizedBox(
          width: 340,
          height: 760,
          child: TeamInspector(
            controller: controller,
            summary: current,
            tasks: const [],
            quota: const [],
            changes: null,
            changesError: null,
            loadingChanges: false,
            merging: false,
            wakingMembers: const {},
            taskActions: const {},
            canCancel: true,
            canLeaderLeave: true,
            canVacation: true,
            tab: TeamInspectorTab.members,
            onTabChanged: (_) {},
            onClose: () {},
            onOpenSession: (_) {},
            onAddMember: () {},
            onWakeMember: (_, {openAfter = false}) {},
            onRemoveMember: (_) {},
            onLoadChanges: () {},
            onRetryTask: (_) {},
            onStopTask: (_) {},
            onCancelTask: (_) {},
            onMergeBranches: (_, _) {},
          ),
        ),
      );

      await tester.pumpWidget(buildInspector(team));
      await tester.pumpAndSettle();

      // 預設折疊：在崗可見、休假隱藏、分組列顯示提醒。
      expect(find.text('前端主力'), findsOneWidget);
      expect(find.text('后端主力'), findsNothing);
      final group = find.byKey(const ValueKey('inspector-vacation-group:team_1'));
      expect(group, findsOneWidget);
      expect(find.text('已休假（2）'), findsOneWidget);
      expect(find.descendant(of: group, matching: find.text('2')), findsOneWidget);

      await tester.tap(group);
      await tester.pumpAndSettle();
      expect(find.text('后端主力'), findsOneWidget);
      expect(find.text('测试成员'), findsOneWidget);

      // 輪詢刷新 summary 後展開狀態維持。
      final refreshed = TeamSummary.fromJson(_teamJson(revision: 2));
      space.putTeam(refreshed);
      await tester.pumpWidget(buildInspector(refreshed));
      await tester.pumpAndSettle();
      expect(find.text('后端主力'), findsOneWidget);
    });

    testWidgets('狀態列「团队现场」：休假組預設折疊、點擊展開且輪詢更新不重置', (tester) async {
      final api = _TestApi();
      final space = _TestSpace(api);
      final team = TeamSummary.fromJson(_teamJson());
      api.detailJson = _teamJson();
      space.seed(
        team: team,
        sessions: [
          _session('s_lead', '统筹', teamId: 'team_1'),
          _session('s_front', '前端主力', teamId: 'team_1'),
          _session('s_back', '后端主力', teamId: 'team_1'),
          _session('s_qa', '测试成员', teamId: 'team_1'),
        ],
      );
      late BuildContext hostCtx;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              hostCtx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final draft = TextEditingController();
      final focus = FocusNode();
      final lead = TeamLead(
        space: space,
        setup: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
        draft: draft,
        focus: focus,
        contextOf: () => hostCtx,
        onMissing: (_) {},
        reveal: (_) {},
        openInspector: (_, {verifyJob}) {},
      );
      addTearDown(() {
        lead.dispose();
        draft.dispose();
        focus.dispose();
        space.dispose();
      });

      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 340,
            height: 520,
            child: TeamLivePanel(lead: lead, close: () {}, onPending: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('前端主力'), findsOneWidget);
      expect(find.text('后端主力'), findsNothing);
      final group = find.byKey(const ValueKey('live-vacation-group:team_1'));
      expect(group, findsOneWidget);
      expect(find.text('已休假（2）'), findsOneWidget);
      expect(find.descendant(of: group, matching: find.text('2')), findsOneWidget);

      await tester.tap(group);
      await tester.pumpAndSettle();
      expect(find.text('后端主力'), findsOneWidget);
      expect(find.text('测试成员'), findsOneWidget);

      // 輪詢更新後維持展開。
      space.putTeam(TeamSummary.fromJson(_teamJson(revision: 2)));
      await tester.pumpAndSettle();
      expect(find.text('后端主力'), findsOneWidget);
    });

    testWidgets('面板「成员」（電腦表格與手機小卡）：休假分組預設折疊、各組獨立排序且排序與刷新保留展開狀態', (tester) async {
      final activeLeaveTeam = TeamSummary.fromJson(
        _teamJson(
          activeLeave: true,
          leaderVacation: {
            'id': 'term_dash',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 3600000,
            'until': testNow + 3600000,
            'deputySessionId': 's_deputy',
          },
        ),
      );
      List<DashboardMember> makeMembers({int extraDone = 0}) => [
        DashboardMember.fromJson({
          'sessionId': 's_lead',
          'displayName': '统筹',
          'role': 'member',
          'done': 10 + extraDone,
          'reworks': 0,
          'state': const {'liveState': 'idle'},
        }),
        DashboardMember.fromJson({
          'sessionId': 's_deputy',
          'displayName': '临时统筹',
          'role': 'leader',
          'done': 4,
          'reworks': 1,
          'state': const {'liveState': 'running'},
        }),
        DashboardMember.fromJson({
          'sessionId': 's_front',
          'displayName': '前端主力',
          'role': 'member',
          'done': 9,
          'reworks': 3,
          'state': const {'liveState': 'running'},
        }),
        DashboardMember.fromJson({
          'sessionId': 's_back',
          'displayName': '后端主力',
          'role': 'member',
          'done': 2,
          'reworks': 4,
          'state': {
            'liveState': 'waiting_approval',
            'vacation': {'since': testNow - 3600000, 'until': null},
          },
        }),
        DashboardMember.fromJson({
          'sessionId': 's_qa',
          'displayName': '测试成员',
          'role': 'member',
          'done': 7,
          'reworks': 1,
          'state': {
            'liveState': 'vacation',
            'vacation': {'since': testNow - 1800000, 'until': testNow + 3600000},
          },
        }),
      ];
      final window = DashboardWindow(
        range: DashboardRange.week,
        from: testNow - 7 * 86400000,
        to: testNow,
        bucket: 'day',
        tz: 480,
      );

      // 1. 電腦表格模式：在崗與已休假（含生效休假原統籌）分組，預設折疊並顯示折疊提醒。
      Widget buildDesktop(List<DashboardMember> list, TeamSummary team) => _app(
        SizedBox(
          width: 920,
          height: 640,
          child: DashboardLayout(
            width: 880,
            phone: false,
            child: SingleChildScrollView(
              child: dashboardMembersForTest(
                members: list,
                team: team,
                window: window,
                now: testNow,
                onOpenMember: (_) {},
              ),
            ),
          ),
        ),
      );

      await tester.pumpWidget(buildDesktop(makeMembers(), activeLeaveTeam));
      await tester.pumpAndSettle();

      expect(find.text('在岗（2）'), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-member-row:s_deputy')), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-member-row:s_front')), findsOneWidget);
      // 休假成員（含生效休假原統籌）預設折疊不可見。
      expect(find.byKey(const ValueKey('dashboard-member-row:s_lead')), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-member-row:s_back')), findsNothing);
      expect(find.byKey(const ValueKey('dashboard-member-row:s_qa')), findsNothing);
      final group = find.byKey(const ValueKey('dashboard-members-vacation-group'));
      expect(group, findsOneWidget);
      expect(find.text('已休假（3）'), findsOneWidget);
      expect(find.descendant(of: group, matching: find.text('1')), findsOneWidget);

      // 點擊展開後三位休假成員出現。
      await tester.tap(group);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('dashboard-member-row:s_lead')), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-member-row:s_back')), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-member-row:s_qa')), findsOneWidget);

      // 依「完成」降序排序：展開狀態保留，且在崗組與已休假組各自排序、互不混排！
      await tester.tap(find.byKey(const ValueKey('dashboard-member-sort:done')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('dashboard-member-row:s_back')), findsOneWidget);
      // 在崗組內：前端主力(9) 在 临时统筹(4) 之前。
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('dashboard-member-row:s_front'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('dashboard-member-row:s_deputy'))).dy),
      );
      // 已休假組整體仍在「已休假（3）」下方，組內：统筹(10) < 测试成员(7) < 后端主力(2)。
      final groupY = tester.getTopLeft(group).dy;
      final leadY = tester.getTopLeft(find.byKey(const ValueKey('dashboard-member-row:s_lead'))).dy;
      final qaY = tester.getTopLeft(find.byKey(const ValueKey('dashboard-member-row:s_qa'))).dy;
      final backY = tester.getTopLeft(find.byKey(const ValueKey('dashboard-member-row:s_back'))).dy;
      expect(groupY, lessThan(leadY));
      expect(leadY, lessThan(qaY));
      expect(qaY, lessThan(backY));

      // 資料刷新後展開狀態仍保留。
      await tester.pumpWidget(buildDesktop(makeMembers(extraDone: 1), activeLeaveTeam));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('dashboard-member-row:s_back')), findsOneWidget);
      // 展開後原統籌在面板表格內顯示休假中狀態（而非「空闲」）。
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('dashboard-member-row:s_lead')),
          matching: find.textContaining('休假中'),
        ),
        findsOneWidget,
      );

      // 跨團隊切換（team_1 -> null -> team_2）：新團隊維持預設折疊，不誤沿用 team_1 的展開狀態。
      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 920,
            height: 640,
            child: DashboardLayout(
              width: 880,
              phone: false,
              child: SingleChildScrollView(
                child: dashboardMembersForTest(
                  members: makeMembers(),
                  team: null,
                  window: window,
                  now: testNow,
                  onOpenMember: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final teamB = TeamSummary.fromJson({
        ..._teamJson(
          activeLeave: true,
          leaderVacation: {
            'id': 'term_dash_b',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 3600000,
            'until': testNow + 3600000,
            'deputySessionId': 's_deputy',
          },
        ),
        'id': 'team_2',
      });
      await tester.pumpWidget(buildDesktop(makeMembers(), teamB));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('dashboard-member-row:s_back')), findsNothing);

      // 2. 手機小卡模式（全新掛載）：同樣按在崗與已休假分組，預設折疊、點擊展開，排序保留展開。
      await tester.pumpWidget(
        _app(
          KeyedSubtree(
            key: const ValueKey('phone-fresh'),
            child: SizedBox(
              width: 390,
              height: 760,
              child: DashboardLayout(
                width: 354,
                phone: true,
                child: SingleChildScrollView(
                  child: dashboardMembersForTest(
                    members: makeMembers(),
                    team: activeLeaveTeam,
                    window: window,
                    now: testNow,
                    onOpenMember: (_) {},
                  ),
                ),
              ),
            ),
          ),
          mobile: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('在岗（2）'), findsOneWidget);
      expect(find.text('已休假（3）'), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-member-card:s_back')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('dashboard-members-vacation-group')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('dashboard-member-card:s_back')), findsOneWidget);
      expect(find.byKey(const ValueKey('dashboard-member-card:s_lead')), findsOneWidget);
    });
  });

  group('R47：交接說明編輯／預覽切換、交接詳情 Markdown 與最近交接入口', () {
    testWidgets('休假對話框：空內容顯示暂无内容可预览，非空渲染 MarkdownView 且切回保留原文與游標', (tester) async {
      final api = _TestApi();
      final space = _TestSpace(api);
      final team = TeamSummary.fromJson(_teamJson());
      api.detailJson = _teamJson();
      space.seed(
        team: team,
        sessions: [_session('s_lead', '统筹', teamId: 'team_1')],
      );
      final controller = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(() {
        controller.dispose();
        space.dispose();
      });

      late BuildContext hostCtx;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              hostCtx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      unawaited(
        showLeaderLeaveSheet(hostCtx, space: space, controller: controller, summary: team, onOpenSession: (_) {}),
      );
      await tester.pumpAndSettle();

      // 空白切換預覽：顯示「暂无内容可预览」。
      await tester.tap(find.byKey(const ValueKey('handoff-mode-preview')));
      await tester.pumpAndSettle();
      expect(find.text('暂无内容可预览'), findsOneWidget);
      expect(find.byType(MarkdownView), findsNothing);

      // 切回編輯輸入 Markdown 並將游標設在中間位置並聚焦輸入框。
      await tester.tap(find.byKey(const ValueKey('handoff-mode-edit')));
      await tester.pumpAndSettle();
      const sample = '# 交接计划\n\n- **重点**核对\n\n```dart\nprint(1);\n```';
      final field = tester.widget<AddonField>(find.byType(AddonField));
      field.focusNode!.requestFocus();
      await tester.pumpAndSettle();
      expect(field.focusNode!.hasFocus, isTrue);
      field.controller.value = const TextEditingValue(text: sample, selection: TextSelection.collapsed(offset: 6));
      await tester.pumpAndSettle();

      // 切到預覽：渲染 MarkdownView（codeBlockTools: true）並包 SelectionArea；隱藏輸入框已釋放焦點且被 ExcludeFocus 排除。
      await tester.tap(find.byKey(const ValueKey('handoff-mode-preview')));
      await tester.pumpAndSettle();
      expect(field.focusNode!.hasFocus, isFalse);
      final hiddenExclude = find.descendant(
        of: find.byType(Offstage, skipOffstage: false),
        matching: find.byType(ExcludeFocus, skipOffstage: false),
        skipOffstage: false,
      );
      expect(hiddenExclude, findsWidgets);
      expect(tester.widget<ExcludeFocus>(hiddenExclude.first).excluding, isTrue);
      final preview = find.byKey(const ValueKey('handoff-note-preview'));
      expect(preview, findsOneWidget);
      final mdFinder = find.descendant(of: preview, matching: find.byType(MarkdownView));
      expect(mdFinder, findsOneWidget);
      expect(tester.widget<MarkdownView>(mdFinder).codeBlockTools, isTrue);
      expect(find.descendant(of: preview, matching: find.byType(SelectionArea)), findsOneWidget);
      expect(find.text('交接计划', findRichText: true), findsOneWidget);

      // 切回編輯：完整保留草稿原文與游標位移 6。
      await tester.tap(find.byKey(const ValueKey('handoff-mode-edit')));
      await tester.pumpAndSettle();
      final fieldAfter = tester.widget<AddonField>(find.byType(AddonField));
      expect(fieldAfter.controller.text, sample);
      expect(fieldAfter.controller.selection, const TextSelection.collapsed(offset: 6));
    });

    testWidgets('銷假對話框：回程交接說明支援编辑／预览切換與 MarkdownView 渲染', (tester) async {
      final api = _TestApi();
      final space = _TestSpace(api);
      final team = TeamSummary.fromJson(
        _teamJson(
          activeLeave: true,
          leaderVacation: {
            'id': 'term_2',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 3600000,
            'until': null,
            'deputySessionId': 's_deputy',
          },
        ),
      );
      api.detailJson = _teamJson(activeLeave: true);
      api.drafts['inbound'] = {
        'id': 'draft_in_1',
        'direction': 'inbound',
        'state': 'ready',
        'revision': 1,
        'text': '## 回程总结\n\n- 已完成**联调**',
        'updatedAt': testNow,
      };
      space.seed(
        team: team,
        sessions: [
          _session('s_lead', '统筹', teamId: 'team_1'),
          _session('s_deputy', '临时统筹', teamId: 'team_1'),
        ],
      );
      final controller = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(() {
        controller.dispose();
        space.dispose();
      });

      late BuildContext hostCtx;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              hostCtx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      unawaited(showLeaderReturnSheet(hostCtx, controller: controller, summary: team, onOpenSession: (_) {}));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('handoff-mode-preview')));
      await tester.pumpAndSettle();
      final preview = find.byKey(const ValueKey('handoff-note-preview'));
      expect(find.descendant(of: preview, matching: find.byType(MarkdownView)), findsOneWidget);
      expect(find.text('回程总结', findRichText: true), findsOneWidget);
    });

    testWidgets('统筹交接详情：交接說明與最近壓縮摘要以 MarkdownView 渲染，且已結束歷史任期輪詢不被清空', (tester) async {
      final api = _TestApi();
      final space = _TestSpace(api);
      final team = TeamSummary.fromJson(_teamJson(lastLeaderTermId: 'term_done_1'));
      api.detailJson = _teamJson(lastLeaderTermId: 'term_done_1');
      space.seed(
        team: team,
        sessions: [_session('s_lead', '统筹', teamId: 'team_1')],
      );
      final controller = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(() {
        controller.dispose();
        space.dispose();
      });
      expect(controller.lastLeaderTermId, 'term_done_1');

      late BuildContext hostCtx;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              hostCtx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      unawaited(
        showLeaderHandoffDetailSheet(hostCtx, controller: controller, termId: 'term_done_1', onOpenSession: (_) {}),
      );
      await tester.pumpAndSettle();

      final noteBox = find.byKey(const ValueKey('handoff-detail-note-markdown'));
      final compactBox = find.byKey(const ValueKey('handoff-detail-compact-markdown'));
      expect(noteBox, findsOneWidget);
      expect(compactBox, findsOneWidget);
      final noteMd = tester.widget<MarkdownView>(find.descendant(of: noteBox, matching: find.byType(MarkdownView)));
      final compactMd = tester.widget<MarkdownView>(
        find.descendant(of: compactBox, matching: find.byType(MarkdownView)),
      );
      expect(noteMd.codeBlockTools, isTrue);
      expect(noteMd.shrinkWrap, isTrue);
      expect(compactMd.codeBlockTools, isTrue);
      expect(compactMd.shrinkWrap, isTrue);

      // 休假已結束（leaderVacation == null）下收到輪詢摘要：歷史交接詳情維持顯示，不清空成「该任期已结束」。
      space.putTeam(TeamSummary.fromJson(_teamJson(revision: 2, lastLeaderTermId: 'term_done_1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('handoff-detail-note-markdown')), findsOneWidget);
      expect(find.text('该任期已结束'), findsNothing);
    });

    testWidgets('原統籌詳情與右鍵選單：休假結束後有最近任期 ID 時顯示查看最近交接详情入口', (tester) async {
      final team = TeamSummary.fromJson(_teamJson(lastLeaderTermId: 'term_prev_7'));
      final leader = team.primaryLeader!;
      String? openedTerm;

      // 1. 右鍵選單項目
      final entries = teamMemberMenuEntries(
        team: team,
        member: leader,
        session: _session('s_lead', '统筹', teamId: 'team_1'),
        activeId: 's_lead',
        capabilities: const {'teamLeaderLeave': true},
        onEnterSession: () {},
        onOpenLeaderLeave: () {},
        onOpenLeaderHandoffDetail: (id) => openedTerm = id,
      );
      final recentEntry = entries.where((e) => e.id == 'team-leader-recent-handoff').firstOrNull;
      expect(recentEntry, isNotNull);
      expect(recentEntry!.label, '查看最近交接详情…');
      await recentEntry.run!();
      expect(openedTerm, 'term_prev_7');

      // 無最近任期時不顯示
      final noTermTeam = TeamSummary.fromJson(_teamJson());
      final entriesNone = teamMemberMenuEntries(
        team: noTermTeam,
        member: noTermTeam.primaryLeader!,
        session: _session('s_lead', '统筹', teamId: 'team_1'),
        activeId: 's_lead',
        capabilities: const {'teamLeaderLeave': true},
        onEnterSession: () {},
        onOpenLeaderLeave: () {},
        onOpenLeaderHandoffDetail: (_) {},
      );
      expect(entriesNone.where((e) => e.id == 'team-leader-recent-handoff'), isEmpty);

      // 2. 成員詳情頁按鈕
      openedTerm = null;
      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 360,
            height: 760,
            child: TeamMemberDetail(
              member: leader,
              quota: const [],
              waking: false,
              teamSummary: team,
              lastLeaderTermId: 'term_prev_7',
              canLeaderLeave: true,
              onBack: () {},
              onOpenSession: (_) {},
              onWakeMember: (_, {openAfter = false}) {},
              onRemoveMember: (_) {},
              onSaveRolePrompt: (_) async {},
              onOpenLeaderLeave: () {},
              onOpenLeaderHandoffDetail: (id) => openedTerm = id,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('member-recent-handoff-detail')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('查看最近交接详情'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('member-recent-handoff-detail')));
      await tester.pumpAndSettle();
      expect(openedTerm, 'term_prev_7');
    });

    testWidgets('對話時間線交接包：系統交接包渲染為可展開 MarkdownView 的 TeamNoticeCard', (tester) async {
      final api = _TestApi();
      final space = _TestSpace(api);
      final team = TeamSummary.fromJson(_teamJson());
      api.detailJson = _teamJson();
      space.seed(
        team: team,
        sessions: [_session('s_lead', '统筹', teamId: 'team_1')],
      );
      late BuildContext hostCtx;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              hostCtx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final draft = TextEditingController();
      final focus = FocusNode();
      final lead = TeamLead(
        space: space,
        setup: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
        draft: draft,
        focus: focus,
        contextOf: () => hostCtx,
        onMissing: (_) {},
        reveal: (_) {},
        openInspector: (_, {verifyJob}) {},
      );
      addTearDown(() {
        lead.dispose();
        draft.dispose();
        focus.dispose();
        space.dispose();
      });

      const handoffBody =
          '[团队交接包 | 团队：开发组 (team_1) | 任期：term_1 | 方向：去程（休假交接） (outbound) | 版本：r1 | 快照 seq=8 | 分段：1/2]\n\n### 任务概览\n\n- **T655** 进行中';
      final userView = lead.userItem(UserItem(key: 'u_1', text: handoffBody, at: testNow));
      expect(userView, isNotNull);
      expect(userView!.replace, isA<TeamNoticeCard>());
      expect(lead.railText(handoffBody, testNow), '团队交接包（1/2）');

      await tester.pumpWidget(_app(Padding(padding: const EdgeInsets.all(12), child: userView.replace!)));
      await tester.pumpAndSettle();

      // 預設原文收合，顯示標題、來源與摘要列。
      expect(find.textContaining('团队交接包', findRichText: true), findsOneWidget);
      expect(find.textContaining('团队发送', findRichText: true), findsOneWidget);
      expect(find.textContaining('Tap-Code', findRichText: true), findsNothing);
      expect(find.textContaining('去程（休假交接）', findRichText: true), findsOneWidget);
      expect(find.textContaining('分段 1/2', findRichText: true), findsOneWidget);
      expect(find.byType(MarkdownView), findsNothing);

      // 點擊「原文」展開 MarkdownView 全文。
      await tester.tap(find.text('原文'));
      await tester.pumpAndSettle();
      final mdFinder = find.byType(MarkdownView);
      expect(mdFinder, findsOneWidget);
      expect(tester.widget<MarkdownView>(mdFinder).codeBlockTools, isTrue);
      expect(find.text('任务概览', findRichText: true), findsOneWidget);
    });
  });

  group('R47：TeamLeaderLeaveBanner 正常代理預設折疊、點擊展開與異常自動展開', () {
    testWidgets('正常代理當值預設折疊，點擊展開並可再收起，切換任期 ID 重新預設折疊', (tester) async {
      final activeTeam = TeamSummary.fromJson(
        _teamJson(
          activeLeave: true,
          leaderVacation: {
            'id': 'term_a',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 3600000,
            'until': testNow + 7200000,
            'deputySessionId': 's_deputy',
          },
        ),
      );
      await tester.pumpWidget(
        _app(
          TeamLeaderLeaveBanner(
            summary: activeTeam,
            canLeaderLeave: true,
            onOpenReturn: () {},
            onOpenDetail: (_) {},
            onOpenSession: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 預設折疊：單行標題可見，副標題與按鈕列隱藏。
      expect(find.textContaining('休假中，由临时统筹代理 · '), findsOneWidget);
      expect(find.text('当前由临时统筹当值处理团队协作。'), findsNothing);
      expect(find.text('销假'), findsNothing);
      expect(find.text('查看交接详情'), findsNothing);
      expect(find.text('查看原统筹会话'), findsNothing);

      // 點擊展開後顯示副標題與操作按鈕列，且標題按鈕排除子節點重複讀屏並將副標題併入無障礙標籤。
      await tester.tap(find.byKey(const ValueKey('leader-leave-banner-toggle')));
      await tester.pumpAndSettle();
      final expandedToggle = tester.widget<TeamTap>(find.byKey(const ValueKey('leader-leave-banner-toggle')));
      expect(expandedToggle.excludeSemantics, isTrue);
      expect(expandedToggle.label, contains('当前由临时统筹当值处理团队协作。'));
      expect(expandedToggle.label, endsWith('已展开，点击收起'));
      expect(find.text('当前由临时统筹当值处理团队协作。'), findsOneWidget);
      expect(find.text('销假'), findsOneWidget);
      expect(find.text('查看交接详情'), findsOneWidget);
      expect(find.text('查看原统筹会话'), findsOneWidget);

      // 同一任期輪詢刷新仍保持展開。
      final sameTermRefreshed = TeamSummary.fromJson(
        _teamJson(
          revision: 2,
          activeLeave: true,
          leaderVacation: {
            'id': 'term_a',
            'phase': 'active',
            'revision': 2,
            'since': testNow - 3600000,
            'until': testNow + 7200000,
            'deputySessionId': 's_deputy',
          },
        ),
      );
      await tester.pumpWidget(
        _app(
          TeamLeaderLeaveBanner(
            summary: sameTermRefreshed,
            canLeaderLeave: true,
            onOpenReturn: () {},
            onOpenDetail: (_) {},
            onOpenSession: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('销假'), findsOneWidget);

      // 再點擊收起。
      await tester.tap(find.byKey(const ValueKey('leader-leave-banner-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('销假'), findsNothing);

      // 先展開 term_a，再換到新任期 term_b：重新預設折疊。
      await tester.tap(find.byKey(const ValueKey('leader-leave-banner-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('销假'), findsOneWidget);

      final nextTerm = TeamSummary.fromJson(
        _teamJson(
          revision: 3,
          activeLeave: true,
          leaderVacation: {
            'id': 'term_b',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 1000,
            'until': null,
            'deputySessionId': 's_deputy',
          },
        ),
      );
      await tester.pumpWidget(
        _app(
          TeamLeaderLeaveBanner(
            summary: nextTerm,
            canLeaderLeave: true,
            onOpenReturn: () {},
            onOpenDetail: (_) {},
            onOpenSession: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('销假'), findsNothing);
      expect(find.text('休假中，由临时统筹代理 · 需手动销假'), findsOneWidget);
    });

    testWidgets('交接中（handingOver／returning）與到期忙碌未歸（overdue）自動展開；全員休假折疊時緊湊合併', (tester) async {
      // 1. handingOver 自動展開
      final handingOver = TeamSummary.fromJson(
        _teamJson(
          leaderVacation: {
            'id': 'term_h',
            'phase': 'handingOver',
            'revision': 1,
            'since': testNow - 1000,
            'until': null,
            'deputySessionId': 's_deputy',
          },
        ),
      );
      await tester.pumpWidget(
        _app(TeamLeaderLeaveBanner(summary: handingOver, canLeaderLeave: true, onOpenDetail: (_) {})),
      );
      await tester.pumpAndSettle();
      expect(find.text('正在交接 · 等待临时统筹确认接任'), findsOneWidget);
      expect(find.text('查看交接详情'), findsOneWidget);
      expect(find.byKey(const ValueKey('leader-leave-banner-toggle')), findsNothing);

      // 2. overdue 自動展開
      final overdueTeam = TeamSummary.fromJson(
        _teamJson(
          activeLeave: true,
          leaderVacation: {
            'id': 'term_o',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 7200000,
            'until': testNow - 60000,
            'deputySessionId': 's_deputy',
          },
        ),
      );
      await tester.pumpWidget(
        _app(
          TeamLeaderLeaveBanner(
            summary: overdueTeam,
            canLeaderLeave: true,
            onOpenReturn: () {},
            onOpenDetail: (_) {},
            onOpenSession: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(leaderReturnOverdueBusyText), findsOneWidget);
      expect(find.text('重试销假'), findsOneWidget);
      expect(find.text('进入临时统筹会话'), findsOneWidget);

      // 3. 正常代理 + 全員休假折疊時合併在同一個 leader-leave-banner 內。
      final allOffTeam = TeamSummary.fromJson(
        _teamJson(
          activeLeave: true,
          leaderVacation: {
            'id': 'term_all',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 1000,
            'until': null,
            'deputySessionId': 's_deputy',
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
              sortOrder: 0,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'leader',
              leadershipSeat: 'deputy',
              isEffectiveLeader: true,
              sortOrder: 1,
            ),
            _memberJson(
              sessionId: 's_back',
              displayName: '后端主力',
              sortOrder: 2,
              vacation: {'since': testNow - 3600000, 'until': null},
            ),
          ],
        ),
      );
      await tester.pumpWidget(
        _app(
          TeamLeaderLeaveBanner(summary: allOffTeam, canLeaderLeave: true, onOpenReturn: () {}, onOpenDetail: (_) {}),
        ),
      );
      await tester.pumpAndSettle();
      final banner = find.byKey(const ValueKey('leader-leave-banner'));
      expect(
        find.descendant(of: banner, matching: find.byKey(const ValueKey('all-members-vacation-banner'))),
        findsOneWidget,
      );
      expect(find.text(teamAllMembersOnVacationText), findsOneWidget);
      expect(find.text('销假'), findsNothing);
    });
  });
}
