// 統籌休假與臨時統籌代理介面測試：
// 夾具照後端實際投影（當值者 role:'leader'，不當值的席位 role:'member'，依 leadershipSeat／isEffectiveLeader 判斷）。
// 涵蓋交接中另一席審批可見、舊後端全入口與全員休假閘控、逾期忙碌核對任期與自動拉取詳情、草稿修改／修訂號／競態保護、
// 啟動選項預設省略與快速模式、冪等 requestId 重試、送出中禁止關閉、無重複席位標籤、回程 409 與 @ 休假中原統籌提示。
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/index.dart' show StartOptions;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_session.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/pages/team/team_inspector.dart';
import 'package:tap_code/pages/team/team_lead.dart';
import 'package:tap_code/pages/team/team_leader_leave_sheet.dart';
import 'package:tap_code/pages/team/team_live.dart';
import 'package:tap_code/pages/team/team_member_detail.dart';
import 'package:tap_code/pages/team/team_member_options.dart' show clearTeamModelCaches;
import 'package:tap_code/pages/team/team_page.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/teams.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show TapButton;
import 'package:tap_code/ui/ui_scale.dart' show UiScale;
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart' show PagesApi, PagesWorkspace;
import 'test_now.dart';

class _LeaderLeaveApi extends Api {
  _LeaderLeaveApi() : super('http://fake', 'token');

  final requests = <(String method, String path, Object? body)>[];

  late Map<String, Object?> detailJson;
  final drafts = <String, Map<String, Object?>?>{'outbound': null, 'inbound': null};
  Map<String, Object?>? termDetailJson;
  Map<String, Object?>? termDetailPage2Json;

  Object? startFailure;
  Object? returnFailure;
  Object? generateFailure;
  Object? saveDraftFailure;
  Object? patchFailure;
  Object? sendFailure;
  Object? termDetailFailure;

  /// 自訂攔截器（測試競態、延遲回應、送出中禁止關閉等場景）。
  Future<Map<String, dynamic>> Function(String path)? onGetDraft;
  Future<Map<String, dynamic>> Function(String path)? onGetTermDetail;
  Future<Map<String, dynamic>> Function(String path, Map<String, dynamic> body)? onPutDraft;
  Future<Map<String, dynamic>> Function(String path, Map<String, dynamic> body)? onPostStart;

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
              {'id': 'medium', 'description': '中'},
            ],
            'defaultEffort': 'high',
          },
        ],
        'default': {'model': 'claude-opus-4', 'effort': 'high'},
      } as T;
    }
    if (path.startsWith('/teams/team_1/leader-leave/drafts/current')) {
      if (onGetDraft != null) return (await onGetDraft!(path)) as T;
      final uri = Uri.parse('http://fake$path');
      final dir = uri.queryParameters['direction'] ?? 'outbound';
      return {'draft': drafts[dir]} as T;
    }
    if (path.startsWith('/teams/team_1/leader-leave/')) {
      if (onGetTermDetail != null) return (await onGetTermDetail!(path)) as T;
      if (termDetailFailure != null) throw termDetailFailure!;
      final uri = Uri.parse('http://fake$path');
      if (uri.queryParameters['cursor'] != null && termDetailPage2Json != null) {
        return termDetailPage2Json as T;
      }
      return (termDetailJson ??
              {
                'termId': 'term_1',
                'phase': 'handingOver',
                'revision': 1,
                'leadershipEpoch': 1,
                'primaryLeaderSessionId': 's_lead',
                'deputySessionId': 's_deputy',
                'effectiveLeaderSessionId': null,
              })
          as T;
    }
    if (path.startsWith('/teams/team_1')) {
      return detailJson as T;
    }
    return <String, dynamic>{} as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    requests.add(('POST', path, body));
    if (path == '/teams/team_1/messages') {
      if (sendFailure != null) throw sendFailure!;
      return {'targetName': '临时统筹', 'queued': false} as T;
    }
    if (path == '/teams/team_1/leader-leave/drafts/generate') {
      if (generateFailure != null) throw generateFailure!;
      final map = (body as Map).cast<String, dynamic>();
      final dir = map['direction'] as String? ?? 'outbound';
      final nextRev = ((drafts[dir]?['revision'] as int?) ?? 0) + 1;
      final writing = <String, Object?>{
        'id': 'draft_${dir}_1',
        'direction': dir,
        'state': 'writing',
        'revision': nextRev,
        'text': drafts[dir]?['text'] ?? '',
        'updatedAt': testNow,
        'error': null,
      };
      drafts[dir] = writing;
      detailJson = {
        ...detailJson,
        'revision': (detailJson['revision'] as int? ?? 1) + 1,
        'leaderHandoffDraft': {
          'id': writing['id'],
          'direction': dir,
          'state': 'writing',
          'revision': nextRev,
          'updatedAt': testNow,
          'error': null,
        },
      };
      return {'draftId': writing['id'], 'state': 'writing', 'revision': nextRev, 'direction': dir} as T;
    }
    if (path == '/teams/team_1/leader-leave') {
      final map = (body as Map).cast<String, dynamic>();
      if (onPostStart != null) return (await onPostStart!(path, map)) as T;
      if (startFailure != null) throw startFailure!;
      final nextEpoch = (detailJson['leadershipEpoch'] as int? ?? 0) + 1;
      detailJson = {
        ...detailJson,
        'revision': (detailJson['revision'] as int? ?? 1) + 1,
        'leadershipEpoch': nextEpoch,
        'effectiveLeaderSessionId': null,
        'leaderVacation': {
          'id': 'term_1',
          'phase': 'handingOver',
          'revision': 1,
          'since': null,
          'until': map['until'],
          'deputySessionId': 's_deputy',
          'handoffRevision': 1,
        },
      };
      return {'termId': 'term_1', 'phase': 'handingOver', 'revision': 1, 'leadershipEpoch': nextEpoch} as T;
    }
    if (path.startsWith('/teams/team_1/leader-leave/') && path.endsWith('/return')) {
      if (returnFailure != null) throw returnFailure!;
      final nextEpoch = (detailJson['leadershipEpoch'] as int? ?? 1) + 1;
      final prevVac = (detailJson['leaderVacation'] as Map?)?.cast<String, Object?>() ?? <String, Object?>{};
      detailJson = {
        ...detailJson,
        'revision': (detailJson['revision'] as int? ?? 1) + 1,
        'leadershipEpoch': nextEpoch,
        'effectiveLeaderSessionId': null,
        'leaderVacation': {...prevVac, 'phase': 'returning', 'revision': (prevVac['revision'] as int? ?? 1) + 1},
      };
      return {
        'termId': prevVac['id'] ?? 'term_1',
        'phase': 'returning',
        'revision': (prevVac['revision'] as int? ?? 1) + 1,
        'leadershipEpoch': nextEpoch,
      } as T;
    }
    return <String, dynamic>{} as T;
  }

  @override
  Future<T> put<T>(String path, [Object? body]) async {
    requests.add(('PUT', path, body));
    if (path == '/teams/team_1/leader-leave/drafts/current') {
      final map = (body as Map).cast<String, dynamic>();
      if (onPutDraft != null) return (await onPutDraft!(path, map)) as T;
      if (saveDraftFailure != null) throw saveDraftFailure!;
      final dir = map['direction'] as String? ?? 'outbound';
      final nextRev = (map['expectedDraftRevision'] as int? ?? 0) + 1;
      final saved = <String, Object?>{
        'id': (drafts[dir]?['id'] as String?) ?? 'draft_${dir}_manual',
        'direction': dir,
        'state': 'ready',
        'revision': nextRev,
        'text': map['text'] as String? ?? '',
        'updatedAt': testNow,
        'error': null,
      };
      drafts[dir] = saved;
      return {'draft': saved} as T;
    }
    return <String, dynamic>{} as T;
  }

  @override
  Future<T> patch<T>(String path, [Object? body]) async {
    requests.add(('PATCH', path, body));
    if (path.startsWith('/teams/team_1/leader-leave/')) {
      if (patchFailure != null) throw patchFailure!;
      final map = (body as Map).cast<String, dynamic>();
      final prevVac = (detailJson['leaderVacation'] as Map?)?.cast<String, Object?>() ?? <String, Object?>{};
      final updated = <String, Object?>{
        ...prevVac,
        'revision': (prevVac['revision'] as int? ?? 1) + 1,
        'until': map['until'],
      };
      detailJson = {...detailJson, 'revision': (detailJson['revision'] as int? ?? 1) + 1, 'leaderVacation': updated};
      return {'leaderVacation': updated} as T;
    }
    return <String, dynamic>{} as T;
  }
}

Map<String, Object?> _memberJson({
  required String sessionId,
  required String displayName,
  required String role,
  String agent = 'claude',
  String liveState = 'idle',
  int sortOrder = 0,
  String? leadershipSeat,
  bool? isEffectiveLeader,
  int pendingApprovals = 0,
  Map<String, Object?>? vacation,
  Map<String, Object?>? quota,
}) => {
  'sessionId': sessionId,
  'displayName': displayName,
  'role': role,
  'useWorktree': leadershipSeat == null && role == 'member',
  'sortOrder': sortOrder,
  'agent': agent,
  'status': liveState == 'ended' ? 'exited' : 'running',
  'liveState': liveState,
  'pendingApprovals': pendingApprovals,
  'activity': null,
  'rolePrompt': '',
  'leadershipSeat': ?leadershipSeat,
  'isEffectiveLeader': ?isEffectiveLeader,
  'vacation': ?vacation,
  'quota': ?quota,
};

Map<String, Object?> _teamDetailJson({
  int leadershipEpoch = 0,
  String? primaryLeaderSessionId = 's_lead',
  Map<String, Object?>? actingLeader,
  String? effectiveLeaderSessionId = 's_lead',
  bool includeLeadershipFields = true,
  Map<String, Object?>? leaderVacation,
  Map<String, Object?>? leaderHandoffDraft,
  required List<Map<String, Object?>> members,
  List<Map<String, Object?>> events = const [],
  int revision = 1,
}) => {
  'id': 'team_1',
  'name': '核心开发组',
  'projectId': 'p1',
  'autoWorktree': true,
  'status': 'active',
  'createdAt': testNow - 60000,
  'updatedAt': testNow,
  'lastSeq': events.isEmpty ? 1 : (events.last['seq'] as int? ?? 1),
  'revision': revision,
  'members': members,
  'stats': {
    'totalTasks': 2,
    'doneTasks': 1,
    'runningMembers': 1,
    'waitingApprovals': events.where((e) => e['kind'] == 'approval').length,
    'blockedTasks': 0,
  },
  if (includeLeadershipFields) ...{
    'leadershipEpoch': leadershipEpoch,
    'primaryLeaderSessionId': primaryLeaderSessionId,
    'actingLeader': actingLeader,
    'effectiveLeaderSessionId': effectiveLeaderSessionId,
    'leaderVacation': leaderVacation,
    'leaderHandoffDraft': leaderHandoffDraft,
  },
  'tasks': const <Object>[],
  'events': events,
  'hasOlder': false,
  'hasMore': false,
};

class _FakeSpace extends ServerSpace {
  _FakeSpace(this.fake, {bool teamLeaderLeave = true, bool teamVacation = true, bool teamLeaderControl = false})
    : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 'token')) {
    loaded = true;
    link = Link.online;
    capabilities = {
      'teams': true,
      'teamVacation': teamVacation,
      'teamLeaderLeave': teamLeaderLeave,
      'teamLeaderControl': teamLeaderControl,
      'teamReviews': true,
      'teamVerify': false,
      'teamWatchdog': false,
    };
    agents = const [
      {'id': 'claude', 'name': 'Claude Code', 'available': true},
      {'id': 'codex', 'name': 'Codex', 'available': true},
    ];
    projects = [
      Project.fromJson({'id': 'p1', 'name': 'Tap-Code', 'path': '/repo'}),
    ];
    putTeam(TeamSummary.fromJson(fake.detailJson));
  }

  final _LeaderLeaveApi fake;

  @override
  Api get api => fake;
}

ServerSpace _makeSpace(
  _LeaderLeaveApi api, {
  bool teamLeaderLeave = true,
  bool teamVacation = true,
  bool teamLeaderControl = false,
}) =>
    _FakeSpace(api, teamLeaderLeave: teamLeaderLeave, teamVacation: teamVacation, teamLeaderControl: teamLeaderControl);

Widget _app(Widget child, {bool touch = false}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
  builder: (context, content) => UiScale(
    touch: touch,
    child: ViewPrefs(
      data: ViewPrefsData(uiSize: touch ? 13 : 14, chatSize: touch ? 14 : 15, enterSends: !touch, keybar: touch),
      child: TapThemeScope(
        brightness: Brightness.light,
        child: DefaultTextStyle.merge(
          style: const TextStyle(fontFamily: testSans),
          child: content!,
        ),
      ),
    ),
  ),
  home: child,
);

void main() {
  setUp(() {
    debugVacationNowMs = testNow;
    debugVacationUtcOffset = const Duration(hours: 8);
    clearTeamModelCaches();
  });

  tearDown(() {
    debugVacationNowMs = null;
    debugVacationUtcOffset = null;
    clearTeamModelCaches();
  });

  group('統籌休假資料模型、後端投影與純函式', () {
    test('後端實際投影（當值 role:leader，不當值 role:member）與標題／徽章／啟動選項／畸形清單防護', () {
      // 代理當值：代理 role:'leader' + leadershipSeat:'deputy' + isEffectiveLeader:true；
      // 原統籌 role:'member' + leadershipSeat:'primary' + isEffectiveLeader:false + liveState:'vacation'。
      final activeProxy = TeamSummary.fromJson(
        _teamDetailJson(
          leadershipEpoch: 3,
          primaryLeaderSessionId: 's_lead',
          actingLeader: {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'codex', 'termId': 'term_3'},
          effectiveLeaderSessionId: 's_deputy',
          leaderVacation: {
            'id': 'term_3',
            'phase': 'active',
            'revision': 2,
            'since': testNow - 3600000,
            'until': testNow + 7200000,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          leaderHandoffDraft: {
            'id': 'draft_in_1',
            'direction': 'inbound',
            'state': 'ready',
            'revision': 1,
            'updatedAt': testNow - 1000,
            'error': null,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              liveState: 'vacation',
              sortOrder: 0,
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
              vacation: {'since': testNow - 3600000, 'until': testNow + 7200000},
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'leader',
              agent: 'codex',
              liveState: 'running',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: true,
            ),
            _memberJson(sessionId: 's_fe', displayName: '前端', role: 'member', liveState: 'idle', sortOrder: 2),
          ],
        ),
      );

      expect(activeProxy.leadershipEpoch, 3);
      expect(activeProxy.primaryLeader?.sessionId, 's_lead');
      expect(activeProxy.actingLeaderMember?.sessionId, 's_deputy');
      expect(activeProxy.effectiveLeader?.sessionId, 's_deputy');
      expect(activeProxy.connectedLeaderMember?.sessionId, 's_deputy');
      expect(activeProxy.leaderVacation?.isActive, isTrue);
      expect(activeProxy.leaderHandoffDraft?.isInbound, isTrue);

      // 標題只含名稱＋身分，不含狀態；徽章精簡且「当值」嚴格依 isEffectiveLeader。
      expect(leaderSeatDisplayTitle(activeProxy.primaryLeader!, activeProxy, canLeaderLeave: true), '原统筹');
      expect(leaderSeatBadgeText(activeProxy.primaryLeader!, activeProxy), '休假中');
      expect(leaderSeatDisplayTitle(activeProxy.actingLeaderMember!, activeProxy, canLeaderLeave: true), '临时统筹');
      expect(leaderSeatBadgeText(activeProxy.actingLeaderMember!, activeProxy), '当值');
      // 休假中原統籌的 memberStateLabel 為「休假中」，不落回「待命」。
      expect(memberStateLabel(activeProxy.primaryLeader!), '休假中');
      expect(isPrimaryLeaderOnVacation(activeProxy.primaryLeader!, activeProxy), isTrue);

      // 封存／已卸任的舊代理席位（leaderVacation == null、isEffectiveLeader == false）絕不誤標「当值」。
      final archivedDeputy = TeamSummary.fromJson(
        _teamDetailJson(
          leadershipEpoch: 4,
          primaryLeaderSessionId: 's_lead',
          effectiveLeaderSessionId: 's_lead',
          leaderVacation: null,
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
            ),
            _memberJson(
              sessionId: 's_old_deputy',
              displayName: '临时统筹',
              role: 'member',
              agent: 'codex',
              liveState: 'sleeping',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: false,
            ),
          ],
        ),
      );
      expect(leaderSeatBadgeText(archivedDeputy.memberBySession('s_old_deputy')!, archivedDeputy), '已卸任');

      // 預設收件人指向當值臨時統籌；轉派候選排除原席與代理兩席。
      final target = resolveTeamTargetForSummary('请统筹安排下一步', activeProxy);
      expect(target.mentioned, isFalse);
      expect(target.target?.sessionId, 's_deputy');
      expect(teamComposerPlaceholder(target.target, mentioned: false, summary: activeProxy), '发给临时统筹…');
      expect(teamTargetBadgeText(target.target!, mentioned: false), '发给临时统筹');
      expect(reassignTargets(activeProxy, null).map((m) => m.sessionId).toList(), ['s_fe']);

      // 啟動選項格式：選預設時省略 model／effort／approvalMode／speed／args；非預設時附帶 speed 與 args。
      expect(leaderLeaveLaunchPayload(agent: 'claude', start: const StartOptions()), {'agent': 'claude'});
      expect(
        leaderLeaveLaunchPayload(
          agent: 'claude',
          start: const StartOptions(mode: 'manual', model: 'opus', effort: 'high', speed: 'fast'),
          profileId: 'prof_1',
        ),
        {
          'agent': 'claude',
          'profileId': 'prof_1',
          'model': 'opus',
          'effort': 'high',
          'approvalMode': 'manual',
          'speed': 'fast',
          'args': ['--permission-mode', 'default', '--model', 'opus', '--effort', 'high', '--fast-mode', 'on'],
        },
      );

      // 畸形非 List 欄位不拋 TypeError。
      expect(
        parseLeaderBusyError(const ApiError('忙', 409, {'code': 'leader_busy', 'error': '忙', 'blockers': 'not-a-list'}))
            ?.blockers,
        isEmpty,
      );
      expect(TeamLeaderLastResult.fromJson({'code': 'leader_busy', 'blockers': 123}).blockers, isEmpty);
      expect(TeamHandoffPackage.fromJson({'direction': 'outbound', 'items': 'bad'}).items, isEmpty);

      // 交接凍結中（effectiveLeaderSessionId: null、phase: handingOver）不誤發給第一位普通成員。
      final handingOver = TeamSummary.fromJson(
        _teamDetailJson(
          leadershipEpoch: 4,
          primaryLeaderSessionId: 's_lead',
          effectiveLeaderSessionId: null,
          leaderVacation: {
            'id': 'term_4',
            'phase': 'handingOver',
            'revision': 1,
            'since': null,
            'until': null,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'member',
              agent: 'codex',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: false,
            ),
            _memberJson(sessionId: 's_fe', displayName: '前端', role: 'member', sortOrder: 2),
          ],
        ),
      );
      expect(handingOver.effectiveLeader, isNull);
      expect(handingOver.connectedLeaderMember?.sessionId, 's_lead');
      expect(resolveTeamTargetForSummary('你好', handingOver).target, isNull);
      expect(leaderSeatBadgeText(handingOver.memberBySession('s_deputy')!, handingOver), '确认中');
      expect(leaderSeatBadgeText(handingOver.memberBySession('s_lead')!, handingOver), '交接中');
    });

    test('isLeaderReturnOverdue 嚴格核對 termId 與 until，舊任期或早於 until 的 409 不誤報', () {
      final vacActiveFuture = TeamSummary.fromJson(
        _teamDetailJson(
          leadershipEpoch: 5,
          primaryLeaderSessionId: 's_lead',
          actingLeader: {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'codex', 'termId': 'term_5'},
          effectiveLeaderSessionId: 's_deputy',
          leaderVacation: {
            'id': 'term_5',
            'phase': 'active',
            'revision': 2,
            'since': testNow - 3600000,
            'until': testNow + 3600000,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              liveState: 'vacation',
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'leader',
              agent: 'codex',
              liveState: 'idle',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: true,
            ),
          ],
        ),
      );
      // 尚未到回歸時間：即使詳情含手動銷假 409 的 lastResult，也不可誤報「已到回归时间」。
      final manualBusyDetail = TeamLeaderTermDetail(
        termId: 'term_5',
        phase: 'active',
        revision: 2,
        until: testNow + 3600000,
        lastResult: TeamLeaderLastResult(code: 'leader_busy', error: '忙', at: testNow - 1000),
      );
      expect(isLeaderReturnOverdue(vacActiveFuture, detail: manualBusyDetail, nowMs: testNow), isFalse);

      // 已到回歸時間，但詳情屬於舊任期 term_4，且代理目前已空閒：不誤報。
      final vacDueIdle = TeamSummary.fromJson(
        _teamDetailJson(
          leadershipEpoch: 6,
          primaryLeaderSessionId: 's_lead',
          actingLeader: {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'codex', 'termId': 'term_6'},
          effectiveLeaderSessionId: 's_deputy',
          leaderVacation: {
            'id': 'term_6',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 7200000,
            'until': testNow - 60000,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              liveState: 'vacation',
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'leader',
              agent: 'codex',
              liveState: 'idle',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: true,
            ),
          ],
        ),
      );
      final staleTermDetail = TeamLeaderTermDetail(
        termId: 'term_4',
        phase: 'active',
        revision: 2,
        lastResult: TeamLeaderLastResult(code: 'leader_busy', error: '旧任期忙', at: testNow - 1000),
      );
      expect(isLeaderReturnOverdue(vacDueIdle, detail: staleTermDetail, nowMs: testNow), isFalse);
      expect(overdueReturnBlockers(vacDueIdle, staleTermDetail), isEmpty);

      // 同任期但 lastResult.at 早於 until（例如改晚回歸時間前的手動 409）：不誤報。
      final preUntilDetail = TeamLeaderTermDetail(
        termId: 'term_6',
        phase: 'active',
        revision: 1,
        lastResult: TeamLeaderLastResult(code: 'leader_busy', error: '早于回归', at: testNow - 120000),
      );
      expect(isLeaderReturnOverdue(vacDueIdle, detail: preUntilDetail, nowMs: testNow), isFalse);

      // 同任期但詳情已過期（until 或 revision 與摘要不一致）：忽略過期詳情的 lastResult。
      final staleUntilDetail = TeamLeaderTermDetail(
        termId: 'term_6',
        phase: 'active',
        revision: 1,
        until: testNow - 120000,
        lastResult: TeamLeaderLastResult(
          code: 'leader_busy',
          error: '临时统筹正在工作',
          at: testNow - 10000,
          blockers: const [TeamLeaderBlocker(code: 'activeTurn', sessionId: 's_deputy', text: '当前轮次尚未结束')],
        ),
      );
      expect(isLeaderReturnOverdue(vacDueIdle, detail: staleUntilDetail, nowMs: testNow), isFalse);
      expect(overdueReturnBlockers(vacDueIdle, staleUntilDetail), isEmpty);

      // 同任期、與摘要一致且 lastResult.at >= until：判定逾時忙碌並取出阻擋原因。
      final validDueDetail = TeamLeaderTermDetail(
        termId: 'term_6',
        phase: 'active',
        revision: 1,
        until: testNow - 60000,
        lastResult: TeamLeaderLastResult(
          code: 'leader_busy',
          error: '临时统筹正在工作',
          at: testNow - 10000,
          blockers: const [TeamLeaderBlocker(code: 'activeTurn', sessionId: 's_deputy', text: '当前轮次尚未结束')],
        ),
      );
      expect(isLeaderReturnOverdue(vacDueIdle, detail: validDueDetail, nowMs: testNow), isTrue);
      expect(overdueReturnBlockers(vacDueIdle, validDueDetail).map(leaderBlockerText).toList(), ['当前轮次尚未结束']);
    });

    test('錯誤碼文案、4000 字上限與壓縮摘要未知／截短格式化符合第 4、7 節契約', () {
      expect(leaderHandoffNoteError('a' * 4000), isNull);
      expect(leaderHandoffNoteError('a' * 4001), '交接说明最多 4000 字');

      final busyErr = ApiError('统筹正在工作，请在本轮结束后重试', 409, {
        'code': 'leader_busy',
        'error': '统筹正在工作，请在本轮结束后重试',
        'blockers': [
          {'code': 'activeTurn', 'sessionId': 's_lead', 'text': '当前轮次尚未结束'},
          {'code': 'backgroundCommand', 'sessionId': 's_lead', 'text': '仍有后台命令在运行'},
        ],
      });
      final parsedBusy = parseLeaderBusyError(busyErr);
      expect(parsedBusy?.blockers.length, 2);
      expect(parsedBusy?.blockers.map(leaderBlockerText).toList(), ['当前轮次尚未结束', '仍有后台命令在运行']);

      expect(leaderLeaveFailureMessage(const ApiError('', 400, {'code': 'invalid_until'})), '回归时间必须晚于当前时间');
      expect(leaderLeaveFailureMessage(const ApiError('', 400, {'code': 'unsupported_launch'})), '所选 CLI 不支持这组启动选项');
      expect(leaderLeaveFailureMessage(const ApiError('', 403, {'code': 'not_effective_leader'})), '当前会话没有此项交接权限');
      expect(leaderLeaveFailureMessage(const ApiError('', 409, {'code': 'control_required'})), '请先取得本设备的输入权');
      expect(leaderLeaveFailureMessage(const ApiError('', 409, {'code': 'stale_revision'})), '交接内容已变化，请刷新后重试');
      expect(leaderLeaveFailureMessage(const ApiError('', 409, {'code': 'request_conflict'})), '同一请求的内容已变化，请重新操作');
      expect(isLeaderLeaveRequestConflictError(const ApiError('', 409, {'code': 'request_conflict'})), isTrue);
      expect(leaderLeaveFailureMessage(const ApiError('', 409, {'code': 'leave_in_progress'})), '已有交接正在进行');
      expect(leaderLeaveFailureMessage(const ApiError('', 409, {'code': 'nested_leave'})), '临时统筹不能休假');
      expect(leaderLeaveFailureMessage(const ApiError('', 409, {'code': 'quota_exhausted'})), '当前额度不足，可手动填写或留空');
      expect(leaderLeaveFailureMessage(const ApiError('', 409, {'code': 'archived'})), '团队已归档');

      expect(
        formatCompactSummaryMeta(
          TeamCompactSummary(status: 'available', text: '摘要内容', at: testNow - 600000, uncoveredTurns: null),
          nowLocal: debugVacationNowLocal(),
          utcOffset: debugVacationUtcOffset,
        ),
        contains('后续轮数未知'),
      );
      expect(
        formatCompactSummaryMeta(
          TeamCompactSummary(
            status: 'available',
            text: '头部\n〔摘要已截短〕\n尾部',
            at: testNow - 600000,
            uncoveredTurns: 3,
            countExact: false,
            truncated: true,
          ),
          nowLocal: debugVacationNowLocal(),
          utcOffset: debugVacationUtcOffset,
        ),
        allOf(contains('后续轮数未知'), isNot(contains('之后至少')), contains('摘要已截短')),
      );
      expect(
        formatCompactSummaryMeta(
          TeamCompactSummary(
            status: 'available',
            text: '摘要内容',
            at: testNow - 600000,
            uncoveredTurns: 3,
            countExact: true,
          ),
          nowLocal: debugVacationNowLocal(),
          utcOffset: debugVacationUtcOffset,
        ),
        contains('之后有 3 轮未包含'),
      );
      expect(formatCompactSummaryMeta(const TeamCompactSummary(status: 'notFound')), '未取得此会话的压缩摘要');
      expect(formatCompactSummaryMeta(const TeamCompactSummary(status: 'unsupported')), '当前 CLI 暂不支持读取压缩摘要');
      expect(formatCompactSummaryMeta(const TeamCompactSummary(status: 'unreadable')), '在可读取的记录范围内未找到摘要');
    });
  });

  group('交接中畫面外另一席審批可見與成員狀態不覆蓋', () {
    testWidgets('handingOver 時候任審批卡與「等你批准」可見；returning 時原統籌審批卡同樣可見', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // 1. handingOver：畫面在原統籌 s_lead，候任臨時統籌 s_deputy 有未決 approval 事件（team handoff accept）。
      final handoverApi = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 2,
          primaryLeaderSessionId: 's_lead',
          effectiveLeaderSessionId: null,
          leaderVacation: {
            'id': 'term_2',
            'phase': 'handingOver',
            'revision': 1,
            'since': null,
            'until': null,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              liveState: 'idle',
              sortOrder: 0,
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'member',
              agent: 'codex',
              liveState: 'waiting_approval',
              pendingApprovals: 1,
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: false,
            ),
          ],
          events: [
            {
              'seq': 10,
              'teamId': 'team_1',
              'kind': 'approval',
              'sessionId': 's_deputy',
              'payload': {
                'approvalId': 'ap_deputy_1',
                'tool': 'Bash',
                'summary': 'tap-code-server team handoff accept --term term_2 --revision 1',
              },
              'createdAt': testNow - 2000,
            },
          ],
        );
      final handoverSpace = _makeSpace(handoverApi);
      final draft = TextEditingController();
      final focus = FocusNode();
      addTearDown(draft.dispose);
      addTearDown(focus.dispose);

      late TeamLead lead;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              lead = TeamLead(
                space: handoverSpace,
                setup: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
                draft: draft,
                focus: focus,
                contextOf: () => context,
                onMissing: (_) {},
                reveal: (_) {},
                openInspector: (_, {verifyJob}) {},
                screenSessionId: 's_lead',
              );
              return ListenableBuilder(
                listenable: lead,
                builder: (ctx, _) => Row(
                  children: [
                    Expanded(child: Column(children: lead.pending(ctx))),
                    SizedBox(
                      width: 340,
                      child: lead.inspector(tab: TeamInspectorTab.members, onTab: (_) {}, onClose: () {}),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );
      addTearDown(lead.dispose);
      await tester.pumpAndSettle();

      // 候任審批卡出現在 TeamLead.pending() 與 teamSessionLayout 中，且檢查器保留「等你批准」。
      expect(lead.layout.cards.any((c) => c.sessionId == 's_deputy' && c.approvals.isNotEmpty), isTrue);
      expect(find.textContaining('team handoff accept'), findsWidgets);
      expect(find.text('临时统筹'), findsWidgets);
      expect(find.text('确认中'), findsOneWidget);
      expect(find.text('Codex · 等你批准'), findsOneWidget);
      // 交接凍結無收件人時 toLeader() 回 false，不直接送進 CLI。
      expect(lead.toLeader(), isFalse);

      // 2. returning：畫面在代理 s_deputy，原統籌 s_lead 有未決 approval 事件（確認回程交接包）。
      final returnApi = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 3,
          primaryLeaderSessionId: 's_lead',
          actingLeader: {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'codex', 'termId': 'term_2'},
          effectiveLeaderSessionId: null,
          leaderVacation: {
            'id': 'term_2',
            'phase': 'returning',
            'revision': 2,
            'since': testNow - 3600000,
            'until': null,
            'deputySessionId': 's_deputy',
            'handoffRevision': 2,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              liveState: 'waiting_approval',
              pendingApprovals: 1,
              sortOrder: 0,
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'member',
              agent: 'codex',
              liveState: 'idle',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: false,
            ),
          ],
          events: [
            {
              'seq': 20,
              'teamId': 'team_1',
              'kind': 'approval',
              'sessionId': 's_lead',
              'payload': {
                'approvalId': 'ap_primary_1',
                'tool': 'Bash',
                'summary': 'tap-code-server team handoff accept --term term_2 --revision 2',
              },
              'createdAt': testNow - 1000,
            },
          ],
        );
      final returnSpace = _makeSpace(returnApi);
      late TeamLead returnLead;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              returnLead = TeamLead(
                space: returnSpace,
                setup: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
                draft: draft,
                focus: focus,
                contextOf: () => context,
                onMissing: (_) {},
                reveal: (_) {},
                openInspector: (_, {verifyJob}) {},
                screenSessionId: 's_deputy',
              );
              return ListenableBuilder(
                listenable: returnLead,
                builder: (ctx, _) => Row(
                  children: [
                    Expanded(child: Column(children: returnLead.pending(ctx))),
                    SizedBox(
                      width: 340,
                      child: returnLead.inspector(tab: TeamInspectorTab.members, onTab: (_) {}, onClose: () {}),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );
      addTearDown(returnLead.dispose);
      await tester.pumpAndSettle();

      expect(returnLead.layout.cards.any((c) => c.sessionId == 's_lead' && c.approvals.isNotEmpty), isTrue);
      expect(find.textContaining('team handoff accept --term term_2 --revision 2'), findsWidgets);
      expect(find.text('原统筹'), findsWidgets);
      expect(find.text('回归中'), findsOneWidget);
      expect(find.text('Claude Code · 等你批准'), findsOneWidget);
    });
  });

  group('舊後端不顯示全員休假提示與新入口，電腦畫面僅顯示一次', () {
    testWidgets('舊後端（無能力旗標）全員普通成員休假時，團隊頁、統籌橫幅與檢查器皆不顯示新提示與入口', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final legacyApi = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          includeLeadershipFields: false,
          members: [
            _memberJson(sessionId: 's_lead', displayName: '统筹', role: 'leader'),
            _memberJson(
              sessionId: 's_fe',
              displayName: '前端',
              role: 'member',
              liveState: 'sleeping',
              sortOrder: 1,
              vacation: {'since': testNow - 3600000, 'until': null},
            ),
          ],
        );
      final legacySpace = _makeSpace(legacyApi, teamLeaderLeave: false);

      await tester.pumpWidget(
        _app(TeamScreen(space: legacySpace, teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {})),
      );
      await tester.pumpAndSettle();

      // 團隊頁頂部不顯示「当前没有可接任务的成员」。
      expect(find.text(teamAllMembersOnVacationText), findsNothing);

      // 打開右側檢查器並切到「成员」：亦不顯示提示，點進原統籌不顯示「开启休假」與「统筹休假」。
      await tester.tap(find.bySemanticsLabel('切换检查器'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('成员'));
      await tester.pumpAndSettle();
      expect(find.text(teamAllMembersOnVacationText), findsNothing);

      await tester.tap(find.descendant(of: find.byType(TeamInspector), matching: find.text('统筹')));
      await tester.pumpAndSettle();
      expect(find.text('开启休假'), findsNothing);
      expect(find.text('统筹休假'), findsNothing);

      // TeamLead.leaderBanner 在舊後端同樣為 null。
      final draft = TextEditingController();
      final focus = FocusNode();
      addTearDown(draft.dispose);
      addTearDown(focus.dispose);
      late TeamLead legacyLead;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              legacyLead = TeamLead(
                space: legacySpace,
                setup: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
                draft: draft,
                focus: focus,
                contextOf: () => context,
                onMissing: (_) {},
                reveal: (_) {},
                openInspector: (_, {verifyJob}) {},
                screenSessionId: 's_lead',
              );
              return legacyLead.leaderBanner(context, activeTab: LeaderTab.chat) ?? const SizedBox.shrink();
            },
          ),
        ),
      );
      addTearDown(legacyLead.dispose);
      await tester.pumpAndSettle();
      expect(find.text(teamAllMembersOnVacationText), findsNothing);
    });
  });

  group('統籌休假對話框互動、草稿競態、冪等重試與送出保護', () {
    testWidgets('409 leader_busy 多原因逐條列出並附原會話入口，且預設啟動選項不送 default／auto', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              liveState: 'running',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
            ),
            _memberJson(sessionId: 's_fe', displayName: '前端', role: 'member', sortOrder: 1),
          ],
        )
        ..startFailure = const ApiError('统筹正在工作，请在本轮结束后重试', 409, {
          'code': 'leader_busy',
          'error': '统筹正在工作，请在本轮结束后重试',
          'blockers': [
            {'code': 'activeTurn', 'sessionId': 's_lead', 'text': '当前轮次尚未结束'},
            {'code': 'backgroundCommand', 'sessionId': 's_lead', 'text': '仍有后台命令在运行'},
            {'code': 'approval', 'sessionId': 's_lead', 'text': '等待批准或回答'},
          ],
        });
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      final openedSessions = <String>[];

      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: TapButton(
                label: '打开休假框',
                onPressed: () => showLeaderLeaveSheet(
                  context,
                  space: space,
                  controller: controller,
                  summary: controller.summary!,
                  onOpenSession: openedSessions.add,
                  controlContext: () => (page: 'p_dev', ownerKey: 'ok_1'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开休假框'));
      await tester.pumpAndSettle();

      expect(find.text('临时统筹（另开新会话）'), findsOneWidget);
      await tester.tap(find.text('开始休假'));
      await tester.pumpAndSettle();

      // 驗證送出格式：預設選項不帶 model／effort／approvalMode／speed／args。
      final postLeave = api.requests.lastWhere((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/leader-leave');
      final postBody = (postLeave.$3 as Map).cast<String, dynamic>();
      expect(postBody.containsKey('model'), isFalse);
      expect(postBody.containsKey('effort'), isFalse);
      expect(postBody.containsKey('approvalMode'), isFalse);
      expect(postBody.containsKey('speed'), isFalse);
      expect(postBody.containsKey('args'), isFalse);

      expect(find.text('统筹正在工作，请在本轮结束后重试'), findsOneWidget);
      expect(find.text('当前轮次尚未结束'), findsOneWidget);
      expect(find.text('仍有后台命令在运行'), findsOneWidget);
      expect(find.text('等待批准或回答'), findsOneWidget);
      expect(find.text('进入原统筹会话'), findsOneWidget);

      await tester.tap(find.text('进入原统筹会话'));
      await tester.pumpAndSettle();
      expect(openedSessions, ['s_lead']);
      expect(api.requests.where((r) => r.$2.contains('interrupt') || r.$2.contains('approval')), isEmpty);
    });

    testWidgets('點進輸入框不算已修改、晚到舊草稿回應被丟棄、本地編輯保留原修訂號、保存中打字於送出前再存、冪等重試與送出中禁止關閉', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final firstGetCompleter = Completer<Map<String, dynamic>>();
      var getCount = 0;
      final putCompleter = Completer<Map<String, dynamic>>();
      var putCount = 0;
      final startCompleter = Completer<Map<String, dynamic>>();
      var startAttempts = 0;

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
            ),
          ],
        );
      api.onGetDraft = (path) async {
        getCount++;
        if (getCount == 1) {
          // 第一次 GET 故意晚到，回傳較舊的 writing 狀態。
          return firstGetCompleter.future;
        }
        return {'draft': api.drafts['outbound']};
      };
      api.onPutDraft = (path, body) async {
        putCount++;
        if (putCount == 1) {
          return putCompleter.future;
        }
        final nextRev = (body['expectedDraftRevision'] as int? ?? 0) + 1;
        final saved = <String, Object?>{
          'id': 'draft_outbound_1',
          'direction': 'outbound',
          'state': 'ready',
          'revision': nextRev,
          'text': body['text'],
          'updatedAt': testNow + 3000,
          'error': null,
        };
        api.drafts['outbound'] = saved;
        return {'draft': saved};
      };
      api.onPostStart = (path, body) async {
        startAttempts++;
        if (startAttempts == 1) {
          throw const ApiError.unreachable();
        }
        return startCompleter.future;
      };

      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);

      late BuildContext rootContext;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              rootContext = context;
              return Center(
                child: TapButton(
                  label: '打开休假框',
                  onPressed: () => showLeaderLeaveSheet(
                    context,
                    space: space,
                    controller: controller,
                    summary: controller.summary!,
                    onOpenSession: (_) {},
                  ),
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开休假框'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 推送較新的 ready 草稿（觸發第 2 次 GET，先完成）。
      api.drafts['outbound'] = {
        'id': 'draft_outbound_1',
        'direction': 'outbound',
        'state': 'ready',
        'revision': 2,
        'text': '最新草稿内容',
        'updatedAt': testNow + 1000,
        'error': null,
      };
      api.detailJson = {
        ...api.detailJson,
        'revision': 5,
        'leaderHandoffDraft': {
          'id': 'draft_outbound_1',
          'direction': 'outbound',
          'state': 'ready',
          'revision': 2,
          'updatedAt': testNow + 1000,
          'error': null,
        },
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await tester.pumpAndSettle();
      expect(find.text('最新草稿内容'), findsOneWidget);

      // 此時第一次慢 GET 才返回較舊的 writing：必須被序號丟棄，不覆蓋 ready 與正文！
      firstGetCompleter.complete({
        'draft': {
          'id': 'draft_outbound_1',
          'direction': 'outbound',
          'state': 'writing',
          'revision': 1,
          'text': '旧版草稿',
          'updatedAt': testNow,
          'error': null,
        },
      });
      await tester.pumpAndSettle();
      expect(find.text('正在撰写交接说明'), findsNothing);
      expect(find.text('最新草稿内容'), findsOneWidget);

      // 只是點進輸入框移動游標：不可標記已修改，不出現「保存草稿」。
      await tester.tap(find.byType(EditableText));
      await tester.pumpAndSettle();
      expect(find.text('保存草稿'), findsNothing);

      // 使用者編輯文字後，遠端推送 revision 3：不覆蓋輸入框，提示「交接内容已变化」，PUT 仍帶原本看到的 revision 2。
      await tester.enterText(find.byType(EditableText), '第一版编辑');
      await tester.pumpAndSettle();
      expect(find.text('保存草稿'), findsOneWidget);

      api.drafts['outbound'] = {
        'id': 'draft_outbound_1',
        'direction': 'outbound',
        'state': 'ready',
        'revision': 3,
        'text': '另一台设备写的新版',
        'updatedAt': testNow + 2000,
        'error': null,
      };
      api.detailJson = {
        ...api.detailJson,
        'revision': 6,
        'leaderHandoffDraft': {
          'id': 'draft_outbound_1',
          'direction': 'outbound',
          'state': 'ready',
          'revision': 3,
          'updatedAt': testNow + 2000,
          'error': null,
        },
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await tester.pumpAndSettle();
      expect(find.text('交接内容已变化'), findsOneWidget);
      expect(find.text('第一版编辑'), findsOneWidget);

      // 按「保存草稿」（PUT 進行中先不返回），驗證 PUT 帶 expectedDraftRevision == 2。
      await tester.tap(find.text('保存草稿'));
      await tester.pump();
      final firstPut = api.requests.lastWhere((r) => r.$1 == 'PUT');
      expect((firstPut.$3 as Map)['expectedDraftRevision'], 2);

      // 保存回應回來前使用者繼續打字 → 回應回來後 _noteDirty 維持為真，按「开始休假」會再次保存最新文字後才凍結！
      await tester.enterText(find.byType(EditableText), '保存途中追加的新文字');
      await tester.pump();
      putCompleter.complete({
        'draft': {
          'id': 'draft_outbound_1',
          'direction': 'outbound',
          'state': 'ready',
          'revision': 3,
          'text': '第一版编辑',
          'updatedAt': testNow + 2500,
          'error': null,
        },
      });
      await tester.pumpAndSettle();
      expect(find.text('保存草稿'), findsOneWidget);

      // 按「开始休假」：先自動 PUT 最新文字（revision 3 -> 4），再 POST L（第 1 次遇到暫時性 unreachable 錯誤）。
      await tester.tap(find.text('开始休假'));
      await tester.pumpAndSettle();
      final secondPut = api.requests.lastWhere((r) => r.$1 == 'PUT');
      expect((secondPut.$3 as Map)['text'], '保存途中追加的新文字');
      expect((secondPut.$3 as Map)['expectedDraftRevision'], 3);

      final firstStart = api.requests.lastWhere((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/leader-leave');
      final firstReqId = (firstStart.$3 as Map)['requestId'] as String;
      expect((firstStart.$3 as Map)['draftRevision'], 4);

      // 暫時性失敗後直接再按「开始休假」：必須沿用同一個 requestId，且送出期間無法關閉對話框！
      await tester.tap(find.text('开始休假'));
      await tester.pump();
      final secondStart = api.requests.lastWhere((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/leader-leave');
      expect((secondStart.$3 as Map)['requestId'], firstReqId);

      // 模擬按關閉／Esc／點遮罩（皆呼叫 maybePop）：送出期間應被 PopScope 攔下，對話框與「正在开启…」仍留在畫面上。
      await Navigator.of(rootContext).maybePop();
      await tester.pump();
      expect(find.text('临时统筹（另开新会话）'), findsOneWidget);
      expect(find.text('正在开启…'), findsOneWidget);

      // 送出完成後對話框正常收起。
      startCompleter.complete({'termId': 'term_1', 'phase': 'handingOver', 'revision': 1, 'leadershipEpoch': 1});
      await tester.pumpAndSettle();
      expect(find.text('临时统筹（另开新会话）'), findsNothing);
    });

    testWidgets('writing → ready 自動刷新、留空送出與額度不足停用撰寫按鈕', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
            ),
          ],
        );
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: TapButton(
                label: '打开休假框',
                onPressed: () => showLeaderLeaveSheet(
                  context,
                  space: space,
                  controller: controller,
                  summary: controller.summary!,
                  onOpenSession: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开休假框'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('请统筹撰写交接说明'));
      await tester.pumpAndSettle();
      expect(find.text('正在撰写交接说明'), findsOneWidget);
      expect(tester.widget<TapButton>(find.widgetWithText(TapButton, '开始休假')).onPressed, isNull);

      api.drafts['outbound'] = {
        'id': 'draft_outbound_1',
        'direction': 'outbound',
        'state': 'ready',
        'revision': 2,
        'text': '1. 进度：T203 开发中。',
        'updatedAt': testNow + 1000,
        'error': null,
      };
      api.detailJson = {
        ...api.detailJson,
        'revision': 10,
        'leaderHandoffDraft': {
          'id': 'draft_outbound_1',
          'direction': 'outbound',
          'state': 'ready',
          'revision': 2,
          'updatedAt': testNow + 1000,
          'error': null,
        },
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await tester.pumpAndSettle();

      expect(find.text('正在撰写交接说明'), findsNothing);
      expect(find.text('1. 进度：T203 开发中。'), findsOneWidget);
      expect(tester.widget<TapButton>(find.widgetWithText(TapButton, '开始休假')).onPressed, isNotNull);

      // 點「清空」留空後點「开始休假」：PUT 清空草稿，POST L 不帶 draftId。
      await tester.tap(find.text('清空'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('开始休假'));
      await tester.pumpAndSettle();
      final postLeave = api.requests.lastWhere((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/leader-leave');
      expect((postLeave.$3 as Map).containsKey('draftId'), isFalse);

      // 原統籌額度耗盡時停用撰寫按鈕，但仍可開始休假。
      final quotaApi = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              liveState: 'quota_exhausted',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
              quota: {'exhausted': true, 'resetsAt': testNow + 3600000},
            ),
          ],
        );
      final quotaSpace = _makeSpace(quotaApi);
      final quotaCtrl = TeamController(space: quotaSpace, teamId: 'team_1');
      addTearDown(quotaCtrl.dispose);
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: TapButton(
                label: '打开额度不足框',
                onPressed: () => showLeaderLeaveSheet(
                  context,
                  space: quotaSpace,
                  controller: quotaCtrl,
                  summary: quotaCtrl.summary!,
                  onOpenSession: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开额度不足框'));
      await tester.pumpAndSettle();
      expect(find.text('当前额度不足，可手动填写或留空'), findsOneWidget);
      expect(tester.widget<TapButton>(find.widgetWithText(TapButton, '请统筹撰写交接说明')).onPressed, isNull);
      expect(tester.widget<TapButton>(find.widgetWithText(TapButton, '开始休假')).onPressed, isNotNull);
    });

    testWidgets('交接詳情顯示候任確認中、壓縮摘要未知輪數與截短提示，以及清單分頁載入', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 2,
          effectiveLeaderSessionId: null,
          leaderVacation: {
            'id': 'term_2',
            'phase': 'handingOver',
            'revision': 1,
            'since': null,
            'until': null,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'member',
              leadershipSeat: 'deputy',
              isEffectiveLeader: false,
              sortOrder: 1,
            ),
          ],
        )
        ..termDetailJson = {
          'termId': 'term_2',
          'phase': 'handingOver',
          'revision': 1,
          'leadershipEpoch': 2,
          'primaryLeaderSessionId': 's_lead',
          'deputySessionId': 's_deputy',
          'effectiveLeaderSessionId': null,
          'handoff': {
            'direction': 'outbound',
            'revision': 1,
            'asOfSeq': 42,
            'note': '优先验收 T203 前端界面。',
            'items': [
              {'kind': 'task', 'code': 'T203', 'title': '统筹休假前端界面', 'status': 'running'},
            ],
            'nextCursor': 'cur_2',
            'compactSummary': {
              'status': 'available',
              'text': '已完成设计定案。\n〔摘要已截短〕\n待继续第一批实作。',
              'at': testNow - 1800000,
              'uncoveredTurns': null,
              'countExact': false,
              'truncated': true,
            },
          },
        }
        ..termDetailPage2Json = {
          'termId': 'term_2',
          'phase': 'handingOver',
          'revision': 1,
          'leadershipEpoch': 2,
          'handoff': {
            'direction': 'outbound',
            'revision': 1,
            'asOfSeq': 42,
            'items': [
              {'kind': 'task', 'code': 'T204', 'title': '后端权限路由', 'status': 'running'},
            ],
            'nextCursor': null,
          },
        };
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: TapButton(
                label: '查看交接详情',
                onPressed: () => showLeaderHandoffDetailSheet(
                  context,
                  controller: controller,
                  termId: 'term_2',
                  onOpenSession: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('查看交接详情'));
      await tester.pumpAndSettle();

      expect(find.text('正在交接 · 候任确认中'), findsOneWidget);
      expect(find.textContaining('后续轮数未知'), findsOneWidget);
      expect(find.textContaining('摘要已截短'), findsWidgets);
      expect(find.text('背景资料，以当前任务清单为准'), findsOneWidget);
      expect(find.text('T203'), findsOneWidget);

      await tester.tap(find.text('加载更多'));
      await tester.pumpAndSettle();
      expect(find.text('T204'), findsOneWidget);
    });

    testWidgets('代理當值無重複標籤、電腦畫面全員休假僅出現一次、到期自動讀詳情、PATCH 改回歸時間、銷假 409 與 @ 原統籌提示', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 5,
          primaryLeaderSessionId: 's_lead',
          actingLeader: {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'codex', 'termId': 'term_5'},
          effectiveLeaderSessionId: 's_deputy',
          leaderVacation: {
            'id': 'term_5',
            'phase': 'active',
            'revision': 2,
            'since': testNow - 7200000,
            'until': testNow - 60000,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              liveState: 'vacation',
              sortOrder: 0,
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
              vacation: {'since': testNow - 7200000, 'until': testNow - 60000},
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'leader',
              agent: 'codex',
              liveState: 'running',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: true,
            ),
            _memberJson(
              sessionId: 's_fe',
              displayName: '前端',
              role: 'member',
              liveState: 'sleeping',
              sortOrder: 2,
              vacation: {'since': testNow - 3600000, 'until': null},
            ),
          ],
        )
        ..termDetailJson = {
          'termId': 'term_5',
          'phase': 'active',
          'revision': 2,
          'until': testNow - 60000,
          'lastResult': {
            'code': 'leader_busy',
            'error': '临时统筹正在工作，请在本轮结束后重试',
            'at': testNow - 30000,
            'blockers': [
              {'code': 'activeTurn', 'sessionId': 's_deputy', 'text': '当前轮次尚未结束'},
            ],
          },
        }
        ..returnFailure = const ApiError('临时统筹正在工作，请在本轮结束后重试', 409, {
          'code': 'leader_busy',
          'error': '临时统筹正在工作，请在本轮结束后重试',
          'blockers': [
            {'code': 'activeTurn', 'sessionId': 's_deputy', 'text': '当前轮次尚未结束'},
            {'code': 'approval', 'sessionId': 's_deputy', 'text': '等待批准或回答'},
          ],
        });
      final space = _makeSpace(api, teamLeaderLeave: true);
      final openedSessions = <String>[];

      await tester.pumpWidget(
        _app(TeamScreen(space: space, teamId: 'team_1', onOpenSession: openedSessions.add, onArchived: () {})),
      );
      await tester.pumpAndSettle();

      // 到期 active 自動呼叫 GET L/{termId} 並顯示原因。
      expect(api.requests.any((r) => r.$1 == 'GET' && r.$2 == '/teams/team_1/leader-leave/term_5'), isTrue);
      expect(find.text(leaderReturnOverdueBusyText), findsOneWidget);
      expect(find.text('当前轮次尚未结束'), findsOneWidget);
      expect(find.text(teamAllMembersOnVacationText), findsOneWidget);

      // 打開右側檢查器並切到「成员」：電腦畫面「当前没有可接任务的成员」嚴格只出現一次！
      await tester.tap(find.bySemanticsLabel('切换检查器'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('成员'));
      await tester.pumpAndSettle();
      expect(find.text(teamAllMembersOnVacationText), findsOneWidget);

      // 檢查無重複標籤：檢查器內代理標題為「临时统筹」、徽章「当值」、狀態列「Codex · 统筹中」；不出現「临时统筹 · 当值」。
      final inspector = find.byType(TeamInspector);
      expect(find.text('临时统筹 · 当值'), findsNothing);
      expect(find.descendant(of: inspector, matching: find.text('临时统筹')), findsOneWidget);
      expect(find.descendant(of: inspector, matching: find.text('当值')), findsOneWidget);
      expect(find.descendant(of: inspector, matching: find.text('Codex · 统筹中')), findsOneWidget);
      // 休假生效期間的原統籌預設折疊於底部「已休假（N）」分組，點擊展開後即可查看與點進詳情。
      expect(find.descendant(of: inspector, matching: find.text('原统筹')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('inspector-vacation-group:team_1')));
      await tester.pumpAndSettle();
      expect(find.descendant(of: inspector, matching: find.text('原统筹')), findsOneWidget);
      expect(find.descendant(of: inspector, matching: find.textContaining('休假中，由临时统筹代理')), findsOneWidget);

      // 點進原統籌詳情修改回歸時間為手動銷假（PATCH L/{termId} 帶打開編輯器時記下的 expectedRevision: 2）。
      await tester.tap(find.descendant(of: inspector, matching: find.text('原统筹')));
      await tester.pumpAndSettle();
      // 統籌休假排在成員資訊與角色說明之後，先捲到那裡。
      await tester.scrollUntilVisible(
        find.text('修改回归时间'),
        200,
        scrollable: find.descendant(of: find.byType(TeamMemberDetail), matching: find.byType(Scrollable)).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('修改回归时间'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手动销假'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存回归时间'));
      await tester.pumpAndSettle();
      final patchReq = api.requests.lastWhere((r) => r.$1 == 'PATCH' && r.$2 == '/teams/team_1/leader-leave/term_5');
      expect((patchReq.$3 as Map)['expectedRevision'], 2);

      // 打開回程銷假對話框：按鈕為「请临时统筹撰写交接说明」；送出遇 409 leader_busy 逐條列出原因與「进入临时统筹会话」。
      await tester.tap(find.text('销假').first);
      await tester.pumpAndSettle();
      expect(find.text('请临时统筹撰写交接说明'), findsOneWidget);
      await tester.tap(find.text('确认销假'));
      await tester.pumpAndSettle();
      expect(find.text('临时统筹正在工作，请在本轮结束后重试'), findsOneWidget);
      expect(find.text('当前轮次尚未结束'), findsOneWidget);
      expect(find.text('等待批准或回答'), findsOneWidget);
      expect(find.text('进入临时统筹会话'), findsOneWidget);

      await tester.tap(find.text('进入临时统筹会话'));
      await tester.pumpAndSettle();
      expect(openedSessions, ['s_deputy']);

      // 驗證 @ 休假中原統籌：mentionItems 顯示「休假中」，aside 提示不可直接發送給原統籌。
      final draft = TextEditingController(text: '@统筹 你好');
      final focus = FocusNode();
      addTearDown(draft.dispose);
      addTearDown(focus.dispose);
      late TeamLead activeLead;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              activeLead = TeamLead(
                space: space,
                setup: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
                draft: draft,
                focus: focus,
                contextOf: () => context,
                onMissing: (_) {},
                reveal: (_) {},
                openInspector: (_, {verifyJob}) {},
                screenSessionId: 's_deputy',
              );
              return ListenableBuilder(
                listenable: activeLead,
                builder: (_, _) => activeLead.aside() ?? const SizedBox.shrink(),
              );
            },
          ),
        ),
      );
      addTearDown(activeLead.dispose);
      await tester.pumpAndSettle();
      final mentionPrimary = activeLead.mentionItems('').firstWhere((item) => item.insert == '统筹');
      expect(mentionPrimary.hint, '休假中');
      expect(find.text(teamPrimaryLeaderVacationMentionHint), findsOneWidget);
    });
  });

  group('統籌休假交接邊界處理', () {
    testWidgets('舊後端比對：側欄顯示「架构统筹 · 统筹」，團隊現場僅顯示「架构统筹」與 main 一致', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final legacyDetail = _teamDetailJson(
        includeLeadershipFields: false,
        members: [
          _memberJson(sessionId: 's_lead', displayName: '架构统筹', role: 'leader', liveState: 'running', sortOrder: 0),
          _memberJson(sessionId: 's_fe', displayName: '前端', role: 'member', liveState: 'idle', sortOrder: 1),
        ],
      );
      final legacyApi = _LeaderLeaveApi()..detailJson = legacyDetail;
      final legacySpace = _makeSpace(legacyApi, teamLeaderLeave: false);

      // 1. 團隊現場（TeamLivePanel）：舊後端下統籌僅顯示「架构统筹」，不多出「 · 统筹」。
      final draft = TextEditingController();
      final focus = FocusNode();
      addTearDown(draft.dispose);
      addTearDown(focus.dispose);
      late TeamLead lead;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              lead = TeamLead(
                space: legacySpace,
                setup: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
                draft: draft,
                focus: focus,
                contextOf: () => context,
                onMissing: (_) {},
                reveal: (_) {},
                openInspector: (_, {verifyJob}) {},
                screenSessionId: 's_lead',
              );
              return TeamLivePanel(lead: lead, close: () {}, onPending: () {});
            },
          ),
        ),
      );
      addTearDown(lead.dispose);
      await tester.pumpAndSettle();

      expect(find.text('架构统筹'), findsOneWidget);
      expect(find.text('架构统筹 · 统筹'), findsNothing);

      // 2. 側欄（Sidebar）：舊後端下統籌顯示「架构统筹 · 统筹」，與 main 一致。
      final wsApi = PagesApi({'GET /teams/team_1': (uri, body) => legacyDetail});
      final workspace = PagesWorkspace(wsApi);
      workspace.space.capabilities = const {'teams': true, 'teamLeaderLeave': false};
      workspace.space.teams = [TeamSummary.fromJson(legacyDetail)];
      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 280,
            child: Sidebar(
              workspace: workspace,
              activeId: null,
              openIds: const {},
              onSelect: (_) {},
              onClose: () {},
              onNew: (_) {},
              onMissing: (_) {},
              onRemoved: (_) {},
              mobile: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('架构统筹 · 统筹'), findsOneWidget);
      expect(find.text('架构统筹'), findsNothing);
    });

    testWidgets('非當值統籌送出前即攔下且 409 業務拒絕絕不誤判為輸入權被拿走', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // 純函式判定：僅 control_required 或 LeaderControlDenial 文案視為輸入權被拒。
      expect(isLeaderControlDeniedError(const ApiError('', 409, {'code': 'control_required'})), isTrue);
      expect(isLeaderControlDeniedError(const ApiError('输入权属于其他设备，请先切换到这台', 409)), isTrue);
      expect(isLeaderControlDeniedError(const ApiError('控制权保留在另一台设备，请先切换到这台', 409)), isTrue);
      expect(isLeaderControlDeniedError(const ApiError('当前设备尚未取得输入权，请先切换到这台', 409)), isTrue);
      expect(isLeaderControlDeniedError(const ApiError('统筹休假中', 409)), isFalse);
      expect(isLeaderControlDeniedError(const ApiError('该统筹不在当值', 409)), isFalse);
      expect(isLeaderControlDeniedError(const ApiError('团队已归档', 409, {'code': 'archived'})), isFalse);
      expect(isLeaderControlDeniedError(const ApiError('统筹休假中', 409, {'code': 'leader_on_vacation'})), isFalse);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 3,
          primaryLeaderSessionId: 's_lead',
          actingLeader: {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'codex', 'termId': 'term_3'},
          effectiveLeaderSessionId: 's_deputy',
          leaderVacation: {
            'id': 'term_3',
            'phase': 'active',
            'revision': 2,
            'since': testNow - 3600000,
            'until': testNow + 3600000,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              liveState: 'vacation',
              sortOrder: 0,
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
              vacation: {'since': testNow - 3600000, 'until': testNow + 3600000},
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'leader',
              agent: 'codex',
              liveState: 'running',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: true,
            ),
          ],
        );
      final space = _makeSpace(api, teamLeaderLeave: true, teamLeaderControl: true);
      final draft = TextEditingController();
      final focus = FocusNode();
      addTearDown(draft.dispose);
      addTearDown(focus.dispose);

      late TeamLead lead;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) {
              lead = TeamLead(
                space: space,
                setup: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
                draft: draft,
                focus: focus,
                contextOf: () => context,
                onMissing: (_) {},
                reveal: (_) {},
                openInspector: (_, {verifyJob}) {},
                screenSessionId: 's_deputy',
              );
              return const SizedBox.expand();
            },
          ),
        ),
      );
      addTearDown(lead.dispose);
      await tester.pumpAndSettle();

      final deniedCalls = <ApiError>[];

      // 1. @ 休假中原統籌：送出前攔下，不打 API、不觸發 onControlDenied，並顯示原因提示。
      final sentPrimary = await lead.send('@统筹 请处理一下', page: 'p1', ownerKey: 'ok1', onControlDenied: deniedCalls.add);
      await tester.pump();
      expect(sentPrimary, isFalse);
      expect(deniedCalls, isEmpty);
      expect(api.requests.where((r) => r.$2 == '/teams/team_1/messages'), isEmpty);
      expect(find.text(teamPrimaryLeaderVacationMentionHint), findsOneWidget);

      // 2. 送給當值統籌但後端回 409 業務錯誤（如「统筹休假中」「团队已归档」）：絕不觸發 onControlDenied。
      api.sendFailure = const ApiError('统筹休假中', 409);
      final sentVac409 = await lead.send('继续推进', page: 'p1', ownerKey: 'ok1', onControlDenied: deniedCalls.add);
      await tester.pump();
      expect(sentVac409, isFalse);
      expect(deniedCalls, isEmpty);

      api.sendFailure = const ApiError('团队已归档', 409, {'code': 'archived', 'error': '团队已归档'});
      final sentArch409 = await lead.send('继续推进', page: 'p1', ownerKey: 'ok1', onControlDenied: deniedCalls.add);
      await tester.pump();
      expect(sentArch409, isFalse);
      expect(deniedCalls, isEmpty);

      // 3. 送給當值統籌且後端回輸入權被拒（control_required 或 LeaderControlDenial）：正確觸發 onControlDenied。
      api.sendFailure = const ApiError('输入权属于其他设备，请先切换到这台', 409);
      final sentDenied = await lead.send('继续推进', page: 'p1', ownerKey: 'ok1', onControlDenied: deniedCalls.add);
      await tester.pump();
      expect(sentDenied, isFalse);
      expect(deniedCalls.length, 1);

      api.sendFailure = const ApiError('请先取得本设备的输入权', 409, {'code': 'control_required'});
      final sentDeniedCode = await lead.send('继续推进', page: 'p1', ownerKey: 'ok1', onControlDenied: deniedCalls.add);
      await tester.pump();
      expect(sentDeniedCode, isFalse);
      expect(deniedCalls.length, 2);
    });

    testWidgets('交接詳情開著時任期修訂號變更會保留舊內容並自動重讀；重讀失敗與任期結束皆不空白', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 2,
          effectiveLeaderSessionId: null,
          leaderVacation: {
            'id': 'term_2',
            'phase': 'handingOver',
            'revision': 1,
            'since': null,
            'until': null,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'member',
              leadershipSeat: 'deputy',
              isEffectiveLeader: false,
              sortOrder: 1,
            ),
          ],
          revision: 1,
        )
        ..termDetailJson = {
          'termId': 'term_2',
          'phase': 'handingOver',
          'revision': 1,
          'leadershipEpoch': 2,
          'primaryLeaderSessionId': 's_lead',
          'deputySessionId': 's_deputy',
          'effectiveLeaderSessionId': null,
          'handoff': {
            'direction': 'outbound',
            'revision': 1,
            'asOfSeq': 10,
            'note': '候任交接说明',
            'items': const [],
            'nextCursor': null,
          },
        };
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: TapButton(
                label: '查看交接详情',
                onPressed: () => showLeaderHandoffDetailSheet(
                  context,
                  controller: controller,
                  termId: 'term_2',
                  onOpenSession: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('查看交接详情'));
      await tester.pumpAndSettle();
      expect(find.text('正在交接 · 候任确认中'), findsOneWidget);
      expect(find.text('候任交接说明', findRichText: true), findsOneWidget);

      // 1. 候任確認接任：摘要階段變為 active、修訂號 +1，詳情不變空白並自動重讀更新為最新狀態。
      api.termDetailJson = {
        'termId': 'term_2',
        'phase': 'active',
        'revision': 2,
        'leadershipEpoch': 3,
        'primaryLeaderSessionId': 's_lead',
        'deputySessionId': 's_deputy',
        'effectiveLeaderSessionId': 's_deputy',
        'handoff': {
          'direction': 'outbound',
          'revision': 1,
          'asOfSeq': 10,
          'note': '已生效交接说明',
          'items': const [],
          'nextCursor': null,
        },
      };
      api.detailJson = {
        ...api.detailJson,
        'revision': 2,
        'leadershipEpoch': 3,
        'effectiveLeaderSessionId': 's_deputy',
        'leaderVacation': {
          'id': 'term_2',
          'phase': 'active',
          'revision': 2,
          'since': testNow,
          'until': null,
          'deputySessionId': 's_deputy',
          'handoffRevision': 1,
        },
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await tester.pumpAndSettle();
      expect(find.text('休假中，由临时统筹代理'), findsOneWidget);
      expect(find.text('已生效交接说明', findRichText: true), findsOneWidget);
      expect(find.text('刷新'), findsOneWidget);

      // 2. 再次修訂變更但重讀失敗：保留舊詳情內容，同時顯示錯誤訊息與「刷新」按鈕。
      api.termDetailFailure = const ApiError('网络暂时不可用', 503);
      api.detailJson = {
        ...api.detailJson,
        'revision': 3,
        'leaderVacation': {
          'id': 'term_2',
          'phase': 'active',
          'revision': 3,
          'since': testNow,
          'until': testNow + 3600000,
          'deputySessionId': 's_deputy',
          'handoffRevision': 1,
        },
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await tester.pumpAndSettle();
      expect(find.text('休假中，由临时统筹代理'), findsOneWidget);
      expect(find.text('网络暂时不可用'), findsOneWidget);
      expect(find.text('刷新'), findsWidgets);

      // 3. 任期結束（leaderVacation: null）：不變空白，顯示「该任期已结束」與「刷新」。
      api.termDetailFailure = null;
      api.detailJson = {
        ...api.detailJson,
        'revision': 4,
        'leadershipEpoch': 4,
        'effectiveLeaderSessionId': 's_lead',
        'actingLeader': null,
        'leaderVacation': null,
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await tester.pumpAndSettle();
      expect(find.text('该任期已结束'), findsOneWidget);
      expect(find.text('刷新'), findsOneWidget);
    });
  });

  group('詳情過期判定、版本無關 requestId 與 409 stale_revision 重讀對帳', () {
    test('isLeaderTermDetailStale 依 termId／phase／revision／until／handoffRevision 嚴格判定', () {
      final vac = TeamLeaderVacation(
        id: 'term_9',
        phase: 'active',
        revision: 3,
        since: testNow - 3600000,
        until: testNow + 3600000,
        deputySessionId: 's_deputy',
        handoffRevision: 2,
      );
      final fresh = TeamLeaderTermDetail(
        termId: 'term_9',
        phase: 'active',
        revision: 3,
        until: testNow + 3600000,
        handoff: const TeamHandoffPackage(direction: 'outbound', revision: 2, asOfSeq: 10),
      );
      expect(isLeaderTermDetailStale(fresh, vac), isFalse);
      expect(isLeaderTermDetailStale(fresh, null), isTrue);
      expect(
        isLeaderTermDetailStale(
          TeamLeaderTermDetail(termId: 'term_8', phase: 'active', revision: 3, until: testNow + 3600000),
          vac,
        ),
        isTrue,
      );
      expect(
        isLeaderTermDetailStale(
          TeamLeaderTermDetail(termId: 'term_9', phase: 'handingOver', revision: 3, until: testNow + 3600000),
          vac,
        ),
        isTrue,
      );
      expect(
        isLeaderTermDetailStale(
          TeamLeaderTermDetail(termId: 'term_9', phase: 'active', revision: 2, until: testNow + 3600000),
          vac,
        ),
        isTrue,
      );
      expect(
        isLeaderTermDetailStale(
          TeamLeaderTermDetail(termId: 'term_9', phase: 'active', revision: 4, until: testNow + 3600000),
          vac,
        ),
        isTrue,
      );
      expect(
        isLeaderTermDetailStale(TeamLeaderTermDetail(termId: 'term_9', phase: 'active', revision: 3, until: null), vac),
        isTrue,
      );
      expect(
        isLeaderTermDetailStale(
          TeamLeaderTermDetail(
            termId: 'term_9',
            phase: 'active',
            revision: 3,
            until: testNow + 3600000,
            handoff: const TeamHandoffPackage(direction: 'outbound', revision: 1, asOfSeq: 8),
          ),
          vac,
        ),
        isTrue,
      );
    });

    test('控制器依摘要 until／revision 判斷詳情是否過期，含在途載入完成後補讀一次', () async {
      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 2,
          effectiveLeaderSessionId: 's_deputy',
          leaderVacation: {
            'id': 'term_2',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 1000,
            'until': testNow + 3600000,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              liveState: 'vacation',
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'leader',
              agent: 'codex',
              liveState: 'idle',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: true,
            ),
          ],
          revision: 1,
        );

      var detailGetCount = 0;
      Completer<Map<String, dynamic>>? inFlightGate;
      var detailRev = 1;
      int? detailUntil = testNow + 3600000;
      api.onGetTermDetail = (_) async {
        detailGetCount++;
        if (inFlightGate != null) {
          final gate = inFlightGate!;
          inFlightGate = null;
          return gate.future;
        }
        return {
          'termId': 'term_2',
          'phase': 'active',
          'revision': detailRev,
          'leadershipEpoch': 2,
          'since': testNow - 1000,
          'until': detailUntil,
          'primaryLeaderSessionId': 's_lead',
          'deputySessionId': 's_deputy',
          'effectiveLeaderSessionId': 's_deputy',
        };
      };

      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      // 首次載入詳情（revision=1, until=+1h），與摘要一致。
      await controller.loadLeaderLeaveTerm('term_2');
      expect(detailGetCount, 1);
      expect(controller.leaderTermDetail?.revision, 1);
      expect(controller.leaderTermDetail?.until, testNow + 3600000);

      // 團隊摘要推送其他欄位變動但 leaderVacation 的 until／revision 沒變：不重發 GET L/{termId}。
      api.detailJson = {...api.detailJson, 'revision': 2};
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await Future<void>.delayed(Duration.zero);
      expect(detailGetCount, 1);

      // 摘要 until 改為手動且 revision=2，但該次 GET 還在途時摘要又推到 revision=3、until=+2h。
      final gate = Completer<Map<String, dynamic>>();
      inFlightGate = gate;
      api.detailJson = {
        ...api.detailJson,
        'revision': 3,
        'leaderVacation': {
          'id': 'term_2',
          'phase': 'active',
          'revision': 2,
          'since': testNow - 1000,
          'until': null,
          'deputySessionId': 's_deputy',
          'handoffRevision': 1,
        },
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await Future<void>.delayed(Duration.zero);
      expect(detailGetCount, 2);

      // 在途期間摘要前進至 revision=3、until=+2h。
      detailRev = 3;
      detailUntil = testNow + 7200000;
      api.detailJson = {
        ...api.detailJson,
        'revision': 4,
        'leaderVacation': {
          'id': 'term_2',
          'phase': 'active',
          'revision': 3,
          'since': testNow - 1000,
          'until': testNow + 7200000,
          'deputySessionId': 's_deputy',
          'handoffRevision': 1,
        },
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await Future<void>.delayed(Duration.zero);
      // 還在載入中，不會併發第二支請求。
      expect(detailGetCount, 2);

      // 舊請求回傳 revision=2：載完後自動核對最新摘要（revision=3）並補讀一次。
      gate.complete({
        'termId': 'term_2',
        'phase': 'active',
        'revision': 2,
        'leadershipEpoch': 2,
        'since': testNow - 1000,
        'until': null,
        'primaryLeaderSessionId': 's_lead',
        'deputySessionId': 's_deputy',
        'effectiveLeaderSessionId': 's_deputy',
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(detailGetCount, 3);
      expect(controller.leaderTermDetail?.revision, 3);
      expect(controller.leaderTermDetail?.until, testNow + 7200000);
    });

    testWidgets('開始休假重試時即使推送已推進 epoch 仍沿用同一 requestId；409 stale_revision 重讀已是預期結果視為成功', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 1,
          primaryLeaderSessionId: 's_lead',
          effectiveLeaderSessionId: 's_lead',
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              liveState: 'idle',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
            ),
          ],
          revision: 1,
        );
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      var attempt = 0;
      api.onPostStart = (_, body) async {
        attempt++;
        if (attempt == 1) {
          // 模擬伺服器其實已受理並先推回最新摘要（帶 startRequestId），但 HTTP 回應因網路波動失敗。
          api.detailJson = {
            ...api.detailJson,
            'revision': 2,
            'leadershipEpoch': 2,
            'effectiveLeaderSessionId': null,
            'leaderVacation': {
              'id': 'term_2',
              'phase': 'handingOver',
              'revision': 1,
              'since': null,
              'until': null,
              'deputySessionId': 's_deputy',
              'handoffRevision': 1,
              'startRequestId': body['requestId'],
            },
          };
          space.putTeam(TeamSummary.fromJson(api.detailJson));
          throw const ApiError('连接中断', 0);
        }
        throw const ApiError('版本已过时', 409, {'code': 'stale_revision'});
      };

      TeamLeaderLeaveStartResult? popped;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: TapButton(
                label: '打开休假',
                onPressed: () async {
                  popped = await showLeaderLeaveSheet(
                    context,
                    space: space,
                    controller: controller,
                    summary: controller.summary!,
                    onOpenSession: (_) {},
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开休假'));
      await tester.pumpAndSettle();
      // 選「手动销假」以對應 until: null。
      await tester.tap(find.text('手动销假'));
      await tester.pumpAndSettle();

      // 第一次點擊：遇 transient 失敗，同時推送已使 leadershipEpoch 變為 2。
      await tester.tap(find.text('开始休假'));
      await tester.pumpAndSettle();
      expect(popped, isNull);
      expect(controller.summary?.leadershipEpoch, 2);

      // 第二次點擊：雖 epoch 已變，仍沿用同一個 requestId 與同一個 expectedEpoch=1；
      // 收到 409 stale_revision 後自動重讀狀態並判定已是預期休假，視為成功關閉對話框。
      await tester.tap(find.text('开始休假'));
      await tester.pumpAndSettle();

      final startPosts = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/leader-leave').toList();
      expect(startPosts.length, 2);
      final body1 = (startPosts[0].$3 as Map).cast<String, dynamic>();
      final body2 = (startPosts[1].$3 as Map).cast<String, dynamic>();
      expect(body2['requestId'], body1['requestId']);
      expect(body2['expectedEpoch'], 1);
      expect(popped, isNotNull);
      expect(popped!.termId, 'term_2');
      expect(popped!.phase, 'handingOver');
    });

    testWidgets('開始休假收到 409 stale_revision 但伺服器結果與預期不符時不誤判成功，顯示錯誤並保留對話框', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 1,
          primaryLeaderSessionId: 's_lead',
          effectiveLeaderSessionId: 's_lead',
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              liveState: 'idle',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
            ),
          ],
          revision: 1,
        );
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      api.onPostStart = (_, _) async {
        // 別的裝置把 epoch 升到 2，但並沒有開啟符合本頁參數的休假。
        api.detailJson = {...api.detailJson, 'revision': 2, 'leadershipEpoch': 2};
        throw const ApiError('', 409, {'code': 'stale_revision'});
      };

      TeamLeaderLeaveStartResult? popped;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: TapButton(
                label: '打开休假',
                onPressed: () async {
                  popped = await showLeaderLeaveSheet(
                    context,
                    space: space,
                    controller: controller,
                    summary: controller.summary!,
                    onOpenSession: (_) {},
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开休假'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手动销假'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('开始休假'));
      await tester.pumpAndSettle();

      expect(popped, isNull);
      expect(find.text('交接内容已变化，请刷新后重试'), findsOneWidget);
      expect(find.text('开始休假'), findsOneWidget);
    });

    testWidgets('銷假重試時即使 vac.revision 變更仍沿用同一 requestId；409 stale_revision 重讀已進入 returning 視為成功', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 3,
          primaryLeaderSessionId: 's_lead',
          actingLeader: {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'codex', 'termId': 'term_3'},
          effectiveLeaderSessionId: 's_deputy',
          leaderVacation: {
            'id': 'term_3',
            'phase': 'active',
            'revision': 2,
            'since': testNow - 3600000,
            'until': null,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              liveState: 'vacation',
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'leader',
              agent: 'codex',
              liveState: 'idle',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: true,
            ),
          ],
          revision: 1,
        );
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      TeamLeaderLeaveStartResult? popped;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: TapButton(
                label: '打开销假',
                onPressed: () async {
                  popped = await showLeaderReturnSheet(
                    context,
                    controller: controller,
                    summary: controller.summary!,
                    onOpenSession: (_) {},
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开销假'));
      await tester.pumpAndSettle();

      // 第一次點擊銷假：遇暫時性失敗，期間推送把 vac.revision 從 2 升到 3（phase 進 returning）。
      api.returnFailure = const ApiError('网络波动', 0);
      await tester.tap(find.text('确认销假'));
      await tester.pumpAndSettle();
      expect(popped, isNull);

      api.detailJson = {
        ...api.detailJson,
        'revision': 2,
        'leadershipEpoch': 4,
        'effectiveLeaderSessionId': null,
        'leaderVacation': {
          'id': 'term_3',
          'phase': 'returning',
          'revision': 3,
          'since': testNow - 3600000,
          'until': null,
          'deputySessionId': 's_deputy',
          'handoffRevision': 2,
        },
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await tester.pumpAndSettle();

      // 第二次點擊：沿用同一個 requestId，收到 409 stale_revision 後重讀確認已進入 returning，視為成功關閉。
      api.returnFailure = const ApiError('版本过时', 409, {'code': 'stale_revision'});
      await tester.tap(find.text('确认销假'));
      await tester.pumpAndSettle();

      final returnPosts = api.requests
          .where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/leader-leave/term_3/return')
          .toList();
      expect(returnPosts.length, 2);
      final body1 = (returnPosts[0].$3 as Map).cast<String, dynamic>();
      final body2 = (returnPosts[1].$3 as Map).cast<String, dynamic>();
      expect(body2['requestId'], body1['requestId']);
      expect(body2['expectedRevision'], 2);
      expect(popped, isNotNull);
      expect(popped!.termId, 'term_3');
      expect(popped!.phase, 'returning');
    });

    testWidgets('保存與生成交接說明草稿：遠端版本前進仍沿用同一 requestId，409 stale_revision 重讀符合預期視為成功', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 1,
          primaryLeaderSessionId: 's_lead',
          effectiveLeaderSessionId: 's_lead',
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              liveState: 'idle',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
            ),
          ],
          revision: 1,
        )
        ..drafts['outbound'] = {
          'id': 'd1',
          'direction': 'outbound',
          'state': 'ready',
          'revision': 1,
          'text': '初版说明',
          'updatedAt': testNow - 5000,
          'error': null,
        };
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: TapButton(
                label: '打开休假',
                onPressed: () => showLeaderLeaveSheet(
                  context,
                  space: space,
                  controller: controller,
                  summary: controller.summary!,
                  onOpenSession: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开休假'));
      await tester.pumpAndSettle();

      // 編輯草稿並第一次點擊「保存」：遇 transient 失敗，同時遠端其實已保存成 revision=2。
      await tester.enterText(find.byType(EditableText), '新版交接说明');
      await tester.pumpAndSettle();

      var putCount = 0;
      api.onPutDraft = (_, _) async {
        putCount++;
        if (putCount == 1) {
          api.drafts['outbound'] = {
            'id': 'd1',
            'direction': 'outbound',
            'state': 'ready',
            'revision': 2,
            'text': '新版交接说明',
            'updatedAt': testNow,
            'error': null,
          };
          api.detailJson = {
            ...api.detailJson,
            'revision': 2,
            'leaderHandoffDraft': {
              'id': 'd1',
              'direction': 'outbound',
              'state': 'ready',
              'revision': 2,
              'updatedAt': testNow,
              'error': null,
            },
          };
          space.putTeam(TeamSummary.fromJson(api.detailJson));
          throw const ApiError('网络中断', 0);
        }
        throw const ApiError('版本过时', 409, {'code': 'stale_revision'});
      };

      await tester.ensureVisible(find.text('保存草稿'));
      await tester.tap(find.text('保存草稿'));
      await tester.pumpAndSettle();

      // 再次點擊「保存草稿」：沿用同一 requestId，收到 409 stale_revision 重讀草稿文字相符 → 視為成功。
      await tester.ensureVisible(find.text('保存草稿'));
      await tester.tap(find.text('保存草稿'));
      await tester.pumpAndSettle();

      final puts = api.requests
          .where((r) => r.$1 == 'PUT' && r.$2 == '/teams/team_1/leader-leave/drafts/current')
          .toList();
      expect(puts.length, 2);
      final p1 = (puts[0].$3 as Map).cast<String, dynamic>();
      final p2 = (puts[1].$3 as Map).cast<String, dynamic>();
      expect(p2['requestId'], p1['requestId']);
      expect(p2['expectedDraftRevision'], 1);
      expect(find.text('交接内容已变化，请刷新后重试'), findsNothing);

      // AI 生成草稿收到 409 stale_revision，重讀發現遠端已處於 writing 且版本前進 → 視為成功進入撰寫態。
      api.drafts['outbound'] = {
        'id': 'd1',
        'direction': 'outbound',
        'state': 'writing',
        'revision': 3,
        'text': '新版交接说明',
        'updatedAt': testNow + 1000,
        'error': null,
      };
      api.generateFailure = const ApiError('版本过时', 409, {'code': 'stale_revision'});
      await tester.tap(find.text('请统筹撰写交接说明'));
      await tester.pumpAndSettle();
      expect(find.text('正在撰写交接说明'), findsOneWidget);
      expect(find.text('交接内容已变化，请刷新后重试'), findsNothing);
    });

    testWidgets('修改回歸時間（PATCH）：推送推進 vac.revision 仍沿用同一 requestId；409 stale_revision 重讀對帳', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 4,
          primaryLeaderSessionId: 's_lead',
          actingLeader: {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'codex', 'termId': 'term_4'},
          effectiveLeaderSessionId: 's_deputy',
          leaderVacation: {
            'id': 'term_4',
            'phase': 'active',
            'revision': 1,
            'since': testNow - 3600000,
            'until': testNow + 3600000,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              liveState: 'vacation',
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'leader',
              agent: 'codex',
              liveState: 'idle',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: true,
            ),
          ],
          revision: 1,
        );
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      // 1. 驗證 TeamController.updateLeaderLeaveUntil 的 409 stale_revision 對帳。
      api.patchFailure = const ApiError('版本过时', 409, {'code': 'stale_revision'});
      api.detailJson = {
        ...api.detailJson,
        'revision': 2,
        'leaderVacation': {
          'id': 'term_4',
          'phase': 'active',
          'revision': 2,
          'since': testNow - 3600000,
          'until': null,
          'deputySessionId': 's_deputy',
          'handoffRevision': 1,
        },
      };
      final reconciled = await controller.updateLeaderLeaveUntil(
        'term_4',
        requestId: 'req_patch_1',
        expectedRevision: 1,
        until: null,
      );
      expect(reconciled.revision, 2);
      expect(reconciled.until, isNull);

      // 若遠端是別的回歸時間，不誤判成功，照常拋出 409。
      await expectLater(
        () => controller.updateLeaderLeaveUntil(
          'term_4',
          requestId: 'req_patch_2',
          expectedRevision: 1,
          until: testNow + 7200000,
        ),
        throwsA(isA<ApiError>().having((e) => e.status, 'status', 409)),
      );

      // 2. 驗證成員詳情編輯回歸時間時，第一次暫時性失敗期間 vac.revision 改變，重試仍送同一個 requestId。
      final capturedReqIds = <String?>[];
      final summaryNotifier = ValueNotifier<TeamSummary>(
        TeamSummary.fromJson(
          _teamDetailJson(
            leadershipEpoch: 4,
            primaryLeaderSessionId: 's_lead',
            actingLeader: {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'codex', 'termId': 'term_4'},
            effectiveLeaderSessionId: 's_deputy',
            leaderVacation: {
              'id': 'term_4',
              'phase': 'active',
              'revision': 2,
              'since': testNow - 3600000,
              'until': testNow + 3600000,
              'deputySessionId': 's_deputy',
              'handoffRevision': 1,
            },
            members: [
              _memberJson(
                sessionId: 's_lead',
                displayName: '统筹',
                role: 'member',
                liveState: 'vacation',
                leadershipSeat: 'primary',
                isEffectiveLeader: false,
              ),
              _memberJson(
                sessionId: 's_deputy',
                displayName: '临时统筹',
                role: 'leader',
                agent: 'codex',
                liveState: 'idle',
                sortOrder: 1,
                leadershipSeat: 'deputy',
                isEffectiveLeader: true,
              ),
            ],
          ),
        ),
      );
      addTearDown(summaryNotifier.dispose);

      var patchAttempt = 0;
      await tester.pumpWidget(
        _app(
          ValueListenableBuilder<TeamSummary>(
            valueListenable: summaryNotifier,
            builder: (context, summary, _) => TeamMemberDetail(
              member: summary.primaryLeader!,
              quota: const [],
              waking: false,
              onBack: () {},
              onOpenSession: (_) {},
              onWakeMember: (_, {openAfter = false}) {},
              onRemoveMember: (_) {},
              onSaveRolePrompt: (_) async {},
              teamSummary: summary,
              canLeaderLeave: true,
              onUpdateLeaderLeaveUntil: (vac, {required until, expectedRevision, requestId}) async {
                capturedReqIds.add(requestId);
                patchAttempt++;
                if (patchAttempt == 1) {
                  // 模擬推送先推進 vac.revision 到 3。
                  summaryNotifier.value = TeamSummary.fromJson({
                    ..._teamDetailJson(
                      leadershipEpoch: 4,
                      primaryLeaderSessionId: 's_lead',
                      actingLeader: {
                        'sessionId': 's_deputy',
                        'displayName': '临时统筹',
                        'agent': 'codex',
                        'termId': 'term_4',
                      },
                      effectiveLeaderSessionId: 's_deputy',
                      leaderVacation: {
                        'id': 'term_4',
                        'phase': 'active',
                        'revision': 3,
                        'since': testNow - 3600000,
                        'until': testNow + 3600000,
                        'deputySessionId': 's_deputy',
                        'handoffRevision': 1,
                      },
                      members: [
                        _memberJson(
                          sessionId: 's_lead',
                          displayName: '统筹',
                          role: 'member',
                          liveState: 'vacation',
                          leadershipSeat: 'primary',
                          isEffectiveLeader: false,
                        ),
                        _memberJson(
                          sessionId: 's_deputy',
                          displayName: '临时统筹',
                          role: 'leader',
                          agent: 'codex',
                          liveState: 'idle',
                          sortOrder: 1,
                          leadershipSeat: 'deputy',
                          isEffectiveLeader: true,
                        ),
                      ],
                    ),
                  });
                  throw const ApiError('网络波动', 0);
                }
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('修改回归时间'));
      await tester.tap(find.text('修改回归时间'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('手动销假'));
      await tester.tap(find.text('手动销假'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('保存回归时间'));
      await tester.tap(find.text('保存回归时间'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('保存回归时间'));
      await tester.tap(find.text('保存回归时间'));
      await tester.pumpAndSettle();

      expect(capturedReqIds.length, 2);
      expect(capturedReqIds[0], isNotNull);
      expect(capturedReqIds[1], capturedReqIds[0]);
    });
  });

  group('startRequestId 精準對帳、request_conflict 與 handoffRevision 一致性', () {
    testWidgets('第一次送出開始休假即收到 409 且 startRequestId 不同（他裝置已開休假）時不判成功，顯示「已有交接正在进行」並刷新狀態', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 1,
          primaryLeaderSessionId: 's_lead',
          effectiveLeaderSessionId: 's_lead',
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              liveState: 'idle',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
            ),
          ],
          revision: 1,
        );
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      // 另一台裝置已先建立休假（同 until: null、同 agent），但 startRequestId 是別的請求編號。
      api.onPostStart = (_, _) async {
        api.detailJson = {
          ...api.detailJson,
          'revision': 2,
          'leadershipEpoch': 2,
          'actingLeader': {'sessionId': 's_deputy', 'displayName': '临时统筹', 'agent': 'claude', 'termId': 'term_other'},
          'effectiveLeaderSessionId': 's_deputy',
          'leaderVacation': {
            'id': 'term_other',
            'phase': 'active',
            'revision': 1,
            'since': testNow,
            'until': null,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
            'startRequestId': 'req_other_device',
          },
        };
        throw const ApiError('', 409, {'code': 'stale_revision'});
      };

      TeamLeaderLeaveStartResult? popped;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: TapButton(
                label: '打开休假',
                onPressed: () async {
                  popped = await showLeaderLeaveSheet(
                    context,
                    space: space,
                    controller: controller,
                    summary: controller.summary!,
                    onOpenSession: (_) {},
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开休假'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手动销假'));
      await tester.pumpAndSettle();

      // 第一次送出即收到 409：不得判成功、不得關閉對話框，應刷新狀態並提示「已有交接正在进行」。
      await tester.tap(find.text('开始休假'));
      await tester.pumpAndSettle();

      expect(popped, isNull);
      expect(find.text('已有交接正在进行'), findsOneWidget);
      expect(find.text('开始休假'), findsOneWidget);
      expect(controller.summary?.leaderVacation?.id, 'term_other');
      expect(controller.summary?.leaderVacation?.startRequestId, 'req_other_device');

      // 純函式確認：startRequestId 為空或與 requestId 不等時一律回 null。
      expect(
        matchStartedLeaderLeave(controller.summary, requestId: 'req_mine', priorTermId: null, priorEpoch: 1),
        isNull,
      );
      final missingStartReq = TeamSummary.fromJson({
        ...api.detailJson,
        'leaderVacation': {...(api.detailJson['leaderVacation'] as Map<String, Object?>), 'startRequestId': null},
      });
      expect(matchStartedLeaderLeave(missingStartReq, requestId: 'req_mine', priorTermId: null, priorEpoch: 1), isNull);
    });

    testWidgets('收到 409 request_conflict 時顯示對應文案、不誤判成功且下次送出換用新 requestId', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 1,
          primaryLeaderSessionId: 's_lead',
          effectiveLeaderSessionId: 's_lead',
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              liveState: 'idle',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
            ),
          ],
          revision: 1,
        );
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      var attempt = 0;
      api.onPostStart = (_, body) async {
        attempt++;
        if (attempt == 1) {
          throw const ApiError('', 409, {'code': 'request_conflict'});
        }
        return {'termId': 'term_ok', 'phase': 'handingOver', 'revision': 1, 'leadershipEpoch': 2};
      };

      TeamLeaderLeaveStartResult? popped;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: TapButton(
                label: '打开休假',
                onPressed: () async {
                  popped = await showLeaderLeaveSheet(
                    context,
                    space: space,
                    controller: controller,
                    summary: controller.summary!,
                    onOpenSession: (_) {},
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开休假'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手动销假'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('开始休假'));
      await tester.pumpAndSettle();
      expect(popped, isNull);
      expect(find.text('同一请求的内容已变化，请重新操作'), findsOneWidget);

      // 再次送出應換新 requestId 並正常受理。
      await tester.tap(find.text('开始休假'));
      await tester.pumpAndSettle();

      final posts = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/leader-leave').toList();
      expect(posts.length, 2);
      final id1 = ((posts[0].$3 as Map).cast<String, dynamic>())['requestId'];
      final id2 = ((posts[1].$3 as Map).cast<String, dynamic>())['requestId'];
      expect(id1, isNotNull);
      expect(id2, isNot(equals(id1)));
      expect(popped?.termId, 'term_ok');
    });

    test('詳情 handoff.revision 與摘要 leaderVacation.handoffRevision 相等時不重複讀取，並解析 startRequestId', () async {
      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 2,
          effectiveLeaderSessionId: 's_deputy',
          leaderVacation: {
            'id': 'term_2',
            'phase': 'active',
            'revision': 2,
            'since': testNow - 1000,
            'until': testNow + 3600000,
            'deputySessionId': 's_deputy',
            'handoffRevision': 2,
            'startRequestId': 'req_term_2',
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              liveState: 'vacation',
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'leader',
              agent: 'codex',
              liveState: 'idle',
              sortOrder: 1,
              leadershipSeat: 'deputy',
              isEffectiveLeader: true,
            ),
          ],
          revision: 1,
        );

      var detailGetCount = 0;
      var currentHandoffRev = 2;
      api.onGetTermDetail = (_) async {
        detailGetCount++;
        return {
          'termId': 'term_2',
          'phase': 'active',
          'revision': 2,
          'leadershipEpoch': 2,
          'since': testNow - 1000,
          'until': testNow + 3600000,
          'startRequestId': 'req_term_2',
          'primaryLeaderSessionId': 's_lead',
          'deputySessionId': 's_deputy',
          'effectiveLeaderSessionId': 's_deputy',
          'handoff': {
            'direction': 'outbound',
            'revision': currentHandoffRev,
            'asOfSeq': 12,
            'note': '交接包说明',
            'items': const [],
            'nextCursor': null,
          },
        };
      };

      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      await controller.loadLeaderLeaveTerm('term_2');
      expect(detailGetCount, 1);
      expect(controller.leaderTermDetail?.startRequestId, 'req_term_2');
      expect(controller.leaderTermDetail?.handoff?.revision, 2);
      expect(isLeaderTermDetailStale(controller.leaderTermDetail!, controller.summary?.leaderVacation), isFalse);

      // 摘要再次推送且 leaderVacation.handoffRevision 仍與詳情 handoff.revision 相等（2 == 2）：不重複讀取。
      api.detailJson = {...api.detailJson, 'revision': 2};
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await Future<void>.delayed(Duration.zero);
      expect(detailGetCount, 1);

      // 當摘要 handoffRevision 前進為 3（兩者不等）：觸發重讀一次，讀回 revision=3 後不再重複讀取。
      currentHandoffRev = 3;
      api.detailJson = {
        ...api.detailJson,
        'revision': 3,
        'leaderVacation': {...(api.detailJson['leaderVacation'] as Map<String, Object?>), 'handoffRevision': 3},
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(detailGetCount, 2);
      expect(controller.leaderTermDetail?.handoff?.revision, 3);

      api.detailJson = {...api.detailJson, 'revision': 4};
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await Future<void>.delayed(Duration.zero);
      expect(detailGetCount, 2);
    });
  });

  group('統籌休假契約：items={category,id,text}、totalItems、handoffStage 重讀、終態與新錯誤碼', () {
    test('新契約錯誤碼文案、終態標籤、封存代理席位與 items={category,id,text}／totalItems 解析', () {
      expect(leaderLeaveFailureMessage(const ApiError('', 400, {'code': 'invalid_input'})), '请求参数格式有误');
      expect(leaderLeaveFailureMessage(const ApiError('', 409, {'code': 'launch_failed'})), '无法启动临时统筹会话，请检查工作目录或会话连接数');
      expect(leaderLeaveFailureMessage(const ApiError('', 409, {'code': 'handoff_failed'})), '未能完成交接，仍由交接前的统筹当值');
      expect(leaderLeaveFailureMessage(const ApiError('', 409, {'code': 'handoff_timeout'})), '候任统筹未在期限内确认交接包');
      expect(
        leaderLastResultMessage(const TeamLeaderLastResult(code: 'handoff_failed', error: '')),
        '未能完成交接，仍由交接前的统筹当值',
      );
      expect(
        leaderLastResultMessage(const TeamLeaderLastResult(code: 'handoff_timeout', error: '交接包在期限内没有新的送达进展')),
        '交接包在期限内没有新的送达进展',
      );

      expect(leaderTermPhaseLabel('returned'), '已销假，原统筹已恢复当值');
      expect(leaderTermPhaseLabel('failed'), '交接失败，已回滚');
      expect(leaderTermPhaseLabel('archived'), '已归档关闭');

      final detail = TeamLeaderTermDetail.fromJson({
        'termId': 'term_end',
        'phase': 'failed',
        'revision': 2,
        'endedAt': testNow - 30000,
        'handoffRevision': 1,
        'handoff': {
          'direction': 'outbound',
          'revision': 1,
          'asOfSeq': 30,
          'note': '交接说明正文',
          'items': [
            {'category': '任务', 'id': 'T01', 'text': '补全后端测试（负责人：后端开发）'},
          ],
          'totalItems': 3,
          'nextCursor': 'offset:1',
          'deltaNextCursor': 'delta:31',
        },
        'lastResult': {'code': 'handoff_timeout', 'error': '', 'blockers': const [], 'at': testNow - 30000},
      });
      expect(detail.isEnded, isTrue);
      expect(detail.endedAt, testNow - 30000);
      expect(detail.handoff?.totalItems, 3);
      expect(detail.handoff?.resolvedTotalItems, 3);
      expect(detail.handoff?.deltaNextCursor, 'delta:31');
      expect(detail.handoff?.items.single.category, '任务');
      expect(detail.handoff?.items.single.id, 'T01');
      expect(detail.handoff?.items.single.text, '补全后端测试（负责人：后端开发）');

      // 已封存舊代理席位：顯示「已封存」，不計入 regularMembers。
      final summary = TeamSummary.fromJson(
        _teamDetailJson(
          leadershipEpoch: 3,
          primaryLeaderSessionId: 's_lead',
          effectiveLeaderSessionId: 's_lead',
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
            ),
            {
              ..._memberJson(
                sessionId: 's_old_deputy',
                displayName: '临时统筹',
                role: 'member',
                liveState: 'ended',
                sortOrder: 1,
                leadershipSeat: null,
                isEffectiveLeader: false,
              ),
              'leadershipSeatArchived': true,
            },
            _memberJson(sessionId: 's_worker', displayName: '后端开发', role: 'member', liveState: 'idle', sortOrder: 2),
          ],
        ),
      );
      final archivedDeputy = summary.memberBySession('s_old_deputy')!;
      expect(archivedDeputy.leadershipSeatArchived, isTrue);
      expect(archivedDeputy.displayName, '临时统筹');
      expect(archivedDeputy.isDeputyLeader, isFalse);
      expect(leaderSeatBadgeText(archivedDeputy, summary), '已封存');
      expect(summary.activeMembers.map((m) => m.sessionId).toList(), ['s_lead', 's_worker']);
      expect(summary.regularMembers.map((m) => m.sessionId).toList(), ['s_worker']);
      expect(matchMentionMembers(summary.members, '').map((m) => m.sessionId).toList(), ['s_lead', 's_worker']);
      expect(matchMentionMembers(summary.members, '临时'), isEmpty);
      expect(parseTeamMention('@临时统筹 请处理', summary.members), isNull);
      expect(reassignTargets(summary, null).map((m) => m.sessionId).toList(), ['s_worker']);
      expect(teamSummaryText(summary), '0/2 活跃 · 任务 1/2');
    });

    testWidgets('卸任臨時統籌（leadershipSeatArchived:true）在成員列表卡片不顯示，無其他普通成員時不顯示請求評價', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 3,
          primaryLeaderSessionId: 's_lead',
          effectiveLeaderSessionId: 's_lead',
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
            ),
            {
              ..._memberJson(
                sessionId: 's_old_deputy',
                displayName: '卸任代理',
                role: 'member',
                liveState: 'ended',
                sortOrder: 1,
                leadershipSeat: null,
                isEffectiveLeader: false,
              ),
              'leadershipSeatArchived': true,
            },
          ],
          revision: 1,
        );
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      await tester.pumpWidget(
        _app(
          TeamInspector(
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
            onOpenSession: (_) {},
            onWakeMember: (_, {openAfter = false}) {},
            onRetryTask: (_) {},
            onStopTask: (_) {},
            onCancelTask: (_) {},
            canCancel: false,
            onAddMember: () {},
            onRemoveMember: (_) {},
            onLoadChanges: () {},
            onMergeBranches: (_, _) {},
            canReview: true,
            canLeaderLeave: true,
            tab: TeamInspectorTab.members,
            onTabChanged: (_) {},
            onRequestReviews: ({member}) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 群成員只顯示原統籌 1 位，卸任代理不出現於成員卡片，且不誤判為有評價對象。
      expect(find.text('群成员 (1)'), findsOneWidget);
      expect(find.text('统筹'), findsWidgets);
      expect(find.text('卸任代理'), findsNothing);
      expect(find.text('请求评价'), findsNothing);
      // 歷史紀錄仍可透過 memberBySession 取得卸任代理名稱。
      expect(controller.summary!.memberBySession('s_old_deputy')?.displayName, '卸任代理');
    });

    test('handoffStage 從 preparing → ready → queued → delivered 推進時自動重讀詳情，同階段不重複讀', () async {
      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 2,
          effectiveLeaderSessionId: null,
          leaderVacation: {
            'id': 'term_stage',
            'phase': 'handingOver',
            'revision': 1,
            'since': null,
            'until': null,
            'deputySessionId': 's_deputy',
            'handoffRevision': 1,
            'handoffStage': 'preparing',
          },
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'member',
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
            ),
            _memberJson(
              sessionId: 's_deputy',
              displayName: '临时统筹',
              role: 'member',
              leadershipSeat: 'deputy',
              isEffectiveLeader: false,
              sortOrder: 1,
            ),
          ],
          revision: 1,
        );

      var gets = 0;
      var hasHandoff = false;
      api.onGetTermDetail = (_) async {
        gets++;
        return {
          'termId': 'term_stage',
          'phase': 'handingOver',
          'revision': 1,
          'leadershipEpoch': 2,
          'until': null,
          'handoffRevision': 1,
          'primaryLeaderSessionId': 's_lead',
          'deputySessionId': 's_deputy',
          'effectiveLeaderSessionId': null,
          'handoff': hasHandoff
              ? {
                  'direction': 'outbound',
                  'revision': 1,
                  'asOfSeq': 15,
                  'note': '已建包说明',
                  'items': [
                    {'category': '任务', 'id': 'T10', 'text': '联调任务'},
                  ],
                  'totalItems': 1,
                  'nextCursor': null,
                }
              : null,
        };
      };

      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      // preparing 階段先載入詳情（handoff 為 null）。
      await controller.loadLeaderLeaveTerm('term_stage');
      expect(gets, 1);
      expect(controller.leaderTermDetail?.handoff, isNull);

      // 摘要推進到 ready（handoff 已建包）：自動重讀取得交接包。
      hasHandoff = true;
      api.detailJson = {
        ...api.detailJson,
        'revision': 2,
        'leaderVacation': {...(api.detailJson['leaderVacation'] as Map<String, Object?>), 'handoffStage': 'ready'},
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(gets, 2);
      expect(controller.leaderTermDetail?.handoff?.note, '已建包说明');

      // 同為 ready 再次推送：不重複讀取。
      api.detailJson = {...api.detailJson, 'revision': 3};
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await Future<void>.delayed(Duration.zero);
      expect(gets, 2);

      // 推進至 queued 與 delivered：各重讀一次。
      api.detailJson = {
        ...api.detailJson,
        'revision': 4,
        'leaderVacation': {...(api.detailJson['leaderVacation'] as Map<String, Object?>), 'handoffStage': 'queued'},
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(gets, 3);

      api.detailJson = {
        ...api.detailJson,
        'revision': 5,
        'leaderVacation': {...(api.detailJson['leaderVacation'] as Map<String, Object?>), 'handoffStage': 'delivered'},
      };
      space.putTeam(TeamSummary.fromJson(api.detailJson));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(gets, 4);
    });

    testWidgets('交接詳情頁正確顯示 category／id／text、totalItems 分頁合併與終態及 handoff_timeout 文案', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final api = _LeaderLeaveApi()
        ..detailJson = _teamDetailJson(
          leadershipEpoch: 3,
          primaryLeaderSessionId: 's_lead',
          effectiveLeaderSessionId: 's_lead',
          members: [
            _memberJson(
              sessionId: 's_lead',
              displayName: '统筹',
              role: 'leader',
              leadershipSeat: 'primary',
              isEffectiveLeader: true,
            ),
          ],
          revision: 1,
        )
        ..termDetailJson = {
          'termId': 'term_hist',
          'phase': 'failed',
          'revision': 2,
          'leadershipEpoch': 3,
          'endedAt': testNow - 60000,
          'primaryLeaderSessionId': 's_lead',
          'deputySessionId': 's_deputy',
          'effectiveLeaderSessionId': 's_lead',
          'lastResult': {'code': 'handoff_timeout', 'error': '', 'blockers': const [], 'at': testNow - 60000},
          'handoff': {
            'direction': 'outbound',
            'revision': 1,
            'asOfSeq': 20,
            'note': '历史交接说明',
            'items': [
              {'category': '任务', 'id': 'T01', 'text': '接口联调任务一'},
            ],
            'totalItems': 2,
            'nextCursor': 'offset:1',
          },
        }
        ..termDetailPage2Json = {
          'termId': 'term_hist',
          'phase': 'failed',
          'revision': 2,
          'leadershipEpoch': 3,
          'endedAt': testNow - 60000,
          'primaryLeaderSessionId': 's_lead',
          'deputySessionId': 's_deputy',
          'effectiveLeaderSessionId': 's_lead',
          'lastResult': {'code': 'handoff_timeout', 'error': '', 'blockers': const [], 'at': testNow - 60000},
          'handoff': {
            'direction': 'outbound',
            'revision': 1,
            'asOfSeq': 20,
            'note': '历史交接说明',
            'items': [
              {'category': '审批', 'id': 'A02', 'text': '等待批准回归脚本'},
            ],
            'totalItems': 2,
            'nextCursor': null,
          },
        };
      final space = _makeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh(incremental: false);

      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: TapButton(
                label: '查看交接详情',
                onPressed: () => showLeaderHandoffDetailSheet(
                  context,
                  controller: controller,
                  termId: 'term_hist',
                  onOpenSession: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('查看交接详情'));
      await tester.pumpAndSettle();

      expect(find.text('交接失败，已回滚'), findsOneWidget);
      expect(find.text('候任统筹未在期限内确认交接包'), findsOneWidget);
      expect(find.text('系统自动清单（已加载 1 / 共 2 项）'), findsOneWidget);
      expect(find.text('任务'), findsOneWidget);
      expect(find.text('T01'), findsOneWidget);
      expect(find.text('接口联调任务一'), findsOneWidget);

      await tester.ensureVisible(find.text('加载更多'));
      await tester.tap(find.text('加载更多'));
      await tester.pumpAndSettle();

      expect(find.text('系统自动清单（2 项）'), findsOneWidget);
      expect(find.text('审批'), findsOneWidget);
      expect(find.text('A02'), findsOneWidget);
      expect(find.text('等待批准回归脚本'), findsOneWidget);
    });
  });
}
