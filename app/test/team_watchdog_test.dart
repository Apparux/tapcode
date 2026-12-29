// 團隊看守前端測試：
// - 假時鐘（withClock）測試全部異常文案、兩檔期限設定、時間線 incidentId 合併、待處理與未讀去重；
// - 「重新发送」重複執行風險確認、「查看最后回复」（含空輸出「没有可显示的输出」）、「提醒成员」、「转派」、「查看审批」；
// - 過期操作（409 stale_attempt）顯示拒絕原因並自動刷新團隊詳情（不自動重送）；
// - 舊後端（capabilities 無 teamWatchdog）不顯示新按鈕與期限設定、不送新欄位。
import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/api/stream.dart' show SessionStream;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_pending.dart' show TeamPendingItem, TeamPendingKind, teamPendingItems;
import 'package:tap_code/logic/team_session.dart' show LeaderRounds, LeaderTab;
import 'package:tap_code/logic/view_prefs.dart' show ViewPrefsData;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/pages/sidebar_rail.dart';
import 'package:tap_code/pages/team/team_create_sheet.dart' show showCreateTeamSheet;
import 'package:tap_code/pages/team/team_inspector.dart' show TeamInspector;
import 'package:tap_code/pages/team/team_lead.dart';
import 'package:tap_code/pages/team/team_page.dart';
import 'package:tap_code/pages/team/team_sheets.dart' show TeamManageSheet;
import 'package:tap_code/platform/platform.dart' show TapSocket;
import 'package:tap_code/state/prefs.dart' show Prefs;
import 'package:tap_code/state/servers.dart' show MemoryStore, Server, Servers;
import 'package:tap_code/state/teams.dart' show TeamController;
import 'package:tap_code/state/workspace.dart' show ServerSpace, Workspace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/sheet.dart' show showSheet;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ViewPrefs;

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

class _WatchdogApi extends FakeApi {
  final patchBodies = <(String, Object?)>[];

  @override
  Future<T> patch<T>(String path, [Object? body]) async {
    requests.add(('PATCH', path));
    patchBodies.add((path, body));
    if (hold != null) await hold!.future;
    final result = answer?.call('PATCH', path) ?? const {'ok': true};
    if (result is ApiError) throw result;
    return jsonDecode(jsonEncode(result)) as T;
  }
}

class _Space extends ServerSpace {
  _Space(
    this.fake, {
    Map<String, dynamic> features = const {'teamLeaderControl': true, 'teamTaskCancel': true, 'teamWatchdog': true},
  }) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    capabilities = features;
    projects = [
      Project.fromJson(const {'id': 'p1', 'name': 'Tap-Code', 'path': '/repo'}),
    ];
  }

  final _WatchdogApi fake;

  @override
  Api get api => fake;
}

class _FakeWorkspace extends Workspace {
  _FakeWorkspace(this.local) : super(Servers(MemoryStore()));

  final _Space local;

  @override
  List<ServerSpace> get spaces => [local];
}

class _FakeStreamSocket implements TapSocket {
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
    if (msg['type'] == 'ping') {
      scheduleMicrotask(() => _emit({'type': 'pong'}));
      return;
    }
    if (msg['type'] == 'auth') {
      scheduleMicrotask(() {
        _emit({
          'type': 'attached',
          'session': {'status': 'running'},
          'attachmentId': 'att_lead',
          'latest': 0,
        });
        _emit({'type': 'size', 'cols': 80, 'rows': 24});
        _emit({'type': 'control', 'mine': true, 'occupied': true});
        _emit({'type': 'status', 'status': 'running'});
      });
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _incoming.close();
  }
}

const _baseNow = 1_800_000_000_000;

Map<String, Object?> _attJson({
  String id = 'inc_1',
  String taskId = 'task_1',
  String attemptId = 'att_1',
  String? sessionId = 's_be',
  String kind = 'notStarted',
  int since = _baseNow - 65_000,
  int? lastProgressAt,
  String evidenceLevel = 'unknown',
  String deliveryState = 'acknowledged',
  String reason = '尚未确认接手',
  List<String> actions = const ['viewLastReply', 'resend', 'remind', 'reassign'],
  String? approvalId,
  String? replyKey = 'rk_1',
}) => {
  'id': id,
  'taskId': taskId,
  'attemptId': attemptId,
  'sessionId': sessionId,
  'kind': kind,
  'since': since,
  'lastProgressAt': lastProgressAt,
  'evidenceLevel': evidenceLevel,
  'deliveryState': deliveryState,
  'reason': reason,
  'actions': actions,
  'approvalId': approvalId,
  'replyKey': replyKey,
};

Map<String, Object?> _memberJson(
  String sid,
  String name, {
  String role = 'member',
  String live = 'idle',
  int order = 1,
  String? taskId,
  String? taskCode,
  String? taskTitle,
  Map<String, Object?>? attention,
}) => {
  'sessionId': sid,
  'displayName': name,
  'role': role,
  'useWorktree': role != 'leader',
  'sortOrder': order,
  'agent': 'claude',
  'status': 'running',
  'liveState': live,
  'activity': null,
  'taskId': ?taskId,
  'taskCode': ?taskCode,
  'taskTitle': ?taskTitle,
  'attention': attention,
};

Widget _appShell(Widget child, {bool desktop = true}) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
    builder: (context, inner) => UiScale(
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
          brightness: Brightness.light,
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontFamily: testSans),
            child: inner!,
          ),
        ),
      ),
    ),
    home: Scaffold(body: child),
  );
}

void _setDesktopSize(WidgetTester tester) {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 150));
  }
}

void main() {
  setUp(() {
    SessionStream.debugConnect = (url, timeout) async => _FakeStreamSocket();
  });

  tearDown(() {
    SessionStream.debugConnect = null;
  });

  group('看守純函式與假時鐘契約', () {
    test('覆蓋全部異常種類文案，deliveredAt 計算已發送分鐘數，未知動作與種類安全兜底', () {
      withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(_baseNow)), () {
        // 寬鬆檔送出 120 秒後才開 notStarted 事故（since 為剛開卡的 _baseNow - 2000）：
        // 傳入 deliveredAt 時照真實送出時間顯示 2 分鐘，不傳 deliveredAt 時不以 since 誤算成 1 分鐘。
        final notStarted = TeamAttention.fromJson(
          _attJson(
            kind: 'notStarted',
            since: _baseNow - 2_000,
            reason: '尚未确认接手',
            actions: ['resend', 'unknownFutureAction', 'reassign'],
          ),
        );
        expect(attentionTitle(notStarted), '未开始');
        expect(attentionSummaryText(notStarted), '未开始 · 尚未确认接手');
        expect(attentionSummaryText(notStarted, deliveredAt: _baseNow - 120_000), '未开始 · 已发送 2 分钟，尚未确认接手');
        expect(notStarted.executableActions, ['resend', 'reassign']);

        final noProgress = TeamAttention.fromJson(
          _attJson(kind: 'noProgress', since: _baseNow - 900_000, lastProgressAt: _baseNow - 900_000, reason: ''),
        );
        expect(attentionTitle(noProgress), '15 分钟无进展');
        expect(attentionSummaryText(noProgress), '15 分钟无进展');

        // 推進假時鐘 15 分鐘：不重發事件即可更新經過分鐘數。
        withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(_baseNow + 900_000)), () {
          expect(attentionSummaryText(notStarted, deliveredAt: _baseNow - 120_000), '未开始 · 已发送 17 分钟，尚未确认接手');
          expect(attentionTitle(noProgress), '30 分钟无进展');
        });

        expect(attentionSummaryText(TeamAttention.fromJson(_attJson(kind: 'noConclusion', reason: ''))), '已停止，未汇报');
        expect(attentionSummaryText(TeamAttention.fromJson(_attJson(kind: 'awaitingApproval', reason: ''))), '等待你批准');
        expect(attentionSummaryText(TeamAttention.fromJson(_attJson(kind: 'roundLimit', reason: ''))), '已暂停 · 已达 3 轮');
        expect(attentionSummaryText(TeamAttention.fromJson(_attJson(kind: 'exited', reason: ''))), '会话已退出，未汇报');
        expect(attentionSummaryText(TeamAttention.fromJson(_attJson(kind: 'disconnected', reason: ''))), '连接中断，状态待确认');
        expect(attentionSummaryText(TeamAttention.fromJson(_attJson(kind: 'sleeping', reason: ''))), '成员已休眠，未汇报');
        expect(
          attentionSummaryText(TeamAttention.fromJson(_attJson(kind: 'sendFailed', reason: '仅写入部分内容'))),
          '任务消息未能送达 · 仅写入部分内容',
        );
        expect(attentionSummaryText(TeamAttention.fromJson(_attJson(kind: 'awaitingAnswer', reason: ''))), '等待回答');
        expect(attentionTitle(TeamAttention.fromJson(_attJson(kind: 'futureKind', reason: ''))), '需要关注');
      });
    });

    test('統籌阻擋原因文案、時間線 incidentId 合併與待處理去重（不將 blockedTasks 與 attentionTasks 重複相加）', () {
      withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(_baseNow)), () {
        final offlineBanner = leaderWatchdogBannerInfo(
          const TeamWatchdogSummary(
            pendingLeaderNotices: 2,
            oldestPendingAt: _baseNow - 120_000,
            leaderBlockReason: 'offline',
          ),
        );
        expect(offlineBanner, isNotNull);
        expect(offlineBanner!.title, '统筹未运行，通知已暂存');
        expect(offlineBanner.detail, '共 2 条待送通知 · 最早等待 2 分钟');
        expect(offlineBanner.canWakeLeader, isTrue);

        // 工作中未滿 10 秒不打擾，滿 10 秒顯示排隊提示。
        expect(
          leaderWatchdogBannerInfo(
            const TeamWatchdogSummary(
              pendingLeaderNotices: 1,
              oldestPendingAt: _baseNow - 5_000,
              leaderBlockReason: 'busy',
            ),
          ),
          isNull,
        );
        expect(
          leaderWatchdogBannerInfo(
            const TeamWatchdogSummary(
              pendingLeaderNotices: 1,
              oldestPendingAt: _baseNow - 15_000,
              leaderBlockReason: 'busy',
            ),
          )?.title,
          '统筹正在工作，通知排队等待发送',
        );

        // 摘要統計：1 筆 roundLimit 同時計入 blockedTasks=1 與 attentionTasks=1（成員帶 roundLimit），另有 1 筆 notStarted 使 attentionTasks=2。
        // 摘要聯集待處理數應為 2，若統籌離線且有待送通知再加 1 為 3；舊後端維持純 waitingApprovals + blockedTasks = 1。
        final summary = TeamSummary.fromJson({
          'id': 'team_1',
          'name': '核心开发组',
          'projectId': 'p1',
          'status': 'active',
          'createdAt': _baseNow - 100_000,
          'updatedAt': _baseNow,
          'watchdogProfile': 'relaxed',
          'watchdog': {'pendingLeaderNotices': 2, 'oldestPendingAt': _baseNow - 60_000, 'leaderBlockReason': 'offline'},
          'stats': {
            'totalTasks': 2,
            'doneTasks': 0,
            'runningMembers': 1,
            'waitingApprovals': 0,
            'blockedTasks': 1,
            'attentionTasks': 2,
          },
          'members': [
            _memberJson('s_lead', '统筹', role: 'leader', order: 0),
            _memberJson(
              's_be',
              '后端',
              live: 'blocked',
              order: 1,
              attention: _attJson(id: 'inc_1', taskId: 'task_1', kind: 'roundLimit'),
            ),
          ],
        });
        expect(summary.watchdogProfile, 'relaxed');
        expect(summary.stats.alertCount, 1);
        expect(summary.alertCountFor(watchdogEnabled: true), 3);
        expect(summary.alertCountFor(watchdogEnabled: false), 1);

        // 成員 A 等待批准（無看守重疊）、任務 B 未開始（attentionTasks=1）：聯集應為 1 + 1 = 2，不因 max 少算成 1。
        final disjointSummary = TeamSummary.fromJson({
          'id': 'team_2',
          'name': '联集校验组',
          'projectId': 'p1',
          'status': 'active',
          'createdAt': _baseNow - 100_000,
          'updatedAt': _baseNow,
          'stats': {
            'totalTasks': 2,
            'doneTasks': 0,
            'runningMembers': 2,
            'waitingApprovals': 1,
            'blockedTasks': 0,
            'attentionTasks': 1,
          },
          'members': [
            _memberJson('s_lead', '统筹', role: 'leader', order: 0),
            _memberJson('s_a', '成员甲', live: 'waiting_approval', order: 1),
            _memberJson(
              's_b',
              '成员乙',
              live: 'running',
              order: 2,
              attention: _attJson(id: 'inc_b', taskId: 'task_b', kind: 'notStarted'),
            ),
          ],
        });
        expect(disjointSummary.alertCountFor(watchdogEnabled: true), 2);
        expect(disjointSummary.alertCountFor(watchdogEnabled: false), 1);

        // 統籌狀態邊界：offline/missing 無待送通知時不顯示橫幅、不計入待處理；sleeping 有待送通知為一般提示、不計入待處理；missing 提供設置統籌。
        expect(
          leaderWatchdogBannerInfo(const TeamWatchdogSummary(pendingLeaderNotices: 0, leaderBlockReason: 'offline')),
          isNull,
        );
        expect(
          const TeamWatchdogSummary(pendingLeaderNotices: 0, leaderBlockReason: 'missing').isLeaderUnavailable,
          isFalse,
        );
        final sleepingBanner = leaderWatchdogBannerInfo(
          const TeamWatchdogSummary(
            pendingLeaderNotices: 1,
            oldestPendingAt: _baseNow - 20_000,
            leaderBlockReason: 'sleeping',
          ),
        );
        expect(sleepingBanner, isNotNull);
        expect(sleepingBanner!.critical, isFalse);
        expect(
          const TeamWatchdogSummary(pendingLeaderNotices: 1, leaderBlockReason: 'sleeping').isLeaderUnavailable,
          isFalse,
        );
        final missingBanner = leaderWatchdogBannerInfo(
          const TeamWatchdogSummary(pendingLeaderNotices: 1, leaderBlockReason: 'missing'),
        );
        expect(missingBanner?.canInspectMembers, isTrue);
        expect(attentionDeliveryText('pending'), '等待汇总后通知统筹');

        // 時間線合併：同一 incidentId 只留 seq 最大的一筆。
        final events = [
          TeamEvent.fromJson({
            'seq': 1,
            'teamId': 'team_1',
            'kind': 'team_watchdog',
            'sessionId': 's_be',
            'taskId': 'task_1',
            'createdAt': _baseNow - 50_000,
            'payload': {
              'incidentId': 'inc_1',
              'attemptId': 'att_1',
              'change': 'opened',
              'kind': 'roundLimit',
              'text': '任务 T01 已连续 3 轮通知统筹仍未完成，已暂停。',
              'attention': _attJson(id: 'inc_1', taskId: 'task_1', kind: 'roundLimit'),
            },
          }),
          TeamEvent.fromJson({
            'seq': 2,
            'teamId': 'team_1',
            'kind': 'task_blocked',
            'sessionId': 's_be',
            'taskId': 'task_1',
            'createdAt': _baseNow - 50_000,
            'payload': {'incidentId': 'inc_1', 'text': '已暂停'},
          }),
          TeamEvent.fromJson({
            'seq': 3,
            'teamId': 'team_1',
            'kind': 'team_watchdog',
            'sessionId': 's_be',
            'taskId': 'task_1',
            'createdAt': _baseNow - 10_000,
            'payload': {
              'incidentId': 'inc_1',
              'attemptId': 'att_1',
              'change': 'updated',
              'kind': 'roundLimit',
              'text': '任务 T01 已连续 3 轮通知统筹仍未完成，已暂停。',
              'attention': _attJson(id: 'inc_1', taskId: 'task_1', kind: 'roundLimit'),
            },
          }),
        ];
        final merged = latestWatchdogOnly(events);
        expect(merged.where((e) => e.isWatchdog).map((e) => e.seq).toList(), [3]);

        final tasks = {
          'task_1': TeamTask.fromJson({
            'id': 'task_1',
            'teamId': 'team_1',
            'code': 'T01',
            'title': '后端接口',
            'assigneeSessionId': 's_be',
            'status': 'blocked',
            'createdAt': _baseNow - 80_000,
            'updatedAt': _baseNow - 10_000,
            'attention': _attJson(id: 'inc_1', taskId: 'task_1', kind: 'roundLimit'),
          }),
        };
        // task_1 的 task_blocked 與 team_watchdog 去重為 1 項，加上統籌離線 1 項 = 2 項。
        expect(teamPendingCount(events, tasks, summary: summary, watchdogEnabled: true), 2);
        // 舊後端只計 task_blocked = 1 項。
        expect(teamPendingCount(events, tasks, summary: summary, watchdogEnabled: false), 1);
      });
    });
  });

  group('待处理去重：同一件事只算一次，清单、数字与摘要一致', () {
    TeamEvent event(int seq, String kind, String task, String session, [Map<String, Object?> payload = const {}]) =>
        TeamEvent.fromJson({
          'seq': seq,
          'teamId': 'team_1',
          'kind': kind,
          'sessionId': session,
          'taskId': task,
          'createdAt': _baseNow - 60_000 + seq,
          'payload': payload,
        });
    final question = {
      'approvalId': 'ap_1',
      'resolved': false,
      'questions': [
        {'question': '保留吗？', 'options': <Object>[]},
      ],
    };

    /// 兩項任務：後端的 task_1、前端的 task_2。[atts] 照任務放看守異常。清單與數字一定相同，回傳（詳情、摘要、清單）。
    ({int count, int summary, List<TeamPendingItem> items}) run(
      List<TeamEvent> events, {
      Map<String, Map<String, Object?>> atts = const {},
      Set<String> blocked = const {},
      int approvals = 0,
    }) {
      final summary = TeamSummary.fromJson({
        'id': 'team_1',
        'name': '核心开发组',
        'projectId': 'p1',
        'status': 'active',
        'createdAt': 0,
        'updatedAt': _baseNow,
        'stats': {
          'totalTasks': 2,
          'waitingApprovals': approvals,
          'blockedTasks': blocked.length,
          'attentionTasks': atts.length,
        },
        'primaryLeaderSessionId': 's_lead',
        'members': [
          _memberJson('s_lead', '统筹', role: 'leader', order: 0),
          _memberJson('s_be', '后端', order: 1, attention: atts['task_1']),
          _memberJson('s_fe', '前端', order: 2, attention: atts['task_2']),
        ],
      });
      final tasks = {
        for (final (id, session) in [('task_1', 's_be'), ('task_2', 's_fe')])
          id: TeamTask.fromJson({
            'id': id,
            'teamId': 'team_1',
            'code': id,
            'title': id,
            'assigneeSessionId': session,
            'status': blocked.contains(id) ? 'blocked' : 'running',
            'createdAt': 0,
            'updatedAt': _baseNow,
            'attention': ?atts[id],
          }),
      };
      final items = teamPendingItems(summary: summary, events: events, tasks: tasks, watchdogEnabled: true);
      final count = teamPendingCount(events, tasks, summary: summary, watchdogEnabled: true);
      expect(count, items.length);
      expect(teamActionCards(events, tasks, watchdogEnabled: true).length, lessThanOrEqualTo(count));
      return (count: count, summary: summary.alertCountFor(watchdogEnabled: true), items: items);
    }

    Map<String, Object?> att(String kind, {String task = 'task_1', String? approvalId, List<String>? actions}) =>
        _attJson(
          id: 'inc_$task',
          taskId: task,
          sessionId: task == 'task_1' ? 's_be' : 's_fe',
          kind: kind,
          approvalId: approvalId,
          actions: actions ?? const ['resend'],
        );

    test('提问＋看守、审批＋看守只算一项；刚处理完而看守还没解除时不算', () {
      for (final (kind, payload) in [
        ('awaitingAnswer', question),
        ('awaitingApproval', {'approvalId': 'ap_1', 'tool': 'Bash', 'resolved': false}),
      ]) {
        final atts = {'task_1': att(kind, approvalId: 'ap_1')};
        final open = run([event(1, 'approval', 'task_1', 's_be', payload)], atts: atts, approvals: 1);
        expect((open.count, open.summary), (1, 1), reason: kind);
        expect(open.items.single.kind, TeamPendingKind.approval);
        final done = run([
          event(1, 'approval', 'task_1', 's_be', {...payload, 'resolved': true}),
        ], atts: atts);
        expect(done.count, 0, reason: '$kind 已处理');
      }
    });

    test('会话结束的暂停＋看守只算一项，留下的那一项能重新执行', () {
      final paused = [event(1, 'recovery', 'task_1', 's_be')];
      final exited = run(paused, atts: {'task_1': att('exited')}, blocked: {'task_1'});
      expect(exited.items.single.kind, TeamPendingKind.watchdog);
      // 連線中斷的看守沒有「重新发送」：留下可以重試、轉派的暫停。
      final gone = run(
        paused,
        atts: {'task_1': att('disconnected', actions: const [])},
        blocked: {'task_1'},
      );
      expect(gone.items.single.kind, TeamPendingKind.pausedTask);
    });

    test('同一项任务既受阻又有看守异常只算一项，留成员回报的那一则', () {
      final blocked = run(
        [event(1, 'task_blocked', 'task_1', 's_be')],
        atts: {'task_1': att('exited')},
        blocked: {'task_1'},
      );
      expect(blocked.count, 1);
      final open = teamOpenIssues(
        [event(1, 'task_blocked', 'task_1', 's_be')],
        {
          'task_1': TeamTask.fromJson({
            'id': 'task_1',
            'code': 'T1',
            'title': 'T1',
            'status': 'blocked',
            'assigneeSessionId': 's_be',
            'attention': att('exited'),
          }),
        },
        watchdogEnabled: true,
      );
      expect(open.pauses, {1});
      expect(open.attentions, isEmpty);
    });

    test('拒绝权限请求造成的暂停：没有暂停卡也算一项，能重试、转派', () {
      final denied = [
        event(1, 'approval', 'task_1', 's_be', {'approvalId': 'ap_1', 'resolved': true, 'decision': 'deny'}),
        event(2, 'system', 'task_1', 's_be', {'approvalId': 'ap_1', 'decision': 'deny', 'text': '已拒绝权限请求，任务已暂停'}),
      ];
      // 同一位成員排隊中的任務會一起暫停：各算一項。
      final both = run(denied, blocked: {'task_1', 'task_2'});
      expect((both.count, both.summary), (2, 2));
      expect(both.items.map((item) => item.kind).toSet(), {TeamPendingKind.pausedTask});
      expect({for (final item in both.items) item.taskId: item.note}, {'task_1': '已拒绝权限请求，任务已暂停', 'task_2': null});
      // 重新執行之後不算；同一項任務又有看守異常時只算看守那一項；之後另有暫停卡時只算暫停卡。
      expect(run(denied).count, 0);
      expect(
        run(denied, atts: {'task_1': att('exited')}, blocked: {'task_1'}).items.single.kind,
        TeamPendingKind.watchdog,
      );
      final stopped = run([...denied, event(3, 'recovery', 'task_1', 's_be')], blocked: {'task_1'});
      expect(stopped.items.single.event?.seq, 3);
    });

    test('两件真的不同的事算两项', () {
      final events = [event(1, 'approval', 'task_1', 's_be', question)];
      // 另一個審批的看守、另一位成員無進展。
      expect(run(events, atts: {'task_1': att('awaitingAnswer', approvalId: 'ap_2')}, approvals: 2).count, 2);
      final both = run(events, atts: {'task_2': att('noProgress', task: 'task_2')}, approvals: 1);
      expect((both.count, both.summary), (2, 2));
      // 一項任務暫停、另一位成員的會話已退出。
      final apart = run(
        [event(1, 'recovery', 'task_1', 's_be')],
        atts: {'task_2': att('exited', task: 'task_2')},
        blocked: {'task_1'},
      );
      expect((apart.count, apart.summary), (2, 2));
    });

    test('后端给了 stats.pendingItems 就用它，没有时照旧估算', () {
      TeamSummary summary(int? pending) => TeamSummary.fromJson({
        'id': 'team_1',
        'name': '核心开发组',
        'projectId': 'p1',
        'status': 'active',
        'createdAt': 0,
        'updatedAt': 0,
        'stats': {'waitingApprovals': 1, 'blockedTasks': 1, 'attentionTasks': 1, 'pendingItems': ?pending},
        'members': [
          _memberJson('s_lead', '统筹', role: 'leader', order: 0),
          _memberJson('s_be', '后端', attention: att('exited')),
        ],
      });
      expect(summary(2).alertCountFor(watchdogEnabled: true), 2);
      expect(summary(0).alertCountFor(watchdogEnabled: true), 0);
      expect(summary(null).alertCountFor(watchdogEnabled: true), 3);
      expect(summary(null).alertCountFor(watchdogEnabled: false), 2);
    });

    test('达到轮次上限的任务一定已暂停，摘要也只算一项', () {
      final limit = run(
        [event(1, 'task_blocked', 'task_1', 's_be')],
        atts: {'task_1': att('roundLimit')},
        blocked: {'task_1'},
      );
      expect((limit.count, limit.summary), (1, 1));
    });
  });

  test('teamPendingParts：写了任务的审批照任务分，没写任务的照成员分，统筹的另算，与 teamPendingCount 对得上', () {
    final summary = TeamSummary.fromJson({
      'id': 'team_1',
      'name': '核心开发组',
      'projectId': 'p1',
      'status': 'active',
      'createdAt': _baseNow - 100_000,
      'updatedAt': _baseNow,
      'watchdog': {'pendingLeaderNotices': 1, 'oldestPendingAt': _baseNow - 60_000, 'leaderBlockReason': 'offline'},
      'stats': {'totalTasks': 2, 'doneTasks': 0},
      'primaryLeaderSessionId': 's_lead',
      'members': [
        _memberJson('s_lead', '统筹', role: 'leader', order: 0),
        _memberJson('s_be', '后端', order: 1),
        _memberJson('s_fe', '前端', order: 2),
      ],
    });
    TeamTask task(String id, String session, String status) => TeamTask.fromJson({
      'id': id,
      'teamId': 'team_1',
      'code': id.toUpperCase(),
      'title': id,
      'assigneeSessionId': session,
      'status': status,
      'createdAt': _baseNow - 80_000,
      'updatedAt': _baseNow - 10_000,
    });
    final tasks = {
      'task_be': task('task_be', 's_be', 'running'),
      'task_fe': task('task_fe', 's_fe', 'running'),
      'task_fe2': task('task_fe2', 's_fe', 'pending'),
      'task_old': task('task_old', 's_fe', 'done'),
      'task_lead': task('task_lead', 's_lead', 'running'),
    };
    var seq = 0;
    TeamEvent approval(String session, {String? taskId, bool resolved = false}) => TeamEvent.fromJson({
      'seq': ++seq,
      'teamId': 'team_1',
      'kind': 'approval',
      'sessionId': session,
      'taskId': ?taskId,
      'createdAt': _baseNow - 5_000,
      'payload': {'approvalId': 'ap_$seq', if (resolved) 'resolved': true},
    });
    final events = [
      // 後端寫了任務 ID 的成員審批（看守尚未建「等待批准」事故）。
      approval('s_be', taskId: 'task_be'),
      // 事件沒寫任務（後端判定不是在做任務）：不推斷歸到哪一項任務，照成員計（前端手上有兩項未結束任務）。
      approval('s_fe'),
      approval('s_fe'),
      // 統籌自己沒寫任務的審批。
      approval('s_lead'),
      // 統籌席位（休假時的代理統籌同樣是統籌席位）做任務時發出的審批：先看任務 ID，歸到任務。
      approval('s_lead', taskId: 'task_lead'),
      // 已處理的不算。
      approval('s_be', taskId: 'task_be', resolved: true),
    ];
    final parts = teamPendingParts(events, tasks, summary: summary, watchdogEnabled: true);
    expect(parts.approvals, {'task_be': 1, 'task_lead': 1});
    expect(parts.members, {'s_fe': 2});
    // 統籌的審批 1 項 + 統籌無法接收通知 1 項。
    expect(parts.leader, 2);
    final total = teamPendingCount(events, tasks, summary: summary, watchdogEnabled: true);
    int sum(Map<String, int> counts) => counts.values.fold(0, (a, b) => a + b);
    expect(sum(parts.approvals) + sum(parts.members) + parts.leader, total);
    // 舊後端（不啟用看守）不計統籌無法接收通知。
    expect(teamPendingParts(events, tasks, summary: summary).leader, 1);
  });

  group('團隊設定與新建團隊的異常提醒檔位', () {
    Map<String, Object?> teamPayload({String profile = 'standard'}) => {
      'id': 'team_1',
      'name': '核心开发组',
      'projectId': 'p1',
      'autoWorktree': true,
      'idleSleepMinutes': 10,
      'notifyLeader': true,
      'watchdogProfile': profile,
      'status': 'active',
      'createdAt': _baseNow - 100_000,
      'updatedAt': _baseNow,
      'lastSeq': 1,
      'revision': 2,
      'stats': {'totalTasks': 0, 'doneTasks': 0},
      'members': [_memberJson('s_lead', '统筹', role: 'leader', order: 0), _memberJson('s_be', '后端主力', order: 1)],
      'tasks': const [],
      'events': const [],
    };

    testWidgets('支援 teamWatchdog 時團隊設定與新建團隊可讀寫「标准」「宽松」，舊後端不顯示且不送欄位', (tester) async {
      _setDesktopSize(tester);
      final api = _WatchdogApi();
      api.answer = (method, path) {
        if (method == 'GET' && path.startsWith('/teams/team_1')) return teamPayload();
        if (method == 'PATCH' && path == '/teams/team_1') return teamPayload(profile: 'relaxed');
        if (method == 'POST' && path == '/teams') return teamPayload(profile: 'relaxed');
        return const {'models': []};
      };

      final space = _Space(api);
      final summary = TeamSummary.fromJson(teamPayload());
      space.putTeam(summary);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        _appShell(
          Builder(
            builder: (ctx) => Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  GestureDetector(
                    onTap: () => unawaited(
                      showSheet<void>(
                        ctx,
                        title: '团队设置与归档',
                        builder: (_) => TeamManageSheet(controller: controller, summary: summary, onArchived: (_) {}),
                      ),
                    ),
                    child: const Text('打开管理'),
                  ),
                  GestureDetector(
                    onTap: () => unawaited(showCreateTeamSheet(ctx, space: space, initialProjectId: 'p1')),
                    child: const Text('打开新建'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开管理'));
      await tester.pumpAndSettle();

      expect(find.text('异常提醒'), findsOneWidget);
      expect(find.text(teamWatchdogProfileNote), findsOneWidget);
      expect(find.text('标准'), findsOneWidget);
      expect(find.text('宽松'), findsOneWidget);

      await tester.tap(find.text('宽松'));
      await tester.pump();
      await tester.tap(find.text('保存更改'));
      await tester.pumpAndSettle();

      final patch = api.patchBodies.lastWhere((e) => e.$1 == '/teams/team_1').$2 as Map<String, dynamic>;
      expect(patch['watchdogProfile'], 'relaxed');

      // 打開新建團隊面板並切換為「宽松」。
      await tester.tap(find.text('打开新建'));
      await tester.pumpAndSettle();

      expect(find.text('异常提醒'), findsOneWidget);
      await tester.ensureVisible(find.text('宽松'));
      await tester.tap(find.text('宽松'));
      await tester.pump();
      await tester.tap(find.text('创建团队'));
      await tester.pumpAndSettle();

      final createBody = api.postBodies.lastWhere((e) => e.$1 == '/teams').$2 as Map<String, dynamic>;
      expect(createBody['watchdogProfile'], 'relaxed');

      // 舊後端（無 capabilities.teamWatchdog）：不顯示「异常提醒」，保存設定不帶 watchdogProfile。
      final legacyApi = _WatchdogApi();
      legacyApi.answer = (method, path) {
        if (method == 'GET' && path.startsWith('/teams/team_1')) return teamPayload();
        if (method == 'PATCH' && path == '/teams/team_1') return teamPayload();
        return const {'models': []};
      };
      final legacySpace = _Space(legacyApi, features: const {'teamLeaderControl': true});
      legacySpace.putTeam(summary);
      final legacyCtrl = TeamController(space: legacySpace, teamId: 'team_1');
      addTearDown(legacyCtrl.dispose);

      await tester.pumpWidget(
        _appShell(
          Builder(
            builder: (ctx) => Center(
              child: GestureDetector(
                onTap: () => unawaited(
                  showSheet<void>(
                    ctx,
                    title: '团队设置与归档',
                    builder: (_) => TeamManageSheet(controller: legacyCtrl, summary: summary, onArchived: (_) {}),
                  ),
                ),
                child: const Text('打开旧版管理'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开旧版管理'));
      await tester.pumpAndSettle();

      expect(find.text('异常提醒'), findsNothing);
      await tester.tap(find.text('保存更改'));
      await tester.pumpAndSettle();
      final legacyPatch = legacyApi.patchBodies.last.$2 as Map<String, dynamic>;
      expect(legacyPatch.containsKey('watchdogProfile'), isFalse);
    });
  });

  group('統籌頁異常卡片、動作按鈕、空輸出、過期拒絕與未讀計數', () {
    Map<String, Object?> buildTeamDetail({
      bool noAttentions = false,
      Map<String, Object?>? task1Attention,
      Map<String, Object?>? watchdogSummary,
      List<Map<String, Object?>> extraEvents = const [],
      int revision = 1,
      int lastSeq = 5,
    }) {
      final att1 = noAttentions
          ? null
          : (task1Attention ??
                _attJson(
                  id: 'inc_t1',
                  taskId: 'task_1',
                  attemptId: 'att_v1',
                  sessionId: 's_be',
                  kind: 'notStarted',
                  since: _baseNow - 60_000,
                  reason: '尚未确认接手',
                  actions: const ['viewLastReply', 'resend', 'remind', 'reassign'],
                ));
      final att2 = noAttentions
          ? null
          : _attJson(
              id: 'inc_t2',
              taskId: 'task_2',
              attemptId: 'att_t2',
              sessionId: 's_fe',
              kind: 'noConclusion',
              since: _baseNow - 30_000,
              reason: '',
              actions: const ['viewLastReply', 'remind'],
            );
      final attCount = (att1 != null ? 1 : 0) + (att2 != null ? 1 : 0);
      return {
        'id': 'team_1',
        'name': '看守验收团队',
        'projectId': 'p1',
        'status': 'active',
        'watchdogProfile': 'standard',
        'watchdog':
            watchdogSummary ??
            (noAttentions
                ? {'pendingLeaderNotices': 0, 'oldestPendingAt': null, 'leaderBlockReason': null}
                : {'pendingLeaderNotices': 2, 'oldestPendingAt': _baseNow - 90_000, 'leaderBlockReason': 'offline'}),
        'createdAt': _baseNow - 300_000,
        'updatedAt': _baseNow,
        'lastSeq': lastSeq,
        'revision': revision,
        'hasOlder': false,
        'stats': {
          'totalTasks': 2,
          'doneTasks': 0,
          'runningMembers': 2,
          'waitingApprovals': 0,
          'blockedTasks': 0,
          'attentionTasks': attCount,
        },
        'members': [
          _memberJson('s_lead', '统筹', role: 'leader', live: 'ended', order: 0),
          _memberJson(
            's_be',
            '后端主力',
            live: 'running',
            order: 1,
            taskId: 'task_1',
            taskCode: 'T01',
            taskTitle: '实现看守接口',
            attention: att1,
          ),
          _memberJson(
            's_fe',
            '前端主力',
            live: 'idle',
            order: 2,
            taskId: 'task_2',
            taskCode: 'T02',
            taskTitle: '实现看守卡片',
            attention: att2,
          ),
        ],
        'tasks': [
          {
            'id': 'task_1',
            'teamId': 'team_1',
            'code': 'T01',
            'title': '实现看守接口',
            'assigneeSessionId': 's_be',
            'status': 'running',
            'createdAt': _baseNow - 120_000,
            'updatedAt': _baseNow - 60_000,
            'deliveredAt': _baseNow - 60_000,
            'attention': att1,
            'noticeRounds': {'used': 1, 'limit': 3, 'cycleId': 'c1', 'pausedByLimit': false},
          },
          {
            'id': 'task_2',
            'teamId': 'team_1',
            'code': 'T02',
            'title': '实现看守卡片',
            'assigneeSessionId': 's_fe',
            'status': 'running',
            'createdAt': _baseNow - 110_000,
            'updatedAt': _baseNow - 30_000,
            'deliveredAt': _baseNow - 90_000,
            'attention': att2,
          },
        ],
        'events': [
          {
            'seq': 1,
            'teamId': 'team_1',
            'kind': 'dispatch',
            'sessionId': 's_lead',
            'taskId': 'task_1',
            'createdAt': _baseNow - 120_000,
            'payload': {
              'text': '派发 T01',
              'assignments': [
                {'code': 'T01', 'title': '实现看守接口', 'sessionId': 's_be'},
              ],
            },
          },
          {
            'seq': 2,
            'teamId': 'team_1',
            'kind': 'dispatch',
            'sessionId': 's_lead',
            'taskId': 'task_2',
            'createdAt': _baseNow - 110_000,
            'payload': {
              'text': '派发 T02',
              'assignments': [
                {'code': 'T02', 'title': '实现看守卡片', 'sessionId': 's_fe'},
              ],
            },
          },
          ...extraEvents,
        ],
      };
    }

    Map<String, Object?> leaderTranscript() => {
      'parser': 1,
      'available': true,
      'agentSessionId': 'a_lead',
      'start': 0,
      'cursor': 100,
      'size': 100,
      'more': false,
      'events': [
        {'kind': 'user', 'uuid': 'u1', 'at': _baseNow - 200_000, 'text': '请开始本批次任务'},
        {'kind': 'assistant', 'uuid': 'a1', 'at': _baseNow - 195_000, 'text': '好的，已拆分并派发给前后端成员。'},
        {'kind': 'turn', 'at': 1, 'ms': 1000},
      ],
    };

    testWidgets('展示異常狀態文字、重送風險確認、空輸出「没有可显示的输出」、過期拒絕刷新與轉派／提醒', (tester) async {
      _setDesktopSize(tester);
      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(_baseNow)), () async {
        final api = _WatchdogApi();
        var currentDetail = buildTeamDetail();
        var resendReturnStaleOnce = false;
        var lastReplyText = '';

        api.answer = (method, path) {
          if (method == 'GET' && path.startsWith('/sessions/s_lead/transcript')) {
            return leaderTranscript();
          }
          if (method == 'GET' && path.startsWith('/teams/team_1/tasks/')) {
            if (path.contains('/watchdog/last-reply')) {
              return {
                'taskId': 'task_1',
                'attemptId': 'att_v1',
                'sessionId': 's_be',
                'replyKey': 'rk_1',
                'at': _baseNow - 20_000,
                'text': lastReplyText,
                'truncated': false,
              };
            }
          }
          if (method == 'GET' && path.startsWith('/teams/team_1')) {
            return currentDetail;
          }
          if (method == 'POST' && path == '/teams/team_1/tasks/task_1/watchdog/resend') {
            if (resendReturnStaleOnce) {
              resendReturnStaleOnce = false;
              // 後端拒絕過期操作後，下一次 GET /teams/team_1 回傳更新後的 attempt_v2。
              currentDetail = buildTeamDetail(
                revision: 2,
                task1Attention: _attJson(
                  id: 'inc_t1',
                  taskId: 'task_1',
                  attemptId: 'att_v2',
                  sessionId: 's_be',
                  kind: 'notStarted',
                  since: _baseNow - 60_000,
                  reason: '尚未确认接手',
                  actions: const ['viewLastReply', 'resend', 'remind', 'reassign'],
                ),
              );
              return const ApiError('任务状态已变化，请刷新后重试', 409, {'code': 'stale_attempt', 'error': '任务状态已变化，请刷新后重试'});
            }
            return {'taskId': 'task_1', 'attemptId': 'att_v3', 'queueId': 'q_1', 'revision': 3};
          }
          if (method == 'POST' && path == '/teams/team_1/tasks/task_1/watchdog/remind') {
            return {'taskId': 'task_1', 'attemptId': 'att_v2', 'queueId': 'q_2', 'revision': 4};
          }
          if (method == 'POST' && path == '/teams/team_1/tasks/task_1/watchdog/reassign') {
            return {
              'taskId': 'task_1',
              'attemptId': 'att_v4',
              'assigneeSessionId': 's_fe',
              'queueId': 'q_3',
              'revision': 5,
            };
          }
          if (method == 'GET' && path.startsWith('/projects/')) {
            return const {'repo': false};
          }
          return const {'ok': true};
        };

        final space = _Space(api);
        space.putTeam(TeamSummary.fromJson(currentDetail));
        final leadSession = Session.fromJson(const {
          'id': 's_lead',
          'projectId': 'p1',
          'title': '统筹',
          'agent': 'claude',
          'createdAt': _baseNow - 300_000,
          'status': 'running',
        });
        space.sessions = [leadSession];

        await tester.pumpWidget(
          _appShell(
            SessionScreen(
              space: space,
              session: leadSession,
              now: _baseNow,
              waiting: 0,
              visible: false,
              onMenu: () {},
              onMissing: (_) {},
              teamLead: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
            ),
          ),
        );
        await _settle(tester);

        // 1. 頁頂顯示統籌離線橫條「统筹未运行，通知已暂存」與「恢复统筹」，狀態列計入 2 項異常 + 1 項統籌未運行 = 3 待处理。
        expect(find.text('统筹未运行，通知已暂存'), findsOneWidget);
        expect(find.text('恢复统筹'), findsOneWidget);
        expect(find.text('3 待处理'), findsOneWidget);

        // 切換至「团队动态」分頁查看任務卡。
        await tester.tap(find.byKey(const ValueKey('leader-tab:team')));
        await _settle(tester);

        expect(find.text('未开始 · 已发送 1 分钟，尚未确认接手'), findsOneWidget);
        expect(find.text('已停止，未汇报'), findsAtLeastNWidgets(1));

        // 2. 點「查看最后回复」（task_1）：空字串時顯示「没有可显示的输出」。
        final box1 = find.byKey(const ValueKey('watchdog-box:inc_t1'));
        await tester.tap(find.descendant(of: box1, matching: find.text('查看最后回复')));
        await _settle(tester);
        expect(find.text('没有可显示的输出'), findsOneWidget);
        await tester.tap(find.text('关闭'));
        await _settle(tester);

        // 有安全摘要文字時顯示對應內容。
        lastReplyText = '已完成存储层 schema 迁移，正在整理接口返回。';
        await tester.tap(find.descendant(of: box1, matching: find.text('查看最后回复')));
        await _settle(tester);
        expect(find.textContaining('已完成存储层 schema 迁移', findRichText: true), findsOneWidget);
        await tester.tap(find.text('关闭'));
        await _settle(tester);

        // 3. 點「重新发送」：先展開重複執行風險確認，未確認前不發送 POST。
        await tester.tap(find.descendant(of: box1, matching: find.text('重新发送')));
        await _settle(tester);
        expect(find.text('原消息可能已执行，确认重新发送？'), findsOneWidget);
        expect(api.postBodies.where((e) => e.$1.endsWith('/watchdog/resend')), isEmpty);

        // 點「取消」收起確認框且不送出。
        await tester.tap(find.descendant(of: box1, matching: find.text('取消')));
        await _settle(tester);
        expect(find.text('原消息可能已执行，确认重新发送？'), findsNothing);

        // 4. 模擬過期操作 409 stale_attempt：確認重送後顯示拒絕原因並自動觸發 GET /teams/team_1 刷新（不自動重送）。
        resendReturnStaleOnce = true;
        final getsBefore = api.requests.where((r) => r.$1 == 'GET' && Uri.parse(r.$2).path == '/teams/team_1').length;
        await tester.tap(find.descendant(of: box1, matching: find.text('重新发送')));
        await _settle(tester);
        await tester.tap(find.descendant(of: box1, matching: find.text('确认重新发送')));
        await _settle(tester);

        expect(find.descendant(of: box1, matching: find.text('任务状态已变化，请刷新后重试')), findsOneWidget);
        final getsAfter = api.requests.where((r) => r.$1 == 'GET' && Uri.parse(r.$2).path == '/teams/team_1').length;
        expect(getsAfter, greaterThan(getsBefore));
        expect(api.postBodies.where((e) => e.$1.endsWith('/watchdog/resend')).length, 1);

        // 5. 刷新後卡片已更新為 att_v2，再次點「重新发送」→「确认重新发送」帶新 attempt_v2 與 confirmPossibleDuplicate=true 送出。
        await tester.tap(find.descendant(of: box1, matching: find.text('重新发送')));
        await _settle(tester);
        await tester.tap(find.descendant(of: box1, matching: find.text('确认重新发送')));
        await _settle(tester);

        final resendBody =
            api.postBodies.lastWhere((e) => e.$1.endsWith('/watchdog/resend')).$2 as Map<String, dynamic>;
        expect(resendBody['incidentId'], 'inc_t1');
        expect(resendBody['attemptId'], 'att_v2');
        expect(resendBody['confirmPossibleDuplicate'], isTrue);
        expect((resendBody['requestId'] as String).isNotEmpty, isTrue);

        // 6. 點「提醒成员」與「转派」。
        await tester.tap(find.descendant(of: box1, matching: find.text('提醒成员')));
        await _settle(tester);
        final remindBody =
            api.postBodies.lastWhere((e) => e.$1.endsWith('/watchdog/remind')).$2 as Map<String, dynamic>;
        expect(remindBody['incidentId'], 'inc_t1');
        expect(remindBody['attemptId'], 'att_v2');

        await tester.tap(find.descendant(of: box1, matching: find.text('转派')));
        await _settle(tester);
        await tester.tap(find.text('前端主力').last);
        await _settle(tester);
        final reassignBody =
            api.postBodies.lastWhere((e) => e.$1.endsWith('/watchdog/reassign')).$2 as Map<String, dynamic>;
        expect(reassignBody['assigneeSessionId'], 's_fe');
        expect(reassignBody['attemptId'], 'att_v2');

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    });

    testWidgets('停留在「对话」分頁時，新發生的未解決看守異常計入「团队动态」未讀數；舊後端不顯示看守元件', (tester) async {
      _setDesktopSize(tester);
      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(_baseNow)), () async {
        final api = _WatchdogApi();
        var detail = buildTeamDetail(noAttentions: true);

        api.answer = (method, path) {
          if (method == 'GET' && path.startsWith('/sessions/s_lead/transcript')) return leaderTranscript();
          if (method == 'GET' && path.startsWith('/teams/team_1')) return detail;
          if (method == 'GET' && path.startsWith('/projects/')) return const {'repo': false};
          return const {'ok': true};
        };

        final space = _Space(api);
        space.putTeam(TeamSummary.fromJson(detail));
        final leadSession = Session.fromJson(const {
          'id': 's_lead',
          'projectId': 'p1',
          'title': '统筹',
          'agent': 'claude',
          'createdAt': _baseNow - 300_000,
          'status': 'running',
        });
        space.sessions = [leadSession];

        await tester.pumpWidget(
          _appShell(
            SessionScreen(
              space: space,
              session: leadSession,
              now: _baseNow,
              waiting: 0,
              visible: false,
              onMenu: () {},
              onMissing: (_) {},
              teamLead: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
            ),
          ),
        );
        await _settle(tester);

        // 打開時停留在「对话」，尚無新異常，未讀數不顯示。
        expect(find.byKey(const ValueKey('team-lead-unread')), findsNothing);

        // 既有任務 task_1 在 _baseNow + 5000 發生 15 分钟无进展異常並推送新修訂號。
        final newAtt = _attJson(
          id: 'inc_np',
          taskId: 'task_1',
          attemptId: 'att_v1',
          kind: 'noProgress',
          since: _baseNow + 5_000,
          lastProgressAt: _baseNow - 900_000,
          reason: '',
          actions: const ['remind'],
        );
        detail = buildTeamDetail(
          noAttentions: true,
          revision: 2,
          lastSeq: 6,
          extraEvents: [
            {
              'seq': 6,
              'teamId': 'team_1',
              'kind': 'team_watchdog',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': _baseNow + 5_000,
              'payload': {
                'incidentId': 'inc_np',
                'attemptId': 'att_v1',
                'change': 'opened',
                'kind': 'noProgress',
                'text': '任务 T01 已 15 分钟无进展',
                'attention': newAtt,
              },
            },
          ],
        );
        detail = {
          ...detail,
          'stats': {'totalTasks': 2, 'doneTasks': 0, 'runningMembers': 2, 'attentionTasks': 1},
          'tasks': [
            <String, Object?>{...((detail['tasks'] as List)[0] as Map<String, Object?>), 'attention': newAtt},
            (detail['tasks'] as List)[1] as Map<String, Object?>,
          ],
        };
        space.putTeam(TeamSummary.fromJson(detail));
        await _settle(tester);

        // 「团队动态」分頁標籤亮起 1 條未讀，狀態列顯示「1 待处理」。
        expect(find.byKey(const ValueKey('team-lead-unread')), findsOneWidget);
        expect(find.text('1 待处理'), findsOneWidget);

        // 切換到「团队动态」後未讀歸零，卡片顯示「15 分钟无进展」。
        await tester.tap(find.byKey(const ValueKey('leader-tab:team')));
        await _settle(tester);
        expect(find.byKey(const ValueKey('team-lead-unread')), findsNothing);
        expect(find.text('15 分钟无进展'), findsAtLeastNWidgets(1));

        // 舊後端（capabilities 無 teamWatchdog）：即使回傳帶看守資料也不顯示新按鈕或橫條。
        final legacySpace = _Space(api, features: const {'teamLeaderControl': true});
        legacySpace.putTeam(TeamSummary.fromJson(buildTeamDetail()));
        legacySpace.sessions = [leadSession];
        api.answer = (method, path) {
          if (method == 'GET' && path.startsWith('/sessions/s_lead/transcript')) return leaderTranscript();
          if (method == 'GET' && path.startsWith('/teams/team_1')) return buildTeamDetail();
          if (method == 'GET' && path.startsWith('/projects/')) return const {'repo': false};
          return const {'ok': true};
        };

        await tester.pumpWidget(
          _appShell(
            SessionScreen(
              key: const ValueKey('legacy-session'),
              space: legacySpace,
              session: leadSession,
              now: _baseNow,
              waiting: 0,
              visible: false,
              onMenu: () {},
              onMissing: (_) {},
              teamLead: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
            ),
          ),
        );
        await _settle(tester);
        expect(find.text('统筹未运行，通知已暂存'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('leader-tab:team')));
        await _settle(tester);
        expect(find.text('重新发送'), findsNothing);
        expect(find.text('提醒成员'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    });

    testWidgets('同一任務同時存在兩件未解除事故時，時間線與任務卡各自顯示自身文案、動作與 attemptId，互不覆蓋', (tester) async {
      _setDesktopSize(tester);
      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(_baseNow)), () async {
        final attDisc = _attJson(
          id: 'inc_disc',
          taskId: 'task_1',
          attemptId: 'att_d1',
          sessionId: 's_be',
          kind: 'disconnected',
          since: _baseNow - 50_000,
          reason: '',
          actions: const ['viewLastReply', 'remind'],
        );
        final attAns = _attJson(
          id: 'inc_ans',
          taskId: 'task_1',
          attemptId: 'att_a2',
          sessionId: 's_be',
          kind: 'awaitingAnswer',
          since: _baseNow - 20_000,
          reason: '等待确认数据库迁移方案',
          actions: const ['resend', 'reassign'],
        );
        final detail = {
          'id': 'team_1',
          'name': '双事故校验组',
          'projectId': 'p1',
          'status': 'active',
          'watchdogProfile': 'standard',
          'watchdog': {'pendingLeaderNotices': 0, 'oldestPendingAt': null, 'leaderBlockReason': null},
          'createdAt': _baseNow - 200_000,
          'updatedAt': _baseNow,
          'lastSeq': 4,
          'revision': 1,
          'hasOlder': false,
          'stats': {
            'totalTasks': 1,
            'doneTasks': 0,
            'runningMembers': 1,
            'waitingApprovals': 0,
            'blockedTasks': 0,
            'attentionTasks': 1,
          },
          'members': [
            _memberJson('pending:lead', '统筹', role: 'leader', live: 'standby', order: 0),
            _memberJson(
              's_be',
              '后端主力',
              live: 'running',
              order: 1,
              taskId: 'task_1',
              taskCode: 'T01',
              taskTitle: '数据库迁移',
              attention: attAns,
            ),
          ],
          'tasks': [
            {
              'id': 'task_1',
              'teamId': 'team_1',
              'code': 'T01',
              'title': '数据库迁移',
              'assigneeSessionId': 's_be',
              'status': 'running',
              'createdAt': _baseNow - 100_000,
              'updatedAt': _baseNow - 20_000,
              'deliveredAt': _baseNow - 90_000,
              // 任務最高優先事故為 awaitingAnswer（inc_ans），但時間線另有未解除的 disconnected（inc_disc）。
              'attention': attAns,
            },
          ],
          'events': [
            {
              'seq': 1,
              'teamId': 'team_1',
              'kind': 'dispatch',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': _baseNow - 100_000,
              'payload': {
                'text': '派发 T01',
                'assignments': [
                  {'code': 'T01', 'title': '数据库迁移', 'sessionId': 's_be'},
                ],
              },
            },
            {
              'seq': 3,
              'teamId': 'team_1',
              'kind': 'team_watchdog',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': _baseNow - 50_000,
              'payload': {
                'incidentId': 'inc_disc',
                'attemptId': 'att_d1',
                'change': 'opened',
                'kind': 'disconnected',
                'text': '后端主力连接已中断',
                'attention': attDisc,
              },
            },
            {
              'seq': 4,
              'teamId': 'team_1',
              'kind': 'team_watchdog',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': _baseNow - 20_000,
              'payload': {
                'incidentId': 'inc_ans',
                'attemptId': 'att_a2',
                'change': 'opened',
                'kind': 'awaitingAnswer',
                'text': '后端主力正在等待回答',
                'attention': attAns,
              },
            },
          ],
        };

        final api = _WatchdogApi();
        api.answer = (method, path) {
          if (method == 'GET' && path.startsWith('/teams/team_1')) return detail;
          if (method == 'GET' && path.startsWith('/projects/')) return const {'repo': false};
          if (method == 'POST' && path.endsWith('/watchdog/remind')) {
            return {'taskId': 'task_1', 'attemptId': 'att_d1', 'queueId': 'q_rem', 'revision': 2};
          }
          if (method == 'POST' && path.endsWith('/watchdog/resend')) {
            return {'taskId': 'task_1', 'attemptId': 'att_a3', 'queueId': 'q_res', 'revision': 3};
          }
          return const {'ok': true};
        };

        final space = _Space(api);
        space.putTeam(TeamSummary.fromJson(detail));

        await tester.pumpWidget(
          _appShell(
            TeamScreen(teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
          ),
        );
        await _settle(tester);

        // 待處理數字按事故 ID 計算為 2，切換到「待处理」後兩張看守卡各自展示自己的標題與按鈕。
        expect(find.text('2 项待处理'), findsOneWidget);
        await tester.tap(find.text('待处理 (2)'));
        await _settle(tester);

        final boxDisc = find.byKey(const ValueKey('watchdog-box:inc_disc'));
        final boxAns = find.byKey(const ValueKey('watchdog-box:inc_ans'));
        expect(boxDisc, findsOneWidget);
        expect(boxAns, findsOneWidget);
        expect(find.descendant(of: boxDisc, matching: find.text('连接中断，状态待确认')), findsOneWidget);
        expect(find.descendant(of: boxDisc, matching: find.text('提醒成员')), findsOneWidget);
        expect(find.descendant(of: boxDisc, matching: find.text('重新发送')), findsNothing);
        expect(find.descendant(of: boxAns, matching: find.text('等待回答 · 等待确认数据库迁移方案')), findsOneWidget);
        expect(find.descendant(of: boxAns, matching: find.text('重新发送')), findsOneWidget);

        // 點 inc_disc 的「提醒成员」帶 inc_disc 與 att_d1；點 inc_ans 的「重新发送」帶 inc_ans 與 att_a2。
        await tester.tap(find.descendant(of: boxDisc, matching: find.text('提醒成员')));
        await _settle(tester);
        final remindBody =
            api.postBodies.lastWhere((e) => e.$1.endsWith('/watchdog/remind')).$2 as Map<String, dynamic>;
        expect(remindBody['incidentId'], 'inc_disc');
        expect(remindBody['attemptId'], 'att_d1');

        await tester.tap(find.descendant(of: boxAns, matching: find.text('重新发送')));
        await _settle(tester);
        await tester.tap(find.descendant(of: boxAns, matching: find.text('确认重新发送')));
        await _settle(tester);
        final resendBody =
            api.postBodies.lastWhere((e) => e.$1.endsWith('/watchdog/resend')).$2 as Map<String, dynamic>;
        expect(resendBody['incidentId'], 'inc_ans');
        expect(resendBody['attemptId'], 'att_a2');

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    });

    testWidgets('一般暫停（無 incidentId）遇無關看守事故時保留暫停卡與重試；roundLimit 則按事故收起重複暫停卡，awaitingApproval 與審批卡去重', (tester) async {
      _setDesktopSize(tester);
      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(_baseNow)), () async {
        final attDisc = _attJson(
          id: 'inc_disc',
          taskId: 'task_1',
          attemptId: 'att_1',
          sessionId: 's_be',
          kind: 'disconnected',
          since: _baseNow - 40_000,
          reason: '',
          actions: const ['viewLastReply', 'remind'],
        );
        final attRoundLimit = _attJson(
          id: 'inc_rl',
          taskId: 'task_2',
          attemptId: 'att_2',
          sessionId: 's_fe',
          kind: 'roundLimit',
          since: _baseNow - 30_000,
          reason: '已连续 3 轮未完成',
          actions: const ['viewLastReply', 'resend', 'reassign'],
        );
        final attAp = _attJson(
          id: 'inc_ap',
          taskId: 'task_1',
          attemptId: 'att_1',
          sessionId: 's_be',
          kind: 'awaitingApproval',
          since: _baseNow - 15_000,
          reason: '',
          approvalId: 'ap_1',
          actions: const ['viewApproval'],
        );
        final detail = {
          'id': 'team_1',
          'name': '暂停去重校验组',
          'projectId': 'p1',
          'status': 'active',
          'watchdogProfile': 'standard',
          'watchdog': {'pendingLeaderNotices': 0, 'oldestPendingAt': null, 'leaderBlockReason': null},
          'createdAt': _baseNow - 200_000,
          'updatedAt': _baseNow,
          'lastSeq': 8,
          'revision': 1,
          'hasOlder': false,
          'stats': {'totalTasks': 2, 'doneTasks': 0, 'runningMembers': 0, 'blockedTasks': 2, 'attentionTasks': 2},
          'members': [
            _memberJson('s_lead', '统筹', role: 'leader', live: 'running', order: 0),
            _memberJson('s_be', '后端主力', live: 'blocked', order: 1, taskId: 'task_1', attention: attDisc),
            _memberJson('s_fe', '前端主力', live: 'blocked', order: 2, taskId: 'task_2', attention: attRoundLimit),
          ],
          'tasks': [
            {
              'id': 'task_1',
              'teamId': 'team_1',
              'code': 'T01',
              'title': '配额暂停任务',
              'assigneeSessionId': 's_be',
              'status': 'blocked',
              'createdAt': _baseNow - 120_000,
              'updatedAt': _baseNow - 40_000,
              'deliveredAt': _baseNow - 100_000,
              'attention': attDisc,
            },
            {
              'id': 'task_2',
              'teamId': 'team_1',
              'code': 'T02',
              'title': '三轮暂停任务',
              'assigneeSessionId': 's_fe',
              'status': 'blocked',
              'createdAt': _baseNow - 110_000,
              'updatedAt': _baseNow - 30_000,
              'deliveredAt': _baseNow - 90_000,
              'attention': attRoundLimit,
            },
          ],
          'events': [
            {
              'seq': 1,
              'teamId': 'team_1',
              'kind': 'dispatch',
              'sessionId': 's_lead',
              'taskId': 'task_1',
              'createdAt': _baseNow - 120_000,
              'payload': {
                'text': '派发 T01',
                'assignments': [
                  {'code': 'T01', 'title': '配额暂停任务', 'sessionId': 's_be'},
                ],
              },
            },
            {
              'seq': 2,
              'teamId': 'team_1',
              'kind': 'task_blocked',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': _baseNow - 60_000,
              'payload': {'text': '配额已用尽，等待恢复'},
            },
            {
              'seq': 3,
              'teamId': 'team_1',
              'kind': 'team_watchdog',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': _baseNow - 40_000,
              'payload': {'incidentId': 'inc_disc', 'attemptId': 'att_1', 'change': 'opened', 'attention': attDisc},
            },
            {
              'seq': 4,
              'teamId': 'team_1',
              'kind': 'dispatch',
              'sessionId': 's_lead',
              'taskId': 'task_2',
              'createdAt': _baseNow - 110_000,
              'payload': {
                'text': '派发 T02',
                'assignments': [
                  {'code': 'T02', 'title': '三轮暂停任务', 'sessionId': 's_fe'},
                ],
              },
            },
            {
              'seq': 5,
              'teamId': 'team_1',
              'kind': 'task_blocked',
              'sessionId': 's_fe',
              'taskId': 'task_2',
              'createdAt': _baseNow - 30_000,
              // 未帶 incidentId 的三輪暫停，靠 roundLimit + blocked 退路收起舊暫停卡。
              'payload': {'text': '已达 3 轮上限'},
            },
            {
              'seq': 6,
              'teamId': 'team_1',
              'kind': 'team_watchdog',
              'sessionId': 's_fe',
              'taskId': 'task_2',
              'createdAt': _baseNow - 30_000,
              'payload': {'incidentId': 'inc_rl', 'attemptId': 'att_2', 'change': 'opened', 'attention': attRoundLimit},
            },
            {
              'seq': 7,
              'teamId': 'team_1',
              'kind': 'approval',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': _baseNow - 15_000,
              'payload': {'approvalId': 'ap_1', 'tool': 'Bash', 'summary': '运行迁移脚本', 'resolved': false},
            },
            {
              'seq': 8,
              'teamId': 'team_1',
              'kind': 'team_watchdog',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': _baseNow - 15_000,
              'payload': {'incidentId': 'inc_ap', 'attemptId': 'att_1', 'change': 'opened', 'attention': attAp},
            },
          ],
        };

        final api = _WatchdogApi();
        api.answer = (method, path) {
          if (method == 'GET' && path.startsWith('/sessions/s_lead/transcript')) return leaderTranscript();
          if (method == 'GET' && path.startsWith('/teams/team_1')) return detail;
          if (method == 'GET' && path.startsWith('/projects/')) return const {'repo': false};
          return const {'ok': true};
        };

        final space = _Space(api);
        space.putTeam(TeamSummary.fromJson(detail));
        final leadSession = Session.fromJson(const {
          'id': 's_lead',
          'projectId': 'p1',
          'title': '统筹',
          'agent': 'claude',
          'createdAt': _baseNow - 300_000,
          'status': 'running',
        });
        space.sessions = [leadSession];

        await tester.pumpWidget(
          _appShell(
            SessionScreen(
              space: space,
              session: leadSession,
              now: _baseNow,
              waiting: 0,
              visible: false,
              onMenu: () {},
              onMissing: (_) {},
              teamLead: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
            ),
          ),
        );
        await _settle(tester);

        // 待處理項目（同一項任務的暫停與看守只算一件，與後端的 stats.pendingItems 相同）：T01 的暫停與 inc_disc (1) +
        // 審批 ap_1（與 inc_ap 去重算 1）+ T02 的暫停與 inc_rl (1) = 3 項。
        expect(find.text('3 待处理'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('leader-tab:team')));
        await _settle(tester);

        // 審批 1 項與異常 2 項加起來等於狀態列的 3；點異常只看這兩項：T01 保留成員回報的暫停與「重试此任务」，不另放 inc_disc；
        // T02 的暫停由 inc_rl 看守展示，不重複放「重试此任务」；inc_ap 與審批去重，不另放一則看守。
        expect(find.text('1 项等你处理'), findsOneWidget);
        await tester.tap(find.text('2 项异常'));
        await _settle(tester);
        expect(find.text('重试此任务'), findsOneWidget);
        expect(find.byKey(const ValueKey('watchdog-box:inc_disc')), findsNothing);
        expect(find.byKey(const ValueKey('watchdog-box:inc_rl')), findsOneWidget);
        expect(find.byKey(const ValueKey('watchdog-box:inc_ap')), findsNothing);

        // 打開右側檢查器「任务」分頁：T01（看守無 resend）保留「重试」，T02（看守已有 resend）不重複放「重试」。
        await tester.tap(find.text('任务 0/2'));
        await _settle(tester);
        expect(find.text('重试'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    });

    testWidgets('舊後端檢查器任務列不顯示新狀態文字、待處理數維持原樣且不發送任何 /watchdog/ 請求', (tester) async {
      _setDesktopSize(tester);
      final detail = buildTeamDetail();
      final legacyApi = _WatchdogApi();
      legacyApi.answer = (method, path) {
        if (method == 'GET' && path.startsWith('/teams/team_1')) return detail;
        if (method == 'GET' && path.startsWith('/projects/')) return const {'repo': false};
        return const {'ok': true};
      };
      final legacySpace = _Space(legacyApi, features: const {'teamLeaderControl': true, 'teamTaskCancel': true});
      legacySpace.putTeam(TeamSummary.fromJson(detail));

      await tester.pumpWidget(
        _appShell(
          TeamScreen(teamId: 'team_1', space: legacySpace, onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
        ),
      );
      await _settle(tester);

      // 舊後端完全不計入看守異常與統籌離線，沒有「待处理」徽章。
      expect(find.textContaining('项待处理'), findsNothing);
      expect(find.text('统筹未运行，通知已暂存'), findsNothing);

      // 打開右側檢查器：任務列只顯示代號與標題，不出現「未开始」「已停止，未汇报」或「进行中」等新加狀態字。
      await tester.tap(find.bySemanticsLabel('切换检查器'));
      await _settle(tester);
      final inspector = find.byType(TeamInspector);
      expect(inspector, findsOneWidget);
      expect(find.descendant(of: inspector, matching: find.text('实现看守接口')), findsOneWidget);
      expect(find.descendant(of: inspector, matching: find.text('实现看守卡片')), findsOneWidget);
      expect(find.descendant(of: inspector, matching: find.text('未开始')), findsNothing);
      expect(find.descendant(of: inspector, matching: find.text('已停止，未汇报')), findsNothing);
      expect(find.descendant(of: inspector, matching: find.text('进行中')), findsNothing);
      expect(legacyApi.requests.where((r) => r.$2.contains('/watchdog/')), isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('定時器自動推進無進展分鐘數與統籌 busy 滿 10 秒橫幅；TeamScreen 更新 seq 保留確認框與同一 requestId；狀態推進自動清除錯誤文字', (tester) async {
      _setDesktopSize(tester);
      await withClock(tester.binding.clock, () async {
        final startMs = clock.now().millisecondsSinceEpoch;
        var resendFailOnce = true;

        Map<String, Object?> makeDetail({int seq = 3, int revision = 1, String deliveryState = 'pending'}) {
          final att = _attJson(
            id: 'inc_live',
            taskId: 'task_1',
            attemptId: 'att_live',
            sessionId: 's_be',
            kind: 'noProgress',
            since: startMs - 900_000,
            lastProgressAt: startMs - 900_000,
            deliveryState: deliveryState,
            reason: '',
            actions: const ['resend', 'remind'],
          );
          return {
            'id': 'team_1',
            'name': '实时刷新组',
            'projectId': 'p1',
            'status': 'active',
            'watchdogProfile': 'standard',
            'watchdog': {'pendingLeaderNotices': 1, 'oldestPendingAt': startMs - 5_000, 'leaderBlockReason': 'busy'},
            'createdAt': startMs - 950_000,
            'updatedAt': startMs,
            'lastSeq': seq,
            'revision': revision,
            'hasOlder': false,
            'stats': {'totalTasks': 1, 'doneTasks': 0, 'runningMembers': 1, 'attentionTasks': 1},
            'members': [
              _memberJson('pending:lead', '统筹', role: 'leader', live: 'standby', order: 0),
              _memberJson('s_be', '后端主力', live: 'running', order: 1, taskId: 'task_1', attention: att),
            ],
            'tasks': [
              {
                'id': 'task_1',
                'teamId': 'team_1',
                'code': 'T01',
                'title': '长耗时编译',
                'assigneeSessionId': 's_be',
                'status': 'running',
                'createdAt': startMs - 920_000,
                'updatedAt': startMs - 10_000,
                'deliveredAt': startMs - 910_000,
                'attention': att,
              },
            ],
            'events': [
              {
                'seq': seq,
                'teamId': 'team_1',
                'kind': 'team_watchdog',
                'sessionId': 's_be',
                'taskId': 'task_1',
                'createdAt': startMs - 10_000,
                'payload': {
                  'incidentId': 'inc_live',
                  'attemptId': 'att_live',
                  'change': seq == 3 ? 'opened' : 'updated',
                  'kind': 'noProgress',
                  'text': '长时间无进展',
                  'attention': att,
                },
              },
            ],
          };
        }

        var currentDetail = makeDetail();
        final api = _WatchdogApi();
        api.answer = (method, path) {
          if (method == 'GET' && path.startsWith('/teams/team_1')) return currentDetail;
          if (method == 'GET' && path.startsWith('/projects/')) return const {'repo': false};
          if (method == 'POST' && path.endsWith('/watchdog/remind')) {
            return const ApiError('已有提醒等待发送', 409, {'code': 'remind_pending', 'error': '已有提醒等待发送'});
          }
          if (method == 'POST' && path.endsWith('/watchdog/resend')) {
            if (resendFailOnce) {
              resendFailOnce = false;
              return const ApiError('网络暂时不可用', 503, {'error': '网络暂时不可用'});
            }
            return {'taskId': 'task_1', 'attemptId': 'att_next', 'queueId': 'q_ok', 'revision': 5};
          }
          return const {'ok': true};
        };

        final space = _Space(api);
        space.putTeam(TeamSummary.fromJson(currentDetail));

        await tester.pumpWidget(
          _appShell(
            TeamScreen(teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
          ),
        );
        await _settle(tester);

        // 初始：busy 僅等待 5 秒不顯示橫幅，卡片顯示「15 分钟无进展」與「等待汇总后通知统筹」。
        expect(find.text('统筹正在工作，通知排队等待发送'), findsNothing);
        expect(find.text('15 分钟无进展'), findsOneWidget);
        expect(find.text('等待汇总后通知统筹'), findsOneWidget);

        // 推進時間 6 秒（合計等待 11 秒）：無新事件時自動刷出 busy 排隊橫幅。
        await tester.pump(const Duration(seconds: 6));
        expect(find.text('统筹正在工作，通知排队等待发送'), findsOneWidget);

        // 再推進時間 60 秒：無新事件時自動更新為「16 分钟无进展」。
        await tester.pump(const Duration(seconds: 60));
        expect(find.text('16 分钟无进展'), findsOneWidget);

        // 點「提醒成员」觸發 409 錯誤顯示「已有提醒等待发送」。
        final box = find.byKey(const ValueKey('watchdog-box:inc_live'));
        await tester.tap(find.descendant(of: box, matching: find.text('提醒成员')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('已有提醒等待发送'), findsOneWidget);

        // 展開「重新发送」確認框，接著後端推送 seq=4 且 deliveryState 推進為 written：
        // 1) 舊錯誤「已有提醒等待发送」因 deliveryState 推進自動清除；
        // 2) 打開的「原消息可能已执行，确认重新发送？」確認框與 requestId 保持不丟失！
        await tester.tap(find.descendant(of: box, matching: find.text('重新发送')));
        await tester.pump();
        expect(find.text('原消息可能已执行，确认重新发送？'), findsOneWidget);

        currentDetail = makeDetail(seq: 4, revision: 2, deliveryState: 'written');
        space.putTeam(TeamSummary.fromJson(currentDetail));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text('已有提醒等待发送'), findsNothing);
        expect(find.text('原消息可能已执行，确认重新发送？'), findsOneWidget);

        // 第一次點「确认重新发送」503 失敗：確認框保持展開並顯示錯誤；第二次重試成功，沿用完全相同的 requestId。
        await tester.tap(find.descendant(of: box, matching: find.text('确认重新发送')));
        await tester.pump();
        expect(find.text('网络暂时不可用'), findsOneWidget);
        expect(find.text('原消息可能已执行，确认重新发送？'), findsOneWidget);

        await tester.tap(find.descendant(of: box, matching: find.text('确认重新发送')));
        await tester.pump();
        final resendPosts = api.postBodies.where((e) => e.$1.endsWith('/watchdog/resend')).toList();
        expect(resendPosts.length, 2);
        final req1 = (resendPosts[0].$2 as Map<String, dynamic>)['requestId'] as String;
        final req2 = (resendPosts[1].$2 as Map<String, dynamic>)['requestId'] as String;
        expect(req1, isNotEmpty);
        expect(req2, req1);

        // 卸載頁面確認所有計時器均乾淨取消。
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    });

    testWidgets('未讀數依事故 opened 事件時間計算且無 oldestPendingAt 時不反覆跳未讀，通知卡片一則算一件、看「对话」不清零；點待處理定位鍵帶 insert: 前綴；側欄與收起側欄顯示聯集數字', (
      tester,
    ) async {
      _setDesktopSize(tester);
      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(_baseNow)), () async {
        // 1. 驗證 TeamLead：
        // - 已移出成員無 taskId 的看守事件落在 loose，showPending() 傳給 reveal 的鍵為 'insert:event:10'；
        // - noProgress 的 since 早於查看時間，但 opened 事件 createdAt 晚於查看時間時，仍計為 1 條未讀；
        // - 統籌 offline 但 oldestPendingAt 為 null 時，摘要 updatedAt 變大不會反覆產生未讀。
        final looseAtt = _attJson(
          id: 'inc_removed',
          taskId: '',
          attemptId: 'att_r1',
          sessionId: 's_removed',
          kind: 'exited',
          since: _baseNow - 20_000,
          reason: '',
          actions: const ['viewLastReply'],
        );
        var leadDetail = <String, Object?>{
          'id': 'team_1',
          'name': '定位与未读校验组',
          'projectId': 'p1',
          'status': 'active',
          'watchdogProfile': 'standard',
          'watchdog': {'pendingLeaderNotices': 1, 'oldestPendingAt': null, 'leaderBlockReason': 'offline'},
          'createdAt': _baseNow - 300_000,
          'updatedAt': _baseNow,
          'lastSeq': 10,
          'revision': 1,
          'hasOlder': false,
          'stats': {'totalTasks': 0, 'doneTasks': 0, 'runningMembers': 0, 'attentionTasks': 1},
          'members': [_memberJson('s_lead', '统筹', role: 'leader', live: 'ended', order: 0)],
          'tasks': const <Object>[],
          'events': [
            {
              'seq': 10,
              'teamId': 'team_1',
              'kind': 'team_watchdog',
              'sessionId': 's_removed',
              'createdAt': _baseNow - 20_000,
              'payload': {
                'incidentId': 'inc_removed',
                'attemptId': 'att_r1',
                'change': 'opened',
                'kind': 'exited',
                'attention': looseAtt,
              },
            },
          ],
        };

        final api = _WatchdogApi();
        api.answer = (method, path) {
          if (method == 'GET' && path.startsWith('/teams/team_1')) return leadDetail;
          return const {'ok': true};
        };
        final space = _Space(api);
        space.putTeam(TeamSummary.fromJson(leadDetail));

        final revealedKeys = <String>[];
        final draft = TextEditingController();
        final focus = FocusNode();
        addTearDown(draft.dispose);
        addTearDown(focus.dispose);
        late BuildContext hostContext;
        await tester.pumpWidget(
          _appShell(
            Builder(
              builder: (ctx) {
                hostContext = ctx;
                return const SizedBox.shrink();
              },
            ),
          ),
        );
        final lead = TeamLead(
          space: space,
          setup: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
          draft: draft,
          focus: focus,
          contextOf: () => hostContext,
          onMissing: (_) {},
          reveal: revealedKeys.add,
          openInspector: (_, {verifyJob}) {},
        );
        addTearDown(lead.dispose);
        await _settle(tester);

        // 點待處理定位到看守異常：下一幀定位，鍵必須帶 'insert:' 前綴。
        lead.showTab(LeaderTab.team);
        lead.showPending();
        tester.binding.scheduleFrame();
        await tester.pump();
        expect(revealedKeys.last, startsWith('insert:issue:watchdog:'));

        // 在「团队动态」先看過，切回「对话」；此時後端推送 updatedAt 變大（但 oldestPendingAt 仍為 null）：未讀保持 0。
        const emptyRounds = LeaderRounds(chat: [], team: [], teamTimes: []);
        expect(lead.unread(emptyRounds, loaded: true), 0);
        lead.showTab(LeaderTab.chat);
        leadDetail = {...leadDetail, 'updatedAt': _baseNow + 10_000, 'revision': 2};
        space.putTeam(TeamSummary.fromJson(leadDetail));
        await _settle(tester);
        expect(lead.unread(emptyRounds, loaded: true), 0);

        // 接著新開一筆 noProgress 事故：其 since 為 15 分鐘前（早於 seen），但 opened 事件 createdAt 為 _baseNow + 20_000，應算 1 條未讀。
        final oldSinceAtt = _attJson(
          id: 'inc_old_since',
          taskId: 'task_np',
          attemptId: 'att_np',
          sessionId: 's_be',
          kind: 'noProgress',
          since: _baseNow - 900_000,
          lastProgressAt: _baseNow - 900_000,
          actions: const ['remind'],
        );
        leadDetail = {
          ...leadDetail,
          'updatedAt': _baseNow + 20_000,
          'lastSeq': 12,
          'revision': 3,
          'members': [
            _memberJson('s_lead', '统筹', role: 'leader', live: 'ended', order: 0),
            _memberJson('s_be', '后端主力', live: 'running', order: 1, taskId: 'task_np', attention: oldSinceAtt),
          ],
          'tasks': [
            {
              'id': 'task_np',
              'teamId': 'team_1',
              'code': 'T09',
              'title': '无进展任务',
              'assigneeSessionId': 's_be',
              'status': 'running',
              'createdAt': _baseNow - 900_000,
              'updatedAt': _baseNow + 20_000,
              'attention': oldSinceAtt,
            },
          ],
          'events': [
            ...(leadDetail['events']! as List),
            {
              'seq': 11,
              'teamId': 'team_1',
              'kind': 'dispatch',
              'sessionId': 's_lead',
              'taskId': 'task_np',
              'createdAt': _baseNow - 900_000,
              'payload': {
                'text': '派发 T09',
                'assignments': [
                  {'code': 'T09', 'title': '无进展任务', 'sessionId': 's_be'},
                ],
              },
            },
            {
              'seq': 12,
              'teamId': 'team_1',
              'kind': 'team_watchdog',
              'sessionId': 's_be',
              'taskId': 'task_np',
              'createdAt': _baseNow + 20_000,
              'payload': {
                'incidentId': 'inc_old_since',
                'attemptId': 'att_np',
                'change': 'opened',
                'kind': 'noProgress',
                'attention': oldSinceAtt,
              },
            },
          ],
        };
        space.putTeam(TeamSummary.fromJson(leadDetail));
        await _settle(tester);
        expect(lead.unread(emptyRounds, loaded: true), 1);
        // 打開「团队动态」就清掉，回到「对话」後不再算。
        expect(lead.unread(emptyRounds, loaded: true), 1);
        lead.showTab(LeaderTab.team);
        expect(lead.unread(emptyRounds, loaded: true), 0);
        lead.showTab(LeaderTab.chat);
        expect(lead.unread(emptyRounds, loaded: true), 0);

        // 2. 驗證側欄（Sidebar）與收起側欄（SidebarRail）顯示聯集待處理數字（1 筆等批准 + 1 筆未開始 = 2）。
        final sidebarTeam = TeamSummary.fromJson({
          'id': 'team_side',
          'name': '侧栏联集团队',
          'projectId': 'p1',
          'status': 'active',
          'createdAt': _baseNow - 100_000,
          'updatedAt': _baseNow,
          'stats': {
            'totalTasks': 2,
            'doneTasks': 0,
            'runningMembers': 2,
            'waitingApprovals': 1,
            'blockedTasks': 0,
            'attentionTasks': 1,
          },
          'members': [
            _memberJson('s_lead', '统筹', role: 'leader', live: 'running', order: 0),
            _memberJson('s_a', '成员甲', live: 'waiting_approval', order: 1),
            _memberJson(
              's_b',
              '成员乙',
              live: 'running',
              order: 2,
              attention: _attJson(id: 'inc_b', taskId: 'task_b', kind: 'notStarted'),
            ),
          ],
        });
        final sideSpace = _Space(_WatchdogApi());
        sideSpace.putTeam(sidebarTeam);
        final workspace = _FakeWorkspace(sideSpace);
        final prefs = Prefs.memory({'swipeHinted': true});

        await tester.pumpWidget(
          _appShell(
            Row(
              children: [
                SidebarRail(
                  workspace: workspace,
                  activeId: null,
                  now: _baseNow,
                  onSelect: (_) {},
                  onExpand: () {},
                  onNew: () {},
                  onMissing: (_) {},
                  onSelectTeam: (_) {},
                ),
                SizedBox(
                  width: 280,
                  child: Sidebar(
                    workspace: workspace,
                    activeId: null,
                    openIds: const {},
                    mobile: false,
                    prefs: prefs,
                    onSelect: (_) {},
                    onClose: () {},
                    onNew: (_) {},
                    onMissing: (_) {},
                    onSelectTeam: (_) {},
                  ),
                ),
              ],
            ),
          ),
        );
        await _settle(tester);

        // Sidebar 團隊列右側數字徽章顯示聯集「2」（不因 max 少算為 1），SidebarRail 團隊按鈕顯示警示圓點。
        final sidebarBox = find.byType(Sidebar);
        expect(find.descendant(of: sidebarBox, matching: find.text('侧栏联集团队')), findsOneWidget);
        expect(find.descendant(of: sidebarBox, matching: find.text('2')), findsOneWidget);
        expect(
          find.descendant(
            // 收起側欄的團隊入口標籤後面接「 · 工作資料夾名」，用前綴比對。
            of: find.bySemanticsLabel(RegExp(r'^团队协作：侧栏联集团队( · |$)')),
            matching: find.byType(Positioned),
          ),
          findsOneWidget,
        );

        // 切換為無看守能力的舊後端時，僅有看守異常時 SidebarRail 不顯示警示圓點。
        final watchdogOnlyTeam = TeamSummary.fromJson({
          'id': 'team_wd_only',
          'name': '纯看守异常组',
          'projectId': 'p1',
          'status': 'active',
          'createdAt': _baseNow - 100_000,
          'updatedAt': _baseNow,
          'stats': {
            'totalTasks': 1,
            'doneTasks': 0,
            'runningMembers': 1,
            'waitingApprovals': 0,
            'blockedTasks': 0,
            'attentionTasks': 1,
          },
          'members': [_memberJson('s_lead', '统筹', role: 'leader', live: 'running', order: 0)],
        });
        final legacySideSpace = _Space(_WatchdogApi(), features: const {});
        legacySideSpace.putTeam(watchdogOnlyTeam);
        final legacyWorkspace = _FakeWorkspace(legacySideSpace);
        await tester.pumpWidget(
          _appShell(
            SidebarRail(
              workspace: legacyWorkspace,
              activeId: null,
              now: _baseNow,
              onSelect: (_) {},
              onExpand: () {},
              onNew: () {},
              onMissing: (_) {},
              onSelectTeam: (_) {},
            ),
          ),
        );
        await _settle(tester);
        expect(
          find.descendant(of: find.bySemanticsLabel(RegExp(r'^团队协作：纯看守异常组( · |$)')), matching: find.byType(Positioned)),
          findsNothing,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    });

    testWidgets('團隊頁一般暫停遇無關看守事故（含負序號補項）仍保留重試此任務；missing 橫幅顯示「查看成员」；統籌頁任務卡可同時畫多件事故框', (tester) async {
      _setDesktopSize(tester);
      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(_baseNow)), () async {
        final attDisc1 = _attJson(
          id: 'inc_disc_1',
          taskId: 'task_1',
          attemptId: 'att_1',
          sessionId: 's_be',
          kind: 'disconnected',
          since: _baseNow - 20_000,
          reason: '',
          actions: const ['viewLastReply', 'remind'],
        );
        // task_2 的看守事件不在當前已載入 events 中（測試團隊頁「待处理」補入的負序號合成事件也不搶走恢復列）。
        final attDisc2 = _attJson(
          id: 'inc_disc_2',
          taskId: 'task_2',
          attemptId: 'att_2',
          sessionId: 's_fe',
          kind: 'exited',
          since: _baseNow - 15_000,
          reason: '',
          actions: const ['viewLastReply'],
        );
        final detail = {
          'id': 'team_1',
          'name': '团队页暂停恢复校验组',
          'projectId': 'p1',
          'status': 'active',
          'watchdogProfile': 'standard',
          'watchdog': {'pendingLeaderNotices': 1, 'oldestPendingAt': _baseNow - 30_000, 'leaderBlockReason': 'missing'},
          'createdAt': _baseNow - 200_000,
          'updatedAt': _baseNow,
          'lastSeq': 5,
          'revision': 1,
          'hasOlder': true,
          'stats': {'totalTasks': 2, 'doneTasks': 0, 'runningMembers': 0, 'blockedTasks': 2, 'attentionTasks': 2},
          'members': [
            _memberJson('s_be', '后端主力', live: 'blocked', order: 1, taskId: 'task_1', attention: attDisc1),
            _memberJson('s_fe', '前端主力', live: 'blocked', order: 2, taskId: 'task_2', attention: attDisc2),
          ],
          'tasks': [
            {
              'id': 'task_1',
              'teamId': 'team_1',
              'code': 'T01',
              'title': '后端迁移暂停',
              'assigneeSessionId': 's_be',
              'status': 'blocked',
              'createdAt': _baseNow - 120_000,
              'updatedAt': _baseNow - 20_000,
              'deliveredAt': _baseNow - 100_000,
              'attention': attDisc1,
            },
            {
              'id': 'task_2',
              'teamId': 'team_1',
              'code': 'T02',
              'title': '前端构建暂停',
              'assigneeSessionId': 's_fe',
              'status': 'blocked',
              'createdAt': _baseNow - 110_000,
              'updatedAt': _baseNow - 15_000,
              'deliveredAt': _baseNow - 90_000,
              'attention': attDisc2,
            },
          ],
          'events': [
            {
              'seq': 2,
              'teamId': 'team_1',
              'kind': 'task_blocked',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': _baseNow - 50_000,
              'payload': {'taskCode': 'T01', 'taskTitle': '后端迁移暂停', 'text': '配额已用尽，任务已暂停'},
            },
            {
              'seq': 3,
              'teamId': 'team_1',
              'kind': 'task_blocked',
              'sessionId': 's_fe',
              'taskId': 'task_2',
              'createdAt': _baseNow - 45_000,
              'payload': {'taskCode': 'T02', 'taskTitle': '前端构建暂停', 'text': '依赖拉取受阻，任务已暂停'},
            },
            {
              'seq': 5,
              'teamId': 'team_1',
              'kind': 'team_watchdog',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': _baseNow - 20_000,
              'payload': {
                'incidentId': 'inc_disc_1',
                'attemptId': 'att_1',
                'change': 'opened',
                'kind': 'disconnected',
                'attention': attDisc1,
              },
            },
          ],
        };

        final api = _WatchdogApi();
        api.answer = (method, path) {
          if (method == 'GET' && path.startsWith('/teams/team_1')) return detail;
          if (method == 'GET' && path.startsWith('/projects/')) return const {'repo': false};
          return const {'ok': true};
        };
        final space = _Space(api);
        space.putTeam(TeamSummary.fromJson(detail));

        await tester.pumpWidget(
          _appShell(
            TeamScreen(teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
          ),
        );
        await _settle(tester);

        // 1. missing 橫幅顯示名實相符的「查看成员」（不顯示虛假的「设置统筹」）。
        expect(find.text('尚未设置统筹，通知已暂存'), findsOneWidget);
        expect(find.text('查看成员'), findsOneWidget);
        expect(find.text('设置统筹'), findsNothing);

        // 2. 在「全部动态」篩選下，兩張 task_blocked 卡即使後面接著 team_watchdog 事件，仍完整保留「重试此任务」「转派给其他成员」「不再处理」。
        expect(find.text('重试此任务'), findsNWidgets(2));
        expect(find.text('转派给其他成员'), findsNWidgets(2));

        // 3. 切換到「待处理」篩選（此時 task_2 還會補入負序號看守展示項）：兩張暫停卡依然完整保留「重试此任务」。
        await tester.tap(find.textContaining('待处理 ('));
        await _settle(tester);
        expect(find.text('重试此任务'), findsNWidgets(2));
        expect(find.byKey(const ValueKey('watchdog-box:inc_disc_1')), findsOneWidget);
        await tester.drag(find.byType(ListView).last, const Offset(0, -320));
        await _settle(tester);
        expect(find.byKey(const ValueKey('watchdog-box:inc_disc_2')), findsOneWidget);

        // 點「查看成员」打開右側檢查器的成員分頁。
        await tester.tap(find.text('查看成员'));
        await _settle(tester);
        final inspector = find.byType(TeamInspector);
        expect(inspector, findsOneWidget);
        expect(find.descendant(of: inspector, matching: find.text('群成员 (2)')), findsOneWidget);

        // 4. 統籌頁任務卡多事故路徑：同一任務同時有兩件未解除事故時，單張 TeamWorkCardView 內同時呈現兩個獨立看守框。
        final attSecond = _attJson(
          id: 'inc_ans_1',
          taskId: 'task_1',
          attemptId: 'att_1b',
          sessionId: 's_be',
          kind: 'awaitingAnswer',
          since: _baseNow - 10_000,
          reason: '等待确认',
          actions: const ['resend'],
        );
        final leadMultiDetail = {
          'id': 'team_multi',
          'name': '统筹多框组',
          'projectId': 'p1',
          'status': 'active',
          'watchdogProfile': 'standard',
          'watchdog': {'pendingLeaderNotices': 0, 'oldestPendingAt': null, 'leaderBlockReason': null},
          'createdAt': _baseNow - 200_000,
          'updatedAt': _baseNow,
          'lastSeq': 3,
          'revision': 1,
          'hasOlder': false,
          'stats': {'totalTasks': 1, 'doneTasks': 0, 'runningMembers': 1, 'attentionTasks': 1},
          'members': [
            _memberJson('s_lead', '统筹', role: 'leader', live: 'running', order: 0),
            _memberJson('s_be', '后端主力', live: 'running', order: 1, taskId: 'task_1', attention: attSecond),
          ],
          'tasks': [
            {
              'id': 'task_1',
              'teamId': 'team_multi',
              'code': 'T01',
              'title': '双框任务',
              'assigneeSessionId': 's_be',
              'status': 'running',
              'createdAt': _baseNow - 100_000,
              'updatedAt': _baseNow - 10_000,
              'deliveredAt': _baseNow - 90_000,
              'attention': attSecond,
            },
          ],
          'events': [
            {
              'seq': 1,
              'teamId': 'team_multi',
              'kind': 'dispatch',
              'sessionId': 's_lead',
              'taskId': 'task_1',
              'createdAt': _baseNow - 100_000,
              'payload': {
                'text': '派发 T01',
                'assignments': [
                  {'code': 'T01', 'title': '双框任务', 'sessionId': 's_be'},
                ],
              },
            },
            {
              'seq': 2,
              'teamId': 'team_multi',
              'kind': 'team_watchdog',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': _baseNow - 20_000,
              'payload': {'incidentId': 'inc_disc_1', 'attemptId': 'att_1', 'change': 'opened', 'attention': attDisc1},
            },
            {
              'seq': 3,
              'teamId': 'team_multi',
              'kind': 'team_watchdog',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': _baseNow - 10_000,
              'payload': {'incidentId': 'inc_ans_1', 'attemptId': 'att_1b', 'change': 'opened', 'attention': attSecond},
            },
          ],
        };
        api.answer = (method, path) {
          if (method == 'GET' && path.startsWith('/sessions/s_lead/transcript')) return leaderTranscript();
          if (method == 'GET' && path.startsWith('/teams/team_multi')) return leadMultiDetail;
          if (method == 'GET' && path.startsWith('/projects/')) return const {'repo': false};
          return const {'ok': true};
        };
        space.putTeam(TeamSummary.fromJson(leadMultiDetail));
        final leadSession = Session.fromJson(const {
          'id': 's_lead',
          'projectId': 'p1',
          'title': '统筹',
          'agent': 'claude',
          'createdAt': _baseNow - 300_000,
          'status': 'running',
        });
        space.sessions = [leadSession];

        await tester.pumpWidget(
          _appShell(
            SessionScreen(
              space: space,
              session: leadSession,
              now: _baseNow,
              waiting: 0,
              visible: false,
              onMenu: () {},
              onMissing: (_) {},
              teamLead: TeamLeadSetup(
                teamId: 'team_multi',
                onOpenSession: (_) {},
                onArchived: () {},
                plugins: const [],
              ),
            ),
          ),
        );
        await _settle(tester);
        await tester.tap(find.byKey(const ValueKey('leader-tab:team')));
        await _settle(tester);
        expect(find.byKey(const ValueKey('watchdog-box:inc_disc_1')), findsOneWidget);
        expect(find.byKey(const ValueKey('watchdog-box:inc_ans_1')), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    });

    testWidgets('過期操作回 409 後舊事故已解除並換成新事故 ID（或任務已完成無事故）時，以提示顯示被拒原因且不自動重送', (tester) async {
      _setDesktopSize(tester);
      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(_baseNow)), () async {
        final attV1 = _attJson(
          id: 'inc_old_attempt',
          taskId: 'task_1',
          attemptId: 'att_v1',
          sessionId: 's_be',
          kind: 'notStarted',
          since: _baseNow - 65_000,
          reason: '尚未确认接手',
          actions: const ['resend', 'remind'],
        );
        final attV2 = _attJson(
          id: 'inc_new_attempt',
          taskId: 'task_1',
          attemptId: 'att_v2',
          sessionId: 's_be',
          kind: 'notStarted',
          since: _baseNow - 5_000,
          reason: '尚未确认接手',
          actions: const ['resend', 'remind'],
        );

        Map<String, Object?> detailWith({required String status, Map<String, Object?>? att, required int rev}) => {
          'id': 'team_1',
          'name': '过期拒绝校验组',
          'projectId': 'p1',
          'status': 'active',
          'watchdogProfile': 'standard',
          'watchdog': {'pendingLeaderNotices': 0, 'oldestPendingAt': null, 'leaderBlockReason': null},
          'createdAt': _baseNow - 200_000,
          'updatedAt': _baseNow + rev * 1000,
          'lastSeq': 10 + rev,
          'revision': rev,
          'hasOlder': false,
          'stats': {
            'totalTasks': 1,
            'doneTasks': status == 'done' ? 1 : 0,
            'runningMembers': status == 'done' ? 0 : 1,
            'attentionTasks': att == null ? 0 : 1,
          },
          'members': [
            _memberJson('pending:lead', '统筹', role: 'leader', live: 'standby', order: 0),
            _memberJson('s_be', '后端主力', live: 'running', order: 1, taskId: 'task_1', attention: att),
          ],
          'tasks': [
            {
              'id': 'task_1',
              'teamId': 'team_1',
              'code': 'T01',
              'title': '状态跃迁任务',
              'assigneeSessionId': 's_be',
              'status': status,
              'createdAt': _baseNow - 120_000,
              'updatedAt': _baseNow - 5_000,
              'deliveredAt': _baseNow - 90_000,
              'attention': att,
            },
          ],
          'events': [
            if (att != null)
              {
                'seq': 10 + rev,
                'teamId': 'team_1',
                'kind': 'team_watchdog',
                'sessionId': 's_be',
                'taskId': 'task_1',
                'createdAt': _baseNow - 5_000,
                'payload': {
                  'incidentId': att['id'],
                  'attemptId': att['attemptId'],
                  'change': 'opened',
                  'kind': att['kind'],
                  'attention': att,
                },
              },
          ],
        };

        var currentDetail = detailWith(status: 'running', att: attV1, rev: 1);
        final api = _WatchdogApi();
        api.answer = (method, path) {
          if (method == 'GET' && path.startsWith('/teams/team_1')) return currentDetail;
          if (method == 'GET' && path.startsWith('/projects/')) return const {'repo': false};
          if (method == 'POST' && path.endsWith('/watchdog/resend')) {
            // 模擬別人已重送：舊事故 inc_old_attempt 已解除消失，換成全新的 inc_new_attempt。
            currentDetail = detailWith(status: 'running', att: attV2, rev: 2);
            return const ApiError('任务已由其他成员重新派发', 409, {'code': 'stale_attempt', 'error': '任务已由其他成员重新派发'});
          }
          if (method == 'POST' && path.endsWith('/watchdog/remind')) {
            // 模擬任務已結案完成：新舊事故皆已解除，卡片整個消失。
            currentDetail = detailWith(status: 'done', att: null, rev: 3);
            return const ApiError('任务已完成，无法执行此操作', 409, {'code': 'action_unavailable', 'error': '任务已完成，无法执行此操作'});
          }
          return const {'ok': true};
        };

        final space = _Space(api);
        space.putTeam(TeamSummary.fromJson(currentDetail));

        await tester.pumpWidget(
          _appShell(
            TeamScreen(teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
          ),
        );
        await _settle(tester);

        // 1. 在舊事故 inc_old_attempt 上確認重送 -> 409 後舊框消失、換上 inc_new_attempt，且畫面上清楚顯示拒絕原因提示！
        final oldBox = find.byKey(const ValueKey('watchdog-box:inc_old_attempt'));
        expect(oldBox, findsOneWidget);
        await tester.tap(find.descendant(of: oldBox, matching: find.text('重新发送')));
        await tester.pump();
        await tester.tap(find.descendant(of: oldBox, matching: find.text('确认重新发送')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.byKey(const ValueKey('watchdog-box:inc_old_attempt')), findsNothing);
        expect(find.byKey(const ValueKey('watchdog-box:inc_new_attempt')), findsOneWidget);
        expect(find.textContaining('任务已由其他成员重新派发'), findsOneWidget);
        expect(api.postBodies.where((e) => e.$1.endsWith('/watchdog/resend')).length, 1);

        // 等第一則提示自動收起後，再測任務已完成結案、所有看守框皆消失的情況。
        await tester.pump(const Duration(seconds: 5));

        final newBox = find.byKey(const ValueKey('watchdog-box:inc_new_attempt'));
        await tester.tap(find.descendant(of: newBox, matching: find.text('提醒成员')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.byKey(const ValueKey('watchdog-box:inc_new_attempt')), findsNothing);
        expect(find.textContaining('任务已完成，无法执行此操作'), findsOneWidget);

        await tester.pump(const Duration(seconds: 5));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    });

    testWidgets('統籌頁切到其他會話（Offstage／不可見）或 App 進入背景時暫停定時重繪，切回或回前景時立即恢復更新分鐘數', (tester) async {
      _setDesktopSize(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      await withClock(tester.binding.clock, () async {
        final startMs = clock.now().millisecondsSinceEpoch;
        final attNp = _attJson(
          id: 'inc_bg',
          taskId: 'task_1',
          attemptId: 'att_1',
          sessionId: 's_be',
          kind: 'noProgress',
          since: startMs - 900_000,
          lastProgressAt: startMs - 900_000,
          reason: '',
          actions: const ['remind'],
        );
        final detail = {
          'id': 'team_bg',
          'name': '后台暂停计时组',
          'projectId': 'p1',
          'status': 'active',
          'watchdogProfile': 'standard',
          'watchdog': {'pendingLeaderNotices': 0, 'oldestPendingAt': null, 'leaderBlockReason': null},
          'createdAt': startMs - 950_000,
          'updatedAt': startMs,
          'lastSeq': 2,
          'revision': 1,
          'hasOlder': false,
          'stats': {'totalTasks': 1, 'doneTasks': 0, 'runningMembers': 1, 'attentionTasks': 1},
          'members': [
            _memberJson('s_lead', '统筹', role: 'leader', live: 'running', order: 0),
            _memberJson('s_be', '后端主力', live: 'running', order: 1, taskId: 'task_1', attention: attNp),
          ],
          'tasks': [
            {
              'id': 'task_1',
              'teamId': 'team_bg',
              'code': 'T01',
              'title': '耗时任务',
              'assigneeSessionId': 's_be',
              'status': 'running',
              'createdAt': startMs - 920_000,
              'updatedAt': startMs - 10_000,
              'deliveredAt': startMs - 910_000,
              'attention': attNp,
            },
          ],
          'events': [
            {
              'seq': 1,
              'teamId': 'team_bg',
              'kind': 'dispatch',
              'sessionId': 's_lead',
              'taskId': 'task_1',
              'createdAt': startMs - 920_000,
              'payload': {
                'text': '派发 T01',
                'assignments': [
                  {'code': 'T01', 'title': '耗时任务', 'sessionId': 's_be'},
                ],
              },
            },
            {
              'seq': 2,
              'teamId': 'team_bg',
              'kind': 'team_watchdog',
              'sessionId': 's_be',
              'taskId': 'task_1',
              'createdAt': startMs - 10_000,
              'payload': {'incidentId': 'inc_bg', 'attemptId': 'att_1', 'change': 'opened', 'attention': attNp},
            },
          ],
        };

        final api = _WatchdogApi();
        api.answer = (method, path) {
          if (method == 'GET' && path.startsWith('/sessions/s_lead/transcript')) return leaderTranscript();
          if (method == 'GET' && path.startsWith('/teams/team_bg')) return detail;
          if (method == 'GET' && path.startsWith('/projects/')) return const {'repo': false};
          return const {'ok': true};
        };
        final space = _Space(api);
        space.putTeam(TeamSummary.fromJson(detail));
        final leadSession = Session.fromJson({
          'id': 's_lead',
          'projectId': 'p1',
          'title': '统筹',
          'agent': 'claude',
          'createdAt': startMs - 950_000,
          'status': 'running',
        });
        space.sessions = [leadSession];

        final visibleNotifier = ValueNotifier<bool>(true);
        addTearDown(visibleNotifier.dispose);

        await tester.pumpWidget(
          _appShell(
            ValueListenableBuilder<bool>(
              valueListenable: visibleNotifier,
              builder: (context, visible, _) => Offstage(
                offstage: !visible,
                child: TickerMode(
                  enabled: visible,
                  child: SessionScreen(
                    space: space,
                    session: leadSession,
                    now: startMs,
                    waiting: 0,
                    visible: visible,
                    onMenu: () {},
                    onMissing: (_) {},
                    teamLead: TeamLeadSetup(
                      teamId: 'team_bg',
                      onOpenSession: (_) {},
                      onArchived: () {},
                      plugins: const [],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await _settle(tester);
        await tester.tap(find.byKey(const ValueKey('leader-tab:team')));
        await _settle(tester);
        expect(find.text('15 分钟无进展'), findsAtLeastNWidgets(1));

        // 1. 模擬切到其他會話（Offstage + TickerMode 停用 + visible=false），推進 5 分鐘：隱藏期間文字保持未重繪，切回後立刻刷新為 20 分钟无进展。
        visibleNotifier.value = false;
        await tester.pump();
        await tester.pump(const Duration(minutes: 5));
        expect(find.text('20 分钟无进展', skipOffstage: false), findsNothing);

        visibleNotifier.value = true;
        await tester.pump();
        expect(find.text('20 分钟无进展'), findsAtLeastNWidgets(1));

        // 2. 模擬 App 進入背景（inactive）：驗證 TeamLead 與 TeamScreen／TeamWatchdogBox 看守計時器均暫停，回到前景（resumed）立即更新為 25 分钟无进展。
        final draft = TextEditingController();
        final focus = FocusNode();
        addTearDown(draft.dispose);
        addTearDown(focus.dispose);
        late BuildContext hostCtx;
        await tester.pumpWidget(
          _appShell(
            Builder(
              builder: (ctx) {
                hostCtx = ctx;
                return TeamScreen(
                  teamId: 'team_bg',
                  space: space,
                  onOpenSession: (_) {},
                  onArchived: () {},
                  plugins: const [],
                );
              },
            ),
          ),
        );
        final standaloneLead = TeamLead(
          space: space,
          setup: TeamLeadSetup(teamId: 'team_bg', onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
          draft: draft,
          focus: focus,
          contextOf: () => hostCtx,
          onMissing: (_) {},
          reveal: (_) {},
          openInspector: (_, {verifyJob}) {},
        );
        await _settle(tester);
        expect(find.text('20 分钟无进展'), findsOneWidget);

        var bgLeadTicks = 0;
        standaloneLead.addListener(() => bgLeadTicks++);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await tester.pump();
        await tester.pump(const Duration(minutes: 5));
        expect(bgLeadTicks, 0);
        expect(find.text('25 分钟无进展'), findsNothing);
        expect(find.text('20 分钟无进展'), findsOneWidget);

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        expect(bgLeadTicks, greaterThanOrEqualTo(1));
        expect(find.text('25 分钟无进展'), findsOneWidget);

        standaloneLead.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    });
  });
}
