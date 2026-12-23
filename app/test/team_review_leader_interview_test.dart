// 成員單獨評價原統籌與臨時統籌、評價後反思訪談、驗證小卡即時遞增用時與預設統籌角色說明測試。
import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, SelectionArea, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_member_detail.dart';
import 'package:tap_code/logic/team_session.dart' show LeaderTab;
import 'package:tap_code/pages/team/team_inspector.dart';
import 'package:tap_code/pages/team/team_lead.dart';
import 'package:tap_code/pages/team/team_member_options.dart' show clearTeamModelCaches;
import 'package:tap_code/pages/team/team_member_reviews.dart';
import 'package:tap_code/pages/team/team_verify.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/teams.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/pages/session/addon_field.dart' show AddonField;
import 'package:tap_code/ui/markdown.dart' show MarkdownView;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'test_now.dart';

class _ReviewTestApi extends Api {
  _ReviewTestApi() : super('http://fake', 'token');

  final requests = <(String method, String path, Object? body)>[];
  final postWaits = <(String path, Duration wait)>[];
  Map<String, Object?> detailJson = <String, Object?>{};
  final reviewsByMember = <String, Map<String, Object?>>{};
  Map<String, Object?> Function(Map<String, Object?> body)? onRequestLeader;
  Map<String, Object?> Function(Map<String, Object?> body)? onInterview;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    requests.add(('GET', path, null));
    if (path.startsWith('/teams/team_1/reviews')) {
      final member = Uri.parse('http://fake$path').queryParameters['member'] ?? '';
      return (reviewsByMember[member] ?? {'reviews': const [], 'interviews': const []}) as T;
    }
    if (path.startsWith('/teams/team_1')) {
      return detailJson as T;
    }
    return <String, Object?>{} as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    final map = ((body as Map?) ?? const {}).cast<String, Object?>();
    requests.add(('POST', path, Map<String, Object?>.from(map)));
    postWaits.add((path, wait));
    if (path == '/teams/team_1/reviews/request-leader') {
      if (onRequestLeader != null) return onRequestLeader!(map) as T;
      return {
        'reviewerSessionId': map['reviewerSessionId'],
        'targetSessionId': map['targetSessionId'],
        'targetRole': map['termId'] == null ? 'leader' : 'acting_leader',
        'termId': map['termId'],
        'targetName': map['termId'] == null ? '统筹' : '临时统筹',
        'requestId': 'req_leader_1',
        'requestedAt': testNow,
      } as T;
    }
    if (path == '/teams/team_1/reviews/interview') {
      if (onInterview != null) return onInterview!(map) as T;
      return {
        'id': 'iv_new',
        'targetSessionId': map['targetSessionId'],
        'targetRole': 'member',
        'reviewIds': map['reviewIds'],
        'question': map['question'] ?? '请针对评价指出的优点与不足分析原因，并提出后续具体改进做法。',
        'status': 'pending',
        'replyText': null,
        'createdAt': testNow,
        'repliedAt': null,
      } as T;
    }
    return <String, Object?>{} as T;
  }
}

class _ReviewTestSpace extends ServerSpace {
  _ReviewTestSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 'token'));

  final _ReviewTestApi fake;

  @override
  Api get api => fake;
}

ServerSpace _makeSpace(
  _ReviewTestApi api, {
  bool teamReviews = true,
  bool teamLeaderReviews = true,
  bool teamReviewInterviews = true,
  bool teamLeaderLeave = true,
}) {
  final space = _ReviewTestSpace(api);
  space.capabilities = {
    'teams': true,
    'teamReviews': teamReviews,
    'teamLeaderReviews': teamLeaderReviews,
    'teamReviewInterviews': teamReviewInterviews,
    'teamLeaderLeave': teamLeaderLeave,
  };
  return space;
}

Map<String, Object?> _memberJson({
  required String sessionId,
  required String displayName,
  String role = 'member',
  int sortOrder = 1,
  String liveState = 'idle',
  String? leadershipSeat,
  bool leadershipSeatArchived = false,
  bool isEffectiveLeader = false,
  Map<String, Object?>? latestReview,
  double? averageScore,
  int reviewCount = 0,
  bool pendingReview = false,
  int? pendingReviewAt,
  List<Map<String, Object?>> pendingLeaderReviews = const [],
}) => {
  'sessionId': sessionId,
  'displayName': displayName,
  'role': role,
  'useWorktree': role == 'member',
  'sortOrder': sortOrder,
  'agent': 'claude',
  'status': liveState == 'standby' ? 'standby' : 'running',
  'liveState': liveState,
  'pendingApprovals': 0,
  'queueLength': 0,
  'leadershipSeat': leadershipSeat,
  'leadershipSeatArchived': leadershipSeatArchived,
  'isEffectiveLeader': isEffectiveLeader,
  'latestReview': latestReview,
  'averageScore': averageScore,
  'reviewCount': reviewCount,
  'pendingReview': pendingReview,
  'pendingReviewAt': ?pendingReviewAt,
  if (pendingLeaderReviews.isNotEmpty) 'pendingLeaderReviews': pendingLeaderReviews,
};

Map<String, Object?> _detailJson({
  required List<Map<String, Object?>> members,
  List<Map<String, Object?>> reviewableLeaders = const [],
  Map<String, Object?>? leaderVacation,
  Map<String, Object?>? actingLeader,
  String primaryLeaderSessionId = 's_lead',
  String? effectiveLeaderSessionId = 's_lead',
  int revision = 1,
}) => {
  'id': 'team_1',
  'name': '开发组',
  'projectId': 'p_1',
  'autoWorktree': true,
  'status': 'active',
  'createdAt': testNow - 86400000,
  'updatedAt': testNow,
  'lastSeq': 10,
  'revision': revision,
  'leadershipEpoch': 2,
  'primaryLeaderSessionId': primaryLeaderSessionId,
  'effectiveLeaderSessionId': effectiveLeaderSessionId,
  'actingLeader': actingLeader,
  'leaderVacation': leaderVacation,
  'reviewableLeaders': reviewableLeaders,
  'members': members,
  'stats': {
    'totalTasks': 2,
    'doneTasks': 1,
    'runningMembers': 1,
    'waitingApprovals': 0,
    'blockedTasks': 0,
    'unmergedBranches': 0,
  },
  'tasks': const [],
  'events': const [],
  'hasOlder': false,
};

Widget _app(Widget child, {bool mobile = false}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => UiScale(
    touch: mobile,
    child: TapThemeScope(brightness: Brightness.light, child: inner!),
  ),
  home: child,
);

void _setViewport(WidgetTester tester, {Size size = const Size(1280, 860)}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Widget _inspectorHost(TeamController controller, {ValueChanged<String>? onOpenSession}) => ListenableBuilder(
  listenable: controller,
  builder: (context, _) => TeamInspector(
    summary: controller.summary!,
    controller: controller,
    quota: const [],
    tasks: const [],
    changes: null,
    changesError: null,
    loadingChanges: false,
    merging: false,
    wakingMembers: const {},
    taskActions: const {},
    onClose: () {},
    onOpenSession: onOpenSession ?? (_) {},
    onWakeMember: (_, {openAfter = false}) {},
    onRetryTask: (_) {},
    onStopTask: (_) {},
    onCancelTask: (_) {},
    canCancel: false,
    onAddMember: () {},
    onRemoveMember: (_) {},
    onLoadChanges: () {},
    onMergeBranches: (_, _) {},
    canReview: controller.space.capabilities['teamReviews'] == true,
    canLeaderLeave: controller.space.capabilities['teamLeaderLeave'] == true,
    tab: TeamInspectorTab.members,
    onTabChanged: (_) {},
    onRequestReviews: ({member}) async {},
  ),
);

void main() {
  tearDown(clearTeamModelCaches);

  group('R48 與 R46 模型與純函式', () {
    test('teamLeaderRolePrompt 更新為含原生提問工具說明的新措辭並套用於全部模板', () {
      expect(teamLeaderRolePrompt, '负责拆分需求、分派任务并验收成员的结果。需要用户决定时，调用原生提问工具发起 2–4 个选项的提问卡（推荐项放第一个），确认后再动手。');
      for (final tpl in teamTemplates) {
        expect(tpl.members.first.rolePrompt, teamLeaderRolePrompt);
      }
    });

    test('TeamSummary.reviewableLeaders、TeamMember.pendingLeaderReviews 與預設選擇邏輯', () {
      final summary = TeamSummary.fromJson(
        _detailJson(
          effectiveLeaderSessionId: 's_deputy',
          actingLeader: {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'claude', 'termId': 'term_2'},
          leaderVacation: {
            'id': 'term_2',
            'phase': 'active',
            'revision': 2,
            'since': testNow - 3600000,
            'until': testNow + 3600000,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          reviewableLeaders: [
            {
              'sessionId': 's_lead',
              'displayName': '统筹',
              'role': 'leader',
              'termId': null,
              'activeDuty': false,
              'endedAt': null,
            },
            {
              'sessionId': 's_deputy',
              'displayName': '临时统筹',
              'role': 'acting_leader',
              'termId': 'term_2',
              'activeDuty': true,
              'endedAt': null,
            },
            {
              'sessionId': 's_old_deputy',
              'displayName': '上任代理',
              'role': 'acting_leader',
              'termId': 'term_1',
              'activeDuty': false,
              'endedAt': testNow - 7200000,
            },
          ],
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              sortOrder: 0,
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
              averageScore: 91.5,
              reviewCount: 2,
              latestReview: {
                'score': 93,
                'comment': '拆解清晰',
                'createdAt': testNow - 60000,
                'reviewerName': '前端主力',
                'reviewerSessionId': 's_fe',
              },
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'acting_leader',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: true,
            ),
            _memberJson(
              sessionId: 's_fe',
              displayName: '前端主力',
              sortOrder: 2,
              pendingLeaderReviews: [
                {
                  'targetSessionId': 's_deputy',
                  'targetName': '临时统筹',
                  'targetRole': 'acting_leader',
                  'termId': 'term_2',
                  'requestId': 'req_1',
                  'requestedAt': testNow - 10000,
                },
              ],
            ),
          ],
        ),
      );

      expect(summary.reviewableLeaders, hasLength(3));
      expect(defaultReviewableLeader(summary.reviewableLeaders, summary)?.sessionId, 's_deputy');

      final fe = summary.memberBySession('s_fe')!;
      expect(fe.pendingLeaderReviews, hasLength(1));
      expect(hasPendingLeaderReviewFor(fe, summary.reviewableLeaders[1]), isTrue);
      expect(hasPendingLeaderReviewFor(fe, summary.reviewableLeaders[0]), isFalse);

      final lead = summary.memberBySession('s_lead')!;
      expect(lead.latestReview?.reviewerName, '前端主力');
      expect(lead.latestReview?.reviewerSessionId, 's_fe');
      expect(reviewInterviewUnavailableReason(lead, summary), '原统筹休假中，请待销假回归后再发起反思访谈');
      expect(reviewInterviewUnavailableReason(summary.memberBySession('s_deputy')!, summary), isNull);
      expect(reviewInterviewUnavailableReason(fe, summary), isNull);

      expect(reviewableLeaderOptionLabel(summary.reviewableLeaders[0], summary: summary), (
        title: '原统筹',
        status: '休假中',
      ));
      expect(reviewableLeaderOptionLabel(summary.reviewableLeaders[1], summary: summary), (
        title: '临时统筹',
        status: '当值中',
      ));
      expect(reviewableLeaderOptionLabel(summary.reviewableLeaders[2], summary: summary), (
        title: '临时统筹 · 上任代理',
        status: '已卸任',
      ));
    });
  });

  group('R46 成員單獨評價統籌與統籌評價展示', () {
    testWidgets('無 teamLeaderReviews 與 teamReviewInterviews 能力旗標時隱藏新區塊', (tester) async {
      _setViewport(tester);
      final api = _ReviewTestApi()
        ..detailJson = _detailJson(
          reviewableLeaders: [
            {'sessionId': 's_lead', 'displayName': '统筹', 'role': 'leader', 'activeDuty': true},
          ],
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              sortOrder: 0,
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
              averageScore: 90,
              reviewCount: 1,
            ),
            _memberJson(
              sessionId: 's_fe',
              displayName: '前端主力',
              sortOrder: 1,
              averageScore: 88,
              reviewCount: 1,
              latestReview: {'score': 88, 'comment': '交付稳定', 'createdAt': testNow - 60000},
            ),
          ],
        );
      api.reviewsByMember['s_fe'] = {
        'reviews': [
          {
            'id': 'rev_1',
            'teamId': 'team_1',
            'memberSessionId': 's_fe',
            'reviewerSessionId': 's_lead',
            'score': 88,
            'comment': '交付稳定',
            'createdAt': testNow - 60000,
            'targetRole': 'member',
          },
        ],
        'interviews': const [],
      };
      final space = _makeSpace(api, teamLeaderReviews: false, teamReviewInterviews: false);
      final controller = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      await tester.pumpWidget(_app(_inspectorHost(controller)));
      await tester.pumpAndSettle();

      // 能力未開時統籌列不顯示分數徽章
      expect(find.text('90 分'), findsNothing);
      // 點進原統籌：無工作評價區塊
      await tester.tap(find.byKey(const ValueKey('inspector-member:team_1:s_lead')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('member-reviews')), findsNothing);

      // 返回點進一般成員：無评价统筹、無发起反思访谈
      await tester.tap(find.bySemanticsLabel('返回成员列表'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('inspector-member:team_1:s_fe')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('member-review-leader-card')), findsNothing);
      expect(find.byKey(const ValueKey('member-review-interview-toggle')), findsNothing);
    });

    testWidgets('僅有原統籌時直接點擊评价统筹送出請求並跟隨待啟動成員喚醒換號', (tester) async {
      _setViewport(tester);
      final api = _ReviewTestApi();
      api.detailJson = _detailJson(
        reviewableLeaders: [
          {'sessionId': 's_lead', 'displayName': '统筹', 'role': 'leader', 'termId': null, 'activeDuty': true},
        ],
        members: [
          _memberJson(
            sessionId: 's_lead',
            displayName: '统筹',
            role: 'leader',
            sortOrder: 0,
            leadershipSeat: 'primary',
            isEffectiveLeader: true,
          ),
          _memberJson(sessionId: 'pending:fe', displayName: '前端主力', sortOrder: 1, liveState: 'standby'),
        ],
      );
      api.onRequestLeader = (body) {
        api.detailJson = _detailJson(
          revision: 2,
          reviewableLeaders: [
            {'sessionId': 's_lead', 'displayName': '统筹', 'role': 'leader', 'termId': null, 'activeDuty': true},
          ],
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              sortOrder: 0,
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
              pendingReview: true,
              pendingReviewAt: testNow,
            ),
            _memberJson(
              sessionId: 's_fe_real',
              displayName: '前端主力',
              sortOrder: 1,
              liveState: 'running',
              pendingLeaderReviews: [
                {
                  'targetSessionId': 's_lead',
                  'targetName': '统筹',
                  'targetRole': 'leader',
                  'termId': null,
                  'requestId': 'req_woken',
                  'requestedAt': testNow,
                },
              ],
            ),
          ],
        );
        return {
          'reviewerSessionId': 's_fe_real',
          'targetSessionId': 's_lead',
          'targetRole': 'leader',
          'termId': null,
          'targetName': '统筹',
          'requestId': 'req_woken',
          'requestedAt': testNow,
        };
      };

      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      await tester.pumpWidget(_app(_inspectorHost(controller)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('inspector-member:team_1:pending:fe')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('member-review-leader-card')), findsOneWidget);
      final submitBtn = find.byKey(const ValueKey('member-review-leader-submit'));
      await tester.ensureVisible(submitBtn);
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();

      final post = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/reviews/request-leader').single;
      final body = post.$3! as Map<String, Object?>;
      expect(body.keys.toSet(), {'reviewerSessionId', 'targetSessionId'});
      expect(body['reviewerSessionId'], 'pending:fe');
      expect(body['targetSessionId'], 's_lead');

      // 喚醒換號後留在該成員詳情頁，並呈現待決提示與禁用重複發起
      expect(find.byKey(const ValueKey('member-pending-leader-reviews')), findsOneWidget);
      expect(find.text('等待「前端主力」评价原统筹'), findsOneWidget);
      expect(find.text('等待评价中'), findsOneWidget);
    });

    testWidgets('原統籌休假期間預設選中當值臨時統籌、可切換並帶 termId 送出；統籌與卸任代理展示獨立評價', (tester) async {
      _setViewport(tester);
      final api = _ReviewTestApi();
      api.detailJson = _detailJson(
        effectiveLeaderSessionId: 's_deputy',
        actingLeader: {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'claude', 'termId': 'term_2'},
        leaderVacation: {
          'id': 'term_2',
          'phase': 'active',
          'revision': 2,
          'since': testNow - 3600000,
          'until': testNow + 3600000,
          'deputySessionId': 's_deputy',
          'handoffRevision': 1,
        },
        reviewableLeaders: [
          {'sessionId': 's_lead', 'displayName': '统筹', 'role': 'leader', 'termId': null, 'activeDuty': false},
          {
            'sessionId': 's_deputy',
            'displayName': '临时统筹',
            'role': 'acting_leader',
            'termId': 'term_2',
            'activeDuty': true,
          },
          {
            'sessionId': 's_old_deputy',
            'displayName': '历史代理',
            'role': 'acting_leader',
            'termId': 'term_1',
            'activeDuty': false,
            'endedAt': testNow - 7200000,
          },
        ],
        members: [
          _memberJson(
            sessionId: 's_lead',
            displayName: '统筹',
            role: 'leader',
            sortOrder: 0,
            leadershipSeat: 'primary',
            isEffectiveLeader: false,
            averageScore: 91.5,
            reviewCount: 2,
            pendingReview: true,
            latestReview: {
              'score': 93,
              'comment': '统筹排期合理',
              'createdAt': testNow - 120000,
              'reviewerName': '前端主力',
              'reviewerSessionId': 's_fe',
            },
          ),
          _memberJson(
            sessionId: 's_deputy',
            displayName: '临时统筹',
            role: 'acting_leader',
            sortOrder: 0,
            leadershipSeat: 'deputy',
            isEffectiveLeader: true,
            averageScore: 86,
            reviewCount: 1,
            latestReview: {
              'score': 86,
              'comment': '代理响应及时',
              'createdAt': testNow - 60000,
              'reviewerName': '后端开发',
              'reviewerSessionId': 's_be',
            },
          ),
          _memberJson(sessionId: 's_fe', displayName: '前端主力', sortOrder: 1),
          _memberJson(
            sessionId: 's_old_deputy',
            displayName: '历史代理',
            role: 'acting_leader',
            sortOrder: 0,
            liveState: 'ended',
            leadershipSeat: 'deputy',
            leadershipSeatArchived: true,
            averageScore: 82,
            reviewCount: 1,
            latestReview: {
              'score': 82,
              'comment': '上期代理平稳交接',
              'createdAt': testNow - 7200000,
              'reviewerName': '前端主力',
              'reviewerSessionId': 's_fe',
            },
          ),
        ],
      );
      api.reviewsByMember['s_lead'] = {
        'reviews': [
          {
            'id': 'r_lead_2',
            'teamId': 'team_1',
            'memberSessionId': 's_lead',
            'reviewerSessionId': 's_fe',
            'reviewerName': '前端主力',
            'targetRole': 'leader',
            'score': 93,
            'comment': '统筹排期合理',
            'createdAt': testNow - 120000,
          },
          {
            'id': 'r_lead_1',
            'teamId': 'team_1',
            'memberSessionId': 's_lead',
            'reviewerSessionId': 's_be',
            'reviewerName': '后端开发',
            'targetRole': 'leader',
            'score': 90,
            'comment': '接口评审充分',
            'createdAt': testNow - 360000,
          },
        ],
        'interviews': const [],
      };
      api.reviewsByMember['s_old_deputy'] = {
        'reviews': [
          {
            'id': 'r_old_1',
            'teamId': 'team_1',
            'memberSessionId': 's_old_deputy',
            'reviewerSessionId': 's_fe',
            'reviewerName': '前端主力',
            'targetRole': 'acting_leader',
            'termId': 'term_1',
            'score': 82,
            'comment': '上期代理平稳交接',
            'createdAt': testNow - 7200000,
          },
        ],
        'interviews': const [],
      };

      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      await tester.pumpWidget(_app(_inspectorHost(controller)));
      await tester.pumpAndSettle();

      // 當值臨時統籌成員卡顯示均分徽章 86 分；已卸任代理預設收合於底部
      expect(find.text('86 分'), findsOneWidget);
      expect(find.byKey(const ValueKey('inspector-archived-deputy-group:team_1')), findsOneWidget);
      expect(find.text('历史代理'), findsNothing);

      // 點進一般成員，預設應選中當值臨時統籌並送出帶 termId 的請求
      await tester.tap(find.byKey(const ValueKey('inspector-member:team_1:s_fe')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('review-leader-option:leader:s_lead:')), findsOneWidget);
      expect(find.byKey(const ValueKey('review-leader-option:acting_leader:s_deputy:term_2')), findsOneWidget);
      expect(find.byKey(const ValueKey('review-leader-option:acting_leader:s_old_deputy:term_1')), findsOneWidget);

      final submitBtn = find.byKey(const ValueKey('member-review-leader-submit'));
      await tester.ensureVisible(submitBtn);
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();

      final post = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/reviews/request-leader').single;
      final body = post.$3! as Map<String, Object?>;
      expect(body, {'reviewerSessionId': 's_fe', 'targetSessionId': 's_deputy', 'termId': 'term_2'});
      // 驗證使用 60 秒慢操作逾時與不重複拼接預設席位名稱
      expect(
        api.postWaits.where((w) => w.$1 == '/teams/team_1/reviews/request-leader').single.$2,
        TeamController.sendWait,
      );

      // 返回清單，展開已休假組檢視休假中的原統籌詳情
      await tester.tap(find.bySemanticsLabel('返回成员列表'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('inspector-vacation-group:team_1')));
      await tester.pumpAndSettle();
      expect(find.text('91.5 分'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('inspector-member:team_1:s_lead')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('member-reviews')), findsOneWidget);
      // 統籌席位不顯示「请求评价」，顯示「等待成员评价」與來源「来自 前端主力」
      expect(find.text('请求评价'), findsNothing);
      expect(find.text('等待成员评价'), findsOneWidget);
      expect(find.text('来自 前端主力'), findsOneWidget);
      expect(find.text('统筹排期合理'), findsOneWidget);
      // 原統籌休假中禁用「发起反思访谈」並顯示提示
      expect(find.byKey(const ValueKey('member-review-interview-disabled')), findsOneWidget);
      expect(find.text('原统筹休假中，请待销假回归后再发起反思访谈'), findsOneWidget);

      // 返回清單，展開「已卸任临时统筹（1）」並進入檢視其獨立歸檔評價
      await tester.tap(find.bySemanticsLabel('返回成员列表'));
      await tester.pumpAndSettle();
      final archivedGroup = find.byKey(const ValueKey('inspector-archived-deputy-group:team_1'));
      await tester.ensureVisible(archivedGroup);
      await tester.tap(archivedGroup);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('inspector-member:team_1:s_old_deputy')));
      await tester.pumpAndSettle();
      expect(find.text('上期代理平稳交接'), findsOneWidget);
      expect(find.text('来自 前端主力'), findsOneWidget);
    });
  });

  group('R46 評價後反思訪談與反思紀錄', () {
    testWidgets('預設勾選最新一則、可多選歷史評價與填寫追問、遇 409 顯示錯誤、Markdown 呈現結論並跳轉會話', (tester) async {
      _setViewport(tester);
      final api = _ReviewTestApi();
      api.detailJson = _detailJson(
        members: [
          _memberJson(
            sessionId: 's_lead',
            displayName: '统筹',
            role: 'leader',
            sortOrder: 0,
            leadershipSeat: 'primary',
            isEffectiveLeader: true,
          ),
          _memberJson(
            sessionId: 's_fe',
            displayName: '前端主力',
            sortOrder: 1,
            averageScore: 87.5,
            reviewCount: 2,
            latestReview: {'score': 90, 'comment': '本次交互细节完善', 'createdAt': testNow - 60000},
          ),
        ],
      );
      api.reviewsByMember['s_fe'] = {
        'reviews': [
          {
            'id': 'rev_2',
            'teamId': 'team_1',
            'memberSessionId': 's_fe',
            'reviewerSessionId': 's_lead',
            'targetRole': 'member',
            'score': 90,
            'comment': '本次交互细节完善',
            'createdAt': testNow - 60000,
          },
          {
            'id': 'rev_1',
            'teamId': 'team_1',
            'memberSessionId': 's_fe',
            'reviewerSessionId': 's_lead',
            'targetRole': 'member',
            'score': 85,
            'comment': '上次边界检查遗漏',
            'createdAt': testNow - 360000,
          },
        ],
        'interviews': [
          {
            'id': 'iv_done',
            'targetSessionId': 's_fe',
            'targetRole': 'member',
            'reviewIds': ['rev_1'],
            'question': '如何避免边界遗漏？',
            'status': 'replied',
            'replyText': '### 改进计划\n\n- 增加 **空状态** 单元测试\n- 提交前运行受影响测试',
            'createdAt': testNow - 300000,
            'repliedAt': testNow - 180000,
          },
        ],
      };

      var failFirst = true;
      api.onInterview = (body) {
        if (failFirst) {
          failFirst = false;
          throw const ApiError('统筹交接中，请在交接结束后发起反思访谈', 409);
        }
        final created = <String, Object?>{
          'id': 'iv_2',
          'targetSessionId': 's_fe',
          'targetRole': 'member',
          'reviewIds': body['reviewIds'],
          'question': body['question'] ?? '请针对评价指出的优点与不足分析原因，并提出后续具体改进做法。',
          'status': 'pending',
          'replyText': null,
          'createdAt': testNow,
          'repliedAt': null,
        };
        api.reviewsByMember['s_fe'] = {
          'reviews': api.reviewsByMember['s_fe']!['reviews']!,
          'interviews': [created, ...(api.reviewsByMember['s_fe']!['interviews']! as List)],
        };
        return created;
      };

      String? openedSession;
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      await tester.pumpWidget(_app(_inspectorHost(controller, onOpenSession: (sid) => openedSession = sid)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('inspector-member:team_1:s_fe')));
      await tester.pumpAndSettle();

      // 既有反思紀錄：Markdown 渲染回覆與「进入会话继续追问」按鈕
      expect(find.byKey(const ValueKey('member-review-interviews')), findsOneWidget);
      expect(find.text('已回复'), findsOneWidget);
      expect(find.text('关联评价：85 分'), findsOneWidget);
      expect(find.text('追问：如何避免边界遗漏？'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('review-interview-reply:iv_done')),
          matching: find.byType(MarkdownView),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('review-interview-reply:iv_done')),
          matching: find.byType(SelectionArea),
        ),
        findsOneWidget,
      );

      final openBtn = find.byKey(const ValueKey('review-interview-open-session:iv_done'));
      await tester.ensureVisible(openBtn);
      await tester.tap(openBtn);
      await tester.pumpAndSettle();
      expect(openedSession, 's_fe');

      // 展開「发起反思访谈」：預設已勾選最新 rev_2，再加選 rev_1 並輸入追問
      final toggle = find.byKey(const ValueKey('member-review-interview-toggle'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('member-review-interview-panel')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('interview-review-option:rev_1')));
      await tester.pumpAndSettle();

      final questionField = find.descendant(
        of: find.byKey(const ValueKey('member-review-interview-question')),
        matching: find.byType(EditableText),
      );
      await tester.enterText(questionField, '请对比两次交付并总结规范');
      await tester.pump();

      // 第一次送出模擬 409 錯誤，面板應留在原地並呈現後端簡體中文錯誤
      final submit = find.byKey(const ValueKey('member-review-interview-submit'));
      await tester.ensureVisible(submit);
      await tester.pumpAndSettle();
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('member-review-interview-error')), findsOneWidget);
      expect(find.text('统筹交接中，请在交接结束后发起反思访谈'), findsOneWidget);

      // 第二次送出成功，嚴格核對 Request JSON 與新增「等待反思回复」紀錄
      await tester.ensureVisible(submit);
      await tester.pumpAndSettle();
      await tester.tap(submit);
      await tester.pumpAndSettle();

      final posts = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/reviews/interview').toList();
      expect(posts, hasLength(2));
      expect(posts.last.$3, {
        'targetSessionId': 's_fe',
        'reviewIds': ['rev_2', 'rev_1'],
        'question': '请对比两次交付并总结规范',
      });
      expect(
        api.postWaits
            .where((w) => w.$1 == '/teams/team_1/reviews/interview')
            .every((w) => w.$2 == TeamController.sendWait),
        isTrue,
      );
      expect(find.byKey(const ValueKey('member-review-interview-panel')), findsNothing);
      expect(find.text('等待反思回复'), findsOneWidget);
      expect(find.text('关联评价：90 分、85 分'), findsOneWidget);
    });
  });

  group('統籌席位評價與追問回歸測試', () {
    test('複合鍵精確比對待決、pendingReviewMembers 排除已卸任代理、席位稱謂不重複拼接', () {
      const seatNullTerm = TeamReviewableLeader(
        sessionId: 's_dep',
        displayName: '临时统筹',
        role: 'acting_leader',
        termId: null,
      );
      const seatTerm1 = TeamReviewableLeader(
        sessionId: 's_dep',
        displayName: '临时统筹',
        role: 'acting_leader',
        termId: 'term_1',
      );
      const seatTerm2 = TeamReviewableLeader(
        sessionId: 's_dep',
        displayName: '临时统筹',
        role: 'acting_leader',
        termId: 'term_2',
      );
      const seatPrimarySameSid = TeamReviewableLeader(
        sessionId: 's_dep',
        displayName: '统筹',
        role: 'leader',
        termId: null,
      );

      final reviewer = TeamMember(
        sessionId: 's_fe',
        displayName: '前端主力',
        role: 'member',
        useWorktree: true,
        sortOrder: 1,
        agent: 'claude',
        status: 'running',
        liveState: 'idle',
        pendingLeaderReviews: [
          TeamPendingLeaderReview(
            targetSessionId: 's_dep',
            targetName: '临时统筹',
            targetRole: 'acting_leader',
            termId: 'term_2',
            requestId: 'req_t2',
            requestedAt: testNow,
          ),
        ],
      );

      // termId == null 不得作為萬用字元匹配 term_2，不同 termId 或不同 role 亦不匹配
      expect(hasPendingLeaderReviewFor(reviewer, seatTerm2), isTrue);
      expect(hasPendingLeaderReviewFor(reviewer, seatTerm1), isFalse);
      expect(hasPendingLeaderReviewFor(reviewer, seatNullTerm), isFalse);
      expect(hasPendingLeaderReviewFor(reviewer, seatPrimarySameSid), isFalse);

      // pendingReviewMembers 必須排除 leadershipSeatArchived == true 且 pendingReview == true 的已卸任代理
      final archivedDeputy = TeamMember(
        sessionId: 's_old',
        displayName: '卸任代理',
        role: 'acting_leader',
        useWorktree: false,
        sortOrder: 0,
        agent: 'claude',
        status: 'ended',
        liveState: 'ended',
        leadershipSeat: 'deputy',
        leadershipSeatArchived: true,
        hasPendingReviewField: true,
        pendingReview: true,
        pendingReviewAt: testNow,
      );
      expect(pendingReviewMembers(const [], [archivedDeputy], nowMs: testNow), isEmpty);

      // O1 預設席位名稱去重
      expect(reviewableLeaderTargetText(seatPrimarySameSid), '原统筹');
      expect(reviewableLeaderTargetText(seatTerm2), '临时统筹');
      expect(
        reviewableLeaderTargetText(const TeamReviewableLeader(sessionId: 's_l', displayName: '主统筹', role: 'leader')),
        '原统筹「主统筹」',
      );
    });

    testWidgets('統籌與各任臨時統籌 sortOrder 全為 0 時，喚醒換號留在原代理席位且跨席位切換完整重置狀態', (tester) async {
      _setViewport(tester);
      final api = _ReviewTestApi();
      api.detailJson = _detailJson(
        effectiveLeaderSessionId: 's_lead',
        reviewableLeaders: [
          {'sessionId': 's_lead', 'displayName': '统筹', 'role': 'leader', 'termId': null, 'activeDuty': true},
          {
            'sessionId': 's_old_1',
            'displayName': '代理甲',
            'role': 'acting_leader',
            'termId': 'term_1',
            'activeDuty': false,
            'endedAt': testNow - 7200000,
          },
          {
            'sessionId': 's_old_2',
            'displayName': '代理乙',
            'role': 'acting_leader',
            'termId': 'term_2',
            'activeDuty': false,
            'endedAt': testNow - 3600000,
          },
        ],
        members: [
          _memberJson(
            sessionId: 's_lead',
            displayName: '统筹',
            role: 'leader',
            sortOrder: 0,
            leadershipSeat: 'primary',
            isEffectiveLeader: true,
            averageScore: 95,
            reviewCount: 1,
            latestReview: {'score': 95, 'comment': '原统筹评语', 'createdAt': testNow - 60000, 'reviewerName': '前端主力'},
          ),
          _memberJson(
            sessionId: 's_old_1',
            displayName: '代理甲',
            role: 'acting_leader',
            sortOrder: 0,
            liveState: 'ended',
            leadershipSeat: 'deputy',
            leadershipSeatArchived: true,
            averageScore: 81,
            reviewCount: 1,
            latestReview: {'score': 81, 'comment': '代理甲专属评语', 'createdAt': testNow - 7200000, 'reviewerName': '前端主力'},
          ),
          _memberJson(
            sessionId: 's_old_2',
            displayName: '代理乙',
            role: 'acting_leader',
            sortOrder: 0,
            liveState: 'ended',
            leadershipSeat: 'deputy',
            leadershipSeatArchived: true,
            averageScore: 89,
            reviewCount: 1,
            latestReview: {'score': 89, 'comment': '代理乙专属评语', 'createdAt': testNow - 3600000, 'reviewerName': '后端开发'},
          ),
        ],
      );
      api.reviewsByMember['s_old_1'] = {
        'reviews': [
          {
            'id': 'r_old_1',
            'teamId': 'team_1',
            'memberSessionId': 's_old_1',
            'reviewerSessionId': 's_fe',
            'reviewerName': '前端主力',
            'targetRole': 'acting_leader',
            'termId': 'term_1',
            'score': 81,
            'comment': '代理甲专属评语',
            'createdAt': testNow - 7200000,
          },
        ],
        'interviews': const [],
      };
      api.reviewsByMember['s_old_1_woken'] = api.reviewsByMember['s_old_1']!;
      api.reviewsByMember['s_old_2'] = {
        'reviews': [
          {
            'id': 'r_old_2',
            'teamId': 'team_1',
            'memberSessionId': 's_old_2',
            'reviewerSessionId': 's_be',
            'reviewerName': '后端开发',
            'targetRole': 'acting_leader',
            'termId': 'term_2',
            'score': 89,
            'comment': '代理乙专属评语',
            'createdAt': testNow - 3600000,
          },
        ],
        'interviews': const [],
      };
      // 模擬發起反思訪談時後端喚醒 s_old_1 換號為 s_old_1_woken，且 controller.refresh 先更新摘要再回傳結果
      api.onInterview = (body) {
        api.detailJson = _detailJson(
          revision: 2,
          effectiveLeaderSessionId: 's_lead',
          reviewableLeaders: [
            {'sessionId': 's_lead', 'displayName': '统筹', 'role': 'leader', 'termId': null, 'activeDuty': true},
            {
              'sessionId': 's_old_1_woken',
              'displayName': '代理甲',
              'role': 'acting_leader',
              'termId': 'term_1',
              'activeDuty': false,
              'endedAt': testNow - 7200000,
            },
            {
              'sessionId': 's_old_2',
              'displayName': '代理乙',
              'role': 'acting_leader',
              'termId': 'term_2',
              'activeDuty': false,
              'endedAt': testNow - 3600000,
            },
          ],
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              sortOrder: 0,
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
              averageScore: 95,
              reviewCount: 1,
              latestReview: {'score': 95, 'comment': '原统筹评语', 'createdAt': testNow - 60000, 'reviewerName': '前端主力'},
            ),
            _memberJson(
              sessionId: 's_old_1_woken',
              displayName: '代理甲',
              role: 'acting_leader',
              sortOrder: 0,
              liveState: 'running',
              leadershipSeat: 'deputy',
              leadershipSeatArchived: true,
              averageScore: 81,
              reviewCount: 1,
              latestReview: {'score': 81, 'comment': '代理甲专属评语', 'createdAt': testNow - 7200000, 'reviewerName': '前端主力'},
            ),
            _memberJson(
              sessionId: 's_old_2',
              displayName: '代理乙',
              role: 'acting_leader',
              sortOrder: 0,
              liveState: 'ended',
              leadershipSeat: 'deputy',
              leadershipSeatArchived: true,
              averageScore: 89,
              reviewCount: 1,
              latestReview: {'score': 89, 'comment': '代理乙专属评语', 'createdAt': testNow - 3600000, 'reviewerName': '后端开发'},
            ),
          ],
        );
        final created = <String, Object?>{
          'id': 'iv_old_1',
          'targetSessionId': 's_old_1_woken',
          'targetRole': 'acting_leader',
          'reviewIds': body['reviewIds'],
          'question': body['question'] ?? '请复盘代理交接',
          'status': 'pending',
          'replyText': null,
          'createdAt': testNow,
          'repliedAt': null,
        };
        api.reviewsByMember['s_old_1_woken'] = {
          'reviews': api.reviewsByMember['s_old_1']!['reviews']!,
          'interviews': [created],
        };
        return created;
      };

      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      await tester.pumpWidget(_app(_inspectorHost(controller)));
      await tester.pumpAndSettle();

      // 展開已卸任臨時統籌並點進代理甲（sortOrder == 0）
      await tester.tap(find.byKey(const ValueKey('inspector-archived-deputy-group:team_1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('inspector-member:team_1:s_old_1')));
      await tester.pumpAndSettle();
      expect(find.text('代理甲专属评语'), findsOneWidget);

      // 發起反思訪談觸發喚醒換號：必須留在代理甲詳情，不可誤跳回原統籌
      final toggle = find.byKey(const ValueKey('member-review-interview-toggle'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      final submit = find.byKey(const ValueKey('member-review-interview-submit'));
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      await tester.pumpAndSettle();

      expect(find.text('代理甲专属评语'), findsOneWidget);
      expect(find.text('原统筹评语'), findsNothing);
      expect(find.text('等待反思回复'), findsOneWidget);

      // 返回切換至同為 sortOrder == 0 的代理乙：評價與反思狀態皆完整重置，不串代理甲的資料
      await tester.tap(find.bySemanticsLabel('返回成员列表'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('inspector-member:team_1:s_old_2')));
      await tester.pumpAndSettle();

      expect(find.text('代理乙专属评语'), findsOneWidget);
      expect(find.text('代理甲专属评语'), findsNothing);
      expect(find.text('等待反思回复'), findsNothing);
    });

    testWidgets('同 sessionId 多任期不撞鍵、可切換並精確區分待決狀態', (tester) async {
      _setViewport(tester);
      final api = _ReviewTestApi();
      api.detailJson = _detailJson(
        reviewableLeaders: [
          {
            'sessionId': 's_shared',
            'displayName': '临时统筹',
            'role': 'acting_leader',
            'termId': 'term_1',
            'activeDuty': false,
          },
          {
            'sessionId': 's_shared',
            'displayName': '临时统筹',
            'role': 'acting_leader',
            'termId': 'term_2',
            'activeDuty': true,
          },
        ],
        members: [
          _memberJson(
            sessionId: 's_lead',
            displayName: '统筹',
            role: 'leader',
            sortOrder: 0,
            leadershipSeat: 'primary',
            isEffectiveLeader: false,
          ),
          _memberJson(
            sessionId: 's_fe',
            displayName: '前端主力',
            sortOrder: 1,
            pendingLeaderReviews: [
              {
                'targetSessionId': 's_shared',
                'targetName': '临时统筹',
                'targetRole': 'acting_leader',
                'termId': 'term_2',
                'requestId': 'req_t2',
                'requestedAt': testNow,
              },
            ],
          ),
        ],
      );

      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      await tester.pumpWidget(_app(_inspectorHost(controller)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('inspector-member:team_1:s_fe')));
      await tester.pumpAndSettle();

      const opt1Key = ValueKey('review-leader-option:acting_leader:s_shared:term_1');
      const opt2Key = ValueKey('review-leader-option:acting_leader:s_shared:term_2');
      expect(find.byKey(opt1Key), findsOneWidget);
      expect(find.byKey(opt2Key), findsOneWidget);
      // 預設選中當值 term_2（已有待決），按鈕為禁用態「等待评价中」
      expect(find.text('等待评价中'), findsWidgets);

      // 切換到同 sessionId 的 term_1（無待決），應可送出並帶 term_1
      await tester.ensureVisible(find.byKey(opt1Key));
      await tester.tap(find.byKey(opt1Key));
      await tester.pumpAndSettle();
      final submit = find.byKey(const ValueKey('member-review-leader-submit'));
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      await tester.pumpAndSettle();

      final post = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/reviews/request-leader').single;
      expect(post.$3, {'reviewerSessionId': 's_fe', 'targetSessionId': 's_shared', 'termId': 'term_1'});
    });

    testWidgets('輪詢不重勾已手動取消的評價、LabeledField 無重複語意、喚醒後跳轉優先取新 sessionId、手機統籌追問關閉推入頁並切回对话', (tester) async {
      _setViewport(tester, size: const Size(390, 844));
      final reviews = [
        TeamMemberReview(
          id: 'r_2',
          teamId: 'team_1',
          memberSessionId: 's_new',
          reviewerSessionId: 's_fe',
          reviewerName: '前端主力',
          targetRole: 'leader',
          score: 92,
          comment: '新评价',
          createdAt: testNow - 1000,
        ),
      ];
      final interviews = [
        TeamReviewInterview(
          id: 'iv_old',
          targetSessionId: 's_old_before_wake',
          targetRole: 'leader',
          reviewIds: const ['r_2'],
          status: 'replied',
          replyText: '反思结论文本',
          createdAt: testNow - 2000,
          repliedAt: testNow - 1000,
        ),
      ];
      var member = TeamMember(
        sessionId: 's_new',
        displayName: '统筹',
        role: 'leader',
        useWorktree: false,
        sortOrder: 0,
        agent: 'claude',
        status: 'running',
        liveState: 'idle',
        leadershipSeat: 'primary',
        isEffectiveLeaderRaw: true,
        reviewCount: 1,
      );
      String? openedSid;
      late StateSetter setHostState;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) {
            setHostState = setState;
            return _app(
              SingleChildScrollView(
                child: TeamMemberReviews(
                  member: member,
                  seatKey: 'primary',
                  reviews: reviews,
                  interviews: interviews,
                  loading: false,
                  error: null,
                  pending: false,
                  requesting: false,
                  isLeaderSeat: true,
                  canInterview: true,
                  onRetry: () {},
                  onStartInterview: (_, _) async => null,
                  onOpenSession: (sid) => openedSid = sid,
                ),
              ),
              mobile: true,
            );
          },
        ),
      );
      await tester.pumpAndSettle();

      // 舊紀錄的 targetSessionId 已被替換時，優先跳轉最新的 member.sessionId ('s_new')
      await tester.tap(find.byKey(const ValueKey('review-interview-open-session:iv_old')));
      await tester.pumpAndSettle();
      expect(openedSid, 's_new');

      // 展開面板使用 AddonField（標題包在 ExcludeSemantics 內無重複語意），手動取消全部勾選後外部刷新不會重新勾回
      await tester.tap(find.byKey(const ValueKey('member-review-interview-toggle')));
      await tester.pumpAndSettle();
      expect(find.byType(AddonField), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('interview-review-option:r_2')));
      await tester.pumpAndSettle();
      // 模擬背景輪詢觸發 didUpdateWidget
      setHostState(() {
        member = TeamMember(
          sessionId: 's_new',
          displayName: '统筹',
          role: 'leader',
          useWorktree: false,
          sortOrder: 0,
          agent: 'claude',
          status: 'running',
          liveState: 'running',
          leadershipSeat: 'primary',
          isEffectiveLeaderRaw: true,
          reviewCount: 1,
        );
      });
      await tester.pumpAndSettle();
      // 送出按鈕仍因未選任何評價而停用
      final submitWidget = tester.widget(find.byKey(const ValueKey('member-review-interview-submit')));
      expect((submitWidget as dynamic).onPressed, isNull);

      // TeamLead 手機推入檢查器中點擊當前統籌的「进入会话继续追问」時，關閉推入頁並切回 LeaderTab.chat
      final api = _ReviewTestApi();
      api.detailJson = _detailJson(
        members: [
          _memberJson(
            sessionId: 's_lead',
            displayName: '统筹',
            role: 'leader',
            sortOrder: 0,
            leadershipSeat: 'primary',
            isEffectiveLeader: true,
            averageScore: 92,
            reviewCount: 1,
            latestReview: {'score': 92, 'comment': 'ok', 'createdAt': testNow - 1000, 'reviewerName': '前端主力'},
          ),
        ],
      );
      api.reviewsByMember['s_lead'] = {
        'reviews': [
          {
            'id': 'r_l1',
            'teamId': 'team_1',
            'memberSessionId': 's_lead',
            'reviewerSessionId': 's_fe',
            'reviewerName': '前端主力',
            'targetRole': 'leader',
            'score': 92,
            'comment': 'ok',
            'createdAt': testNow - 1000,
          },
        ],
        'interviews': [
          {
            'id': 'iv_l1',
            'targetSessionId': 's_lead',
            'targetRole': 'leader',
            'reviewIds': ['r_l1'],
            'status': 'replied',
            'replyText': '已复盘',
            'createdAt': testNow - 1000,
            'repliedAt': testNow - 500,
          },
        ],
      };
      final space = _makeSpace(api);
      final draft = TextEditingController();
      final focus = FocusNode();
      addTearDown(draft.dispose);
      addTearDown(focus.dispose);

      String? leaderOpenedSid;
      late BuildContext capturedCtx;
      final lead = TeamLead(
        space: space,
        setup: TeamLeadSetup(teamId: 'team_1', onOpenSession: (sid) => leaderOpenedSid = sid, onArchived: () {}),
        draft: draft,
        focus: focus,
        contextOf: () => capturedCtx,
        onMissing: (_) {},
        reveal: (_) {},
        openInspector: (_, {verifyJob}) {},
        screenSessionId: 's_lead',
      );
      addTearDown(lead.dispose);
      await lead.controller.refresh(incremental: false);
      lead.showTab(LeaderTab.team);
      expect(lead.tab, LeaderTab.team);

      // 模擬真實手機版 InspectorRoute：由 Navigator.push 推入並以 maybePop 作為 onClose，
      // 驗證在統籌詳情（TeamInspector 掛載 PopScope(canPop: false)）內點「进入会话继续追问」時，
      // 推入頁仍會直接彈出關閉並切回「对话」分頁。
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              capturedCtx = context;
              return Center(
                child: GestureDetector(
                  onTap: () {
                    Navigator.of(context).push<void>(
                      PageRouteBuilder<void>(
                        pageBuilder: (routeCtx, _, _) => lead.inspector(
                          tab: TeamInspectorTab.members,
                          onTab: (_) {},
                          onClose: () => Navigator.of(routeCtx).maybePop(),
                          embedded: true,
                        ),
                      ),
                    );
                  },
                  child: const Text('open-mobile-inspector'),
                ),
              );
            },
          ),
          mobile: true,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('open-mobile-inspector'));
      await tester.pumpAndSettle();
      expect(find.byType(TeamInspector), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('inspector-member-detail:team_1:s_lead')));
      await tester.pumpAndSettle();
      final askBtn = find.byKey(const ValueKey('review-interview-open-session:iv_l1'));
      await tester.ensureVisible(askBtn);
      await tester.pumpAndSettle();
      await tester.tap(askBtn);
      await tester.pumpAndSettle();

      expect(find.byType(TeamInspector), findsNothing);
      expect(find.text('open-mobile-inspector'), findsOneWidget);
      expect(lead.tab, LeaderTab.chat);
      expect(leaderOpenedSid, 's_lead');
    });
  });

  group('R50 時間線驗證小卡即時遞增用時與 TickerMode 停表', () {
    testWidgets('執行中每秒遞增用時，TickerMode(enabled: false) 時停表且無殘留計時器，恢復可見立即更新', (tester) async {
      var nowMs = testNow;
      final runningJob = TeamVerifyJob(
        jobId: 'job_1',
        name: 'Flutter 单元测试',
        status: 'running',
        branch: 'team/review-leader-ui',
        commit: 'abcdef1',
        queuedAt: testNow - 2000,
        startedAt: testNow - 1000,
        durationMs: 0,
      );

      await withClock(Clock(() => DateTime.fromMillisecondsSinceEpoch(nowMs)), () async {
        var tickerEnabled = true;
        late StateSetter setHostState;
        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return TickerMode(
                enabled: tickerEnabled,
                child: _app(TeamVerifyLine(job: runningJob, onOpen: (_) {})),
              );
            },
          ),
        );

        expect(find.text('1 秒'), findsOneWidget);

        // 推進 3 秒，計時器每秒觸發重繪
        nowMs += 3000;
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('4 秒'), findsOneWidget);

        // 切換 TickerMode(enabled: false)：暫停計時器，推進時間不再重繪
        setHostState(() => tickerEnabled = false);
        await tester.pump();
        nowMs += 5000;
        await tester.pump(const Duration(seconds: 2));
        expect(find.text('4 秒'), findsOneWidget);

        // 恢復可見：立刻補繪最新時間並恢復每秒遞增
        setHostState(() => tickerEnabled = true);
        await tester.pump();
        expect(find.text('9 秒'), findsOneWidget);

        nowMs += 2000;
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('11 秒'), findsOneWidget);

        // 換成已完成狀態：停止計時器，改顯示固定 durationMs
        await tester.pumpWidget(
          _app(
            TeamVerifyLine(
              job: TeamVerifyJob(
                jobId: 'job_1',
                name: 'Flutter 单元测试',
                status: 'passed',
                branch: 'team/review-leader-ui',
                commit: 'abcdef1',
                queuedAt: testNow - 2000,
                startedAt: testNow - 1000,
                finishedAt: testNow + 12000,
                durationMs: 13000,
              ),
              onOpen: (_) {},
            ),
          ),
        );
        expect(find.text('13 秒'), findsOneWidget);
      });
    });
  });
}
