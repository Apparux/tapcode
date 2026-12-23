// 團隊成員待處理彙總與統籌頁置頂提醒測試：
// 1. 純函式：teamPendingItems 組成、排序、去重、寬限期、等待時長格式化，以及與 teamPendingCount／teamPendingParts 的一致性；
// 2. 元件：TeamPendingPinnedBar 置頂提醒的列出、就地展開處理、收合與自動消失，TeamMemberWaitingCard 各類啟動提示與終端等待；
// 3. 整合：統籌頁「对话」底部卡片與「团队动态」頂部置頂提醒同源一致、成員啟動提示在統籌頁點擊「信任此文件夹」送出至成員會話、
//    處理完後置頂提醒與底部卡片自動消失、狀態列「N 待处理」同步更新。
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/api/stream.dart' show SessionStream;
import 'package:tap_code/logic/answered_wait.dart' show AnsweredWait;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_pending.dart';
import 'package:tap_code/logic/view_prefs.dart' show ViewPrefsData;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/team/team_approval_card.dart';
import 'package:tap_code/pages/team/team_lead.dart';
import 'package:tap_code/pages/team/team_ops.dart' show TeamOps;
import 'package:tap_code/pages/team/team_pending_bar.dart';
import 'package:tap_code/platform/platform.dart' show TapSocket;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/session_requests.dart' show SessionRequests;
import 'package:tap_code/state/teams.dart' show TeamController;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ViewPrefs;

import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show wrap;
import 'reconnect_test.dart' show FakeApi;
import 'test_now.dart' show testNow;

class _TestApi extends FakeApi {
  final posts = <(String, Object?)>[];
  Map<String, Object?> teamPayload = const {};
  List<Map<String, Object?>> sessionsPayload = const [];
  var approvalResolved = false;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path.startsWith('/teams/team_1')) {
      return teamPayload as T;
    }
    if (path == '/sessions') {
      return {'sessions': sessionsPayload} as T;
    }
    if (path == '/projects') {
      return {
        'projects': [
          {'id': 'p1', 'name': 'web-app', 'path': '/srv/web-app'},
        ],
      } as T;
    }
    if (path.contains('/transcript')) return {'items': <Object?>[], 'hasMore': false} as T;
    if (path.contains('/commands')) return {'commands': <Object?>[]} as T;
    if (path.contains('/git')) return {'repo': false, 'dir': '/srv/web-app'} as T;
    if (path == '/plugins') return {'plugins': <Object?>[]} as T;
    if (path == '/plugins/lang-convert/settings') return {'settings': null} as T;
    return super.get<T>(path, wait: wait);
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    posts.add((path, body));
    if (path.endsWith('/trust') || path.endsWith('/trust-hooks')) {
      return {'ok': true} as T;
    }
    if (path.contains('/approvals/')) {
      approvalResolved = true;
      return {'ok': true} as T;
    }
    return <String, Object?>{} as T;
  }
}

class _TestSpace extends ServerSpace {
  _TestSpace(this.fake, {Map<String, dynamic> features = const {'teamLeaderControl': true}})
    : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    capabilities = features;
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
  }

  final _TestApi fake;

  @override
  Api get api => fake;

  /// 測試中直接更新會話快照並通知監聽端。
  void setSessions(List<Session> next) {
    sessions = next;
    notifyListeners();
  }
}

class _FakeSocket implements TapSocket {
  final _incoming = StreamController<Object>.broadcast();
  var _closed = false;

  @override
  Stream<Object> get messages => _incoming.stream;

  void _emit(Map<String, Object?> data) {
    if (_closed || _incoming.isClosed) return;
    _incoming.add(jsonEncode(data));
  }

  @override
  void add(Object data) {
    if (_closed || data is! String) return;
    final msg = jsonDecode(data) as Map<String, dynamic>;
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

TeamSummary _summary({TeamWatchdogSummary? watchdog}) => TeamSummary.fromJson({
  'id': 'team_1',
  'projectId': 'p1',
  'name': '研发协作组',
  'status': 'active',
  'createdAt': 1000,
  'updatedAt': 2000,
  'lastSeq': 10,
  if (watchdog != null)
    'watchdog': {
      'enabled': true,
      'pendingLeaderNotices': watchdog.pendingLeaderNotices,
      'leaderBlockReason': watchdog.leaderBlockReason,
      'oldestPendingAt': watchdog.oldestPendingAt,
    },
  'members': [
    {
      'sessionId': 's_lead',
      'displayName': '统筹',
      'role': 'leader',
      'agent': 'claude',
      'status': 'running',
      'liveState': 'idle',
      'useWorktree': false,
      'sortOrder': 0,
    },
    {
      'sessionId': 's_fe',
      'displayName': '前端开发',
      'role': 'member',
      'agent': 'claude',
      'status': 'running',
      'liveState': 'waiting_approval',
      'useWorktree': true,
      'taskId': 't1',
      'sortOrder': 1,
    },
    {
      'sessionId': 's_be',
      'displayName': '后端开发',
      'role': 'member',
      'agent': 'codex',
      'status': 'running',
      'liveState': 'running',
      'useWorktree': true,
      'taskId': 't2',
      'sortOrder': 2,
    },
    {
      'sessionId': 's_qa',
      'displayName': '审查验证',
      'role': 'member',
      'agent': 'agy',
      'status': 'running',
      'liveState': 'running',
      'useWorktree': false,
      'sortOrder': 3,
    },
    {
      'sessionId': 's_ops',
      'displayName': '部署维护',
      'role': 'member',
      'agent': 'claude',
      'status': 'running',
      'liveState': 'running',
      'useWorktree': false,
      'sortOrder': 4,
    },
  ],
});

Session _sessionJson(
  String id, {
  String agent = 'claude',
  String status = 'running',
  String? cliState,
  int? cliSince,
  String? prompt,
  int? waitGraceSince,
  bool screenApprovals = false,
  Map<String, Object?>? approval,
  Map<String, Object?>? worktree,
}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': id,
  'agent': agent,
  'createdAt': 1000,
  'status': status,
  if (cliState != null)
    'cli': {
      'state': cliState,
      'since': cliSince ?? 0,
      'prompt': ?prompt,
      'waitGraceSince': ?waitGraceSince,
      if (screenApprovals) 'screenApprovals': true,
    },
  'approval': ?approval,
  'worktree': ?worktree,
});

void main() {
  tearDown(() {
    SessionStream.debugConnect = null;
    SessionRequests.instance.reset();
  });

  group('純函式：teamPendingItems、teamPendingCount 與 teamPendingParts', () {
    test('組成、排序、去重與狀態列數字完全一致', () {
      final now = testNow;
      final summary = _summary(
        watchdog: TeamWatchdogSummary(
          pendingLeaderNotices: 2,
          leaderBlockReason: 'offline',
          oldestPendingAt: now - 120000,
        ),
      );
      final tasks = {
        't1': TeamTask.fromJson({
          'id': 't1',
          'code': 'T01',
          'title': '修复登录页',
          'assigneeSessionId': 's_fe',
          'status': 'running',
          'createdAt': now - 600000,
          'updatedAt': now - 60000,
        }),
        't2': TeamTask.fromJson({
          'id': 't2',
          'code': 'T02',
          'title': '补充接口测试',
          'assigneeSessionId': 's_be',
          'status': 'running',
          'createdAt': now - 500000,
          'updatedAt': now - 50000,
        }),
        't3': TeamTask.fromJson({
          'id': 't3',
          'code': 'T03',
          'title': '归档旧脚本',
          'assigneeSessionId': 's_ops',
          'status': 'blocked',
          'createdAt': now - 400000,
          'updatedAt': now - 40000,
        }),
      };
      final events = [
        TeamEvent(
          seq: 1,
          teamId: 'team_1',
          kind: 'approval',
          sessionId: 's_fe',
          taskId: 't1',
          createdAt: now - 180000,
          payload: {'approvalId': 'ap_1', 'tool': 'Bash', 'summary': 'npm test', 'resolved': false},
        ),
        TeamEvent(
          seq: 2,
          teamId: 'team_1',
          kind: 'task_blocked',
          sessionId: 's_ops',
          taskId: 't3',
          createdAt: now - 90000,
          payload: {'text': '额度不足，已暂停', 'taskCode': 'T03'},
        ),
      ];
      final sessions = [
        // 統籌（畫面中那一席）即使 waiting 也不應由 teamMemberSessionWaitings 重複衍生。
        _sessionJson('s_lead', cliState: 'waiting', cliSince: now - 30000, prompt: 'trust'),
        // 前端開發已有團隊審批 ap_1，會話快照也有同 id 與 waiting，絕不能重複計數。
        _sessionJson(
          's_fe',
          cliState: 'waiting',
          cliSince: now - 180000,
          approval: {'id': 'ap_1', 'tool': 'Bash', 'summary': 'npm test'},
        ),
        // 後端開發停在啟動資料夾信任提示。
        _sessionJson('s_be', agent: 'codex', cliState: 'waiting', cliSince: now - 240000, prompt: 'trust'),
        // 審查驗證停在啟動版本更新選擇提示（choice）。
        _sessionJson('s_qa', agent: 'agy', cliState: 'waiting', cliSince: now - 60000, prompt: 'choice'),
        // 部署維護同時有一般終端等待（過了寬限期）。
        _sessionJson('s_ops', cliState: 'waiting', cliSince: now - 300000, screenApprovals: true),
      ];

      final items = teamPendingItems(
        summary: summary,
        events: events,
        tasks: tasks,
        sessions: sessions,
        watchdogEnabled: true,
        screenSessionId: 's_lead',
        nowMs: now,
      );
      final count = teamPendingCount(
        events,
        tasks,
        summary: summary,
        watchdogEnabled: true,
        sessions: sessions,
        screenSessionId: 's_lead',
        nowMs: now,
      );
      final parts = teamPendingParts(
        events,
        tasks,
        summary: summary,
        watchdogEnabled: true,
        sessions: sessions,
        screenSessionId: 's_lead',
        nowMs: now,
      );

      // 共 6 項：統籌無法接收通知(0) -> 審批 ap_1(1) -> 終端等待 s_ops(2, 5m) -> 信任資料夾 s_be(2, 4m) -> 啟動選擇 s_qa(2, 1m) -> 暫停任務 T03(3)。
      expect(items.length, 6);
      expect(count, items.length, reason: '狀態列 N 待处理必須與待處理清單長度完全一致');
      expect(items.map((e) => e.kind).toList(), [
        TeamPendingKind.leaderUnavailable,
        TeamPendingKind.approval,
        TeamPendingKind.terminalWaiting,
        TeamPendingKind.startupTrust,
        TeamPendingKind.startupChoice,
        TeamPendingKind.pausedTask,
      ]);
      expect(items[2].terminalOnly, isTrue);
      expect(items[3].terminalOnly, isFalse);
      expect(items[4].terminalOnly, isTrue);
      // 面板分項：t1(ap_1) + t2(s_be trust) 歸入 approvals；s_qa 與 s_ops 歸入 members；leader=1。
      expect(parts.approvals, {'t1': 1, 't2': 1});
      expect(parts.members, {'s_qa': 1, 's_ops': 1});
      expect(parts.leader, 1);
    });

    test('等待寬限期內不產生 terminalWaiting，寬限期過後才出現；hooks 與未入時間線審批可正確辨識', () {
      final now = testNow;
      final summary = _summary();
      final sessions = [
        // 寬限期內（1 秒前）：先不顯示終端等待。
        _sessionJson('s_ops', cliState: 'waiting', cliSince: now - 1000, waitGraceSince: now - 1000),
        // Codex 信任新的 hook。
        _sessionJson('s_be', agent: 'codex', cliState: 'waiting', cliSince: now - 120000, prompt: 'hooks'),
        // 僅在會話快照的審批。
        _sessionJson(
          's_qa',
          agent: 'claude',
          cliState: 'waiting',
          cliSince: now - 90000,
          approval: {'id': 'ap_snap', 'tool': 'Edit', 'summary': '更新 README.md', 'at': now - 90000},
        ),
      ];

      final inGrace = teamPendingItems(
        summary: summary,
        events: const [],
        tasks: const {},
        sessions: sessions,
        screenSessionId: 's_lead',
        nowMs: now,
      );
      expect(inGrace.map((e) => e.kind).toList(), [TeamPendingKind.sessionApproval, TeamPendingKind.startupHooks]);

      // 過了 3 秒寬限期：s_ops 的終端等待出現。
      final afterGrace = teamPendingItems(
        summary: summary,
        events: const [],
        tasks: const {},
        sessions: sessions,
        screenSessionId: 's_lead',
        nowMs: now + 4000,
      );
      expect(afterGrace.map((e) => e.kind).toList(), [
        TeamPendingKind.sessionApproval,
        TeamPendingKind.startupHooks,
        TeamPendingKind.terminalWaiting,
      ]);
    });

    test('teamPendingWaitText 依傳入現在時間格式化為簡體書面語', () {
      final now = testNow;
      expect(teamPendingWaitText(null, nowMs: now), '');
      expect(teamPendingWaitText(0, nowMs: now), '');
      expect(teamPendingWaitText(now - 20 * 1000, nowMs: now), '刚刚');
      expect(teamPendingWaitText(now - 5 * 60 * 1000, nowMs: now), '5 分钟');
      expect(teamPendingWaitText(now - 2 * 60 * 60 * 1000, nowMs: now), '2 小时');
      expect(teamPendingWaitText(now - 3 * 24 * 60 * 60 * 1000, nowMs: now), '3 天');
    });

    test('已處理審批不重複合成、答後寬限防閃動、無 waitGraceSince 採本機首見時間、審批 ID 統一與未載入不重算', () {
      final now = testNow;
      final summary = _summary();

      // 1. 時間線已標記 ap_1 為 resolved，即使會話快照仍帶著 ap_1 也不再合成 sessionApproval。
      final resolvedEvent = TeamEvent.fromJson({
        'seq': 1,
        'teamId': 'team_1',
        'kind': 'approval',
        'sessionId': 's_fe',
        'createdAt': now - 180000,
        'payload': {'approvalId': 'ap_1', 'tool': 'Bash', 'summary': 'npm test', 'resolved': true, 'decision': 'allow'},
      });
      final feWithStaleApproval = _sessionJson(
        's_fe',
        cliState: 'waiting',
        cliSince: now - 180000,
        approval: {'id': 'ap_1', 'tool': 'Bash', 'summary': 'npm test', 'at': now - 180000},
      );
      final afterResolved = teamMemberSessionWaitings(
        summary: summary,
        sessions: [feWithStaleApproval],
        events: [resolvedEvent],
        tasks: const {},
        screenSessionId: 's_lead',
        nowMs: now,
      );
      expect(afterResolved, isEmpty);

      // 2. 快照清掉後 CLI 仍停在同一 cli.since 的 waiting，在 answeredWaits 寬限內不閃出 terminalWaiting；
      //    若 cli.since 變更（新一次等待）則立刻恢復顯示。
      final feWaitingSame = _sessionJson('s_fe', cliState: 'waiting', cliSince: now - 180000);
      final beTrustSame = _sessionJson('s_be', cliState: 'waiting', cliSince: now - 120000, prompt: 'trust');
      final suppressed = teamMemberSessionWaitings(
        summary: summary,
        sessions: [feWaitingSame, beTrustSame],
        events: const [],
        tasks: const {},
        screenSessionId: 's_lead',
        nowMs: now,
        answeredWaits: {
          's_fe': AnsweredWait(since: now - 180000),
          's_be': AnsweredWait(since: now - 120000),
        },
      );
      expect(suppressed, isEmpty);

      final feWaitingNext = _sessionJson('s_fe', cliState: 'waiting', cliSince: now - 10000);
      final resumed = teamMemberSessionWaitings(
        summary: summary,
        sessions: [feWaitingNext],
        events: const [],
        tasks: const {},
        screenSessionId: 's_lead',
        nowMs: now,
        answeredWaits: {'s_fe': AnsweredWait(since: now - 180000)},
      );
      expect(resumed.map((e) => e.kind), [TeamPendingKind.terminalWaiting]);

      // 3. Claude Code / Codex 不帶 waitGraceSince 時，依本機首見時間套用 3 秒寬限。
      final noServerGrace = _sessionJson('s_ops', cliState: 'waiting', cliSince: now - 180000);
      expect(
        teamMemberSessionWaitings(
          summary: summary,
          sessions: [noServerGrace],
          events: const [],
          tasks: const {},
          screenSessionId: 's_lead',
          nowMs: now,
          localWaitFirstSeenMs: {'s_ops': now - 1500},
        ),
        isEmpty,
      );
      expect(
        teamMemberSessionWaitings(
          summary: summary,
          sessions: [noServerGrace],
          events: const [],
          tasks: const {},
          screenSessionId: 's_lead',
          nowMs: now,
          localWaitFirstSeenMs: {'s_ops': now - 3500},
        ).map((e) => e.kind),
        [TeamPendingKind.terminalWaiting],
      );

      // 4. sessionApproval 與時間線 approval 一律共用 `approval:<approvalId>`，且未載入時間線時 includeSessionApprovals=false 不重複計審批。
      final snapApproval = _sessionJson(
        's_qa',
        cliState: 'waiting',
        cliSince: now - 60000,
        approval: {'id': 'ap_same', 'tool': 'Edit', 'summary': '改 README', 'at': now - 60000},
      );
      final fromSnap = teamMemberSessionWaitings(
        summary: summary,
        sessions: [snapApproval],
        events: const [],
        tasks: const {},
        screenSessionId: 's_lead',
        nowMs: now,
      );
      expect(fromSnap.single.id, 'approval:ap_same');
      final skippedBeforeLoad = teamMemberSessionWaitings(
        summary: summary,
        sessions: [snapApproval, beTrustSame],
        events: const [],
        tasks: const {},
        screenSessionId: 's_lead',
        nowMs: now,
        includeSessionApprovals: false,
      );
      expect(skippedBeforeLoad.map((e) => e.kind), [TeamPendingKind.startupTrust]);

      // 5. 無任務暫停卡帶有已被看守涵蓋的 incidentId 時，teamPendingItems 與 teamPendingCount 數目一致。
      final pauseCovered = TeamEvent.fromJson({
        'seq': 10,
        'teamId': 'team_1',
        'kind': 'task_blocked',
        'sessionId': 's_be',
        'createdAt': now - 50000,
        'payload': {'incidentId': 'inc_1', 'text': '已暂停'},
      });
      final wdEvent = TeamEvent.fromJson({
        'seq': 11,
        'teamId': 'team_1',
        'kind': 'team_watchdog',
        'sessionId': 's_be',
        'createdAt': now - 40000,
        'payload': {
          'incidentId': 'inc_1',
          'change': 'opened',
          'attention': {'id': 'inc_1', 'kind': 'noProgress', 'since': now - 40000, 'reason': '无进展'},
        },
      });
      final items = teamPendingItems(
        summary: summary,
        events: [pauseCovered, wdEvent],
        tasks: const {},
        watchdogEnabled: true,
        screenSessionId: 's_lead',
        nowMs: now,
      );
      final count = teamPendingCount(
        [pauseCovered, wdEvent],
        const {},
        summary: summary,
        watchdogEnabled: true,
        screenSessionId: 's_lead',
        nowMs: now,
      );
      expect(items.length, 1);
      expect(count, items.length);
    });
  });

  testWidgets('置頂提醒 TeamPendingPinnedBar：列出待處理、點擊就地展開處理、全部處理完自動消失', (tester) async {
    final now = testNow;
    final trusted = <String>[];
    final opened = <String>[];
    final itemsNotifier = ValueNotifier<List<TeamPendingItem>>([
      TeamPendingItem(
        id: 'startup:s_be:trust',
        kind: TeamPendingKind.startupTrust,
        sessionId: 's_be',
        memberName: '后端开发',
        agent: 'codex',
        summary: '待确认信任文件夹',
        sinceMs: now - 4 * 60 * 1000,
        tone: TeamPendingTone.waiting,
      ),
      TeamPendingItem(
        id: 'startup:s_qa:choice',
        kind: TeamPendingKind.startupChoice,
        sessionId: 's_qa',
        memberName: '审查验证',
        agent: 'codex',
        summary: '启动选项待确认（需打开会话）',
        sinceMs: now - 2 * 60 * 1000,
        tone: TeamPendingTone.waiting,
        terminalOnly: true,
      ),
    ]);
    addTearDown(itemsNotifier.dispose);

    await tester.pumpWidget(
      wrap(
        Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: ValueListenableBuilder<List<TeamPendingItem>>(
              valueListenable: itemsNotifier,
              builder: (context, items, _) => TeamPendingPinnedBar(
                items: items,
                nowMs: now,
                cardBuilder: (context, item) => TeamMemberWaitingCard(
                  item: item,
                  workPath: item.kind == TeamPendingKind.startupTrust ? '/srv/web-app/.tap-code/worktrees/be' : null,
                  onTrust: item.kind == TeamPendingKind.startupTrust ? () => trusted.add(item.sessionId!) : null,
                  onOpenSession: () => opened.add(item.sessionId!),
                ),
                onLocate: (_) {},
              ),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('team-pending-pinned-bar')), findsOneWidget);
    expect(find.text('待处理 (2)'), findsOneWidget);
    expect(find.text('后端开发'), findsOneWidget);
    expect(find.text('待确认信任文件夹'), findsOneWidget);
    expect(find.text('4 分钟'), findsOneWidget);
    expect(find.text('审查验证'), findsOneWidget);

    // 點擊「后端开发」列：就地展開資料夾信任卡片，按「信任此文件夹」。
    await tester.tap(find.byKey(const ValueKey('team-pending-row:startup:s_be:trust')));
    await tester.pump();
    expect(find.byKey(const ValueKey('team-pending-expanded:startup:s_be:trust')), findsOneWidget);
    expect(find.text('/srv/web-app/.tap-code/worktrees/be'), findsOneWidget);
    await tester.tap(find.text('信任此文件夹'));
    await tester.pump();
    expect(trusted, ['s_be']);

    // 先收起當前展開卡回到清單，再點擊「审查验证」列：顯示不自動選擇說明與「打开成员会话」，不顯示信任按鈕。
    await tester.tap(find.bySemanticsLabel('收起当前待处理卡片').first);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('team-pending-row:startup:s_qa:choice')));
    await tester.pump();
    expect(find.textContaining('不会自动选择'), findsOneWidget);
    expect(find.text('信任此文件夹'), findsNothing);
    await tester.tap(find.text('打开成员会话'));
    await tester.pump();
    expect(opened, ['s_qa']);

    // 全部處理完：置頂提醒自動消失。
    itemsNotifier.value = const [];
    await tester.pump();
    expect(find.byKey(const ValueKey('team-pending-pinned-bar')), findsNothing);
  });

  testWidgets('統籌頁整合：成員審批、啟動信任與終端等待在「对话」底部與「团队动态」置頂同步顯示，處理後送至成員會話並自動消失', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final now = testNow;
    SessionStream.debugConnect = (url, token) async => _FakeSocket();

    final api = _TestApi();
    final space = _TestSpace(api);
    addTearDown(space.dispose);

    Map<String, Object?> makeTeamPayload({required bool approvalResolved}) => {
      'id': 'team_1',
      'projectId': 'p1',
      'name': '研发协作组',
      'status': 'active',
      'createdAt': now - 600000,
      'updatedAt': now - 10000,
      'lastSeq': 2,
      'members': [
        {
          'sessionId': 's_lead',
          'displayName': '统筹',
          'role': 'leader',
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
          'useWorktree': false,
          'sortOrder': 0,
        },
        {
          'sessionId': 's_fe',
          'displayName': '前端开发',
          'role': 'member',
          'agent': 'claude',
          'status': 'running',
          'liveState': approvalResolved ? 'idle' : 'waiting_approval',
          'useWorktree': false,
          'sortOrder': 1,
        },
        {
          'sessionId': 's_be',
          'displayName': '后端开发',
          'role': 'member',
          'agent': 'codex',
          'status': 'running',
          'liveState': 'running',
          'useWorktree': true,
          'sortOrder': 2,
        },
        {
          'sessionId': 's_qa',
          'displayName': '审查验证',
          'role': 'member',
          'agent': 'codex',
          'status': 'running',
          'liveState': 'running',
          'useWorktree': false,
          'sortOrder': 3,
        },
      ],
      'tasks': <Object?>[],
      'events': [
        {
          'seq': 1,
          'teamId': 'team_1',
          'kind': 'approval',
          'sessionId': 's_fe',
          'createdAt': now - 180000,
          'payload': {
            'approvalId': 'ap_fe_1',
            'tool': 'Bash',
            'summary': 'npm run build',
            'detail': 'npm run build',
            'detailKind': 'command',
            'resolved': approvalResolved,
            if (approvalResolved) 'decision': 'allow',
          },
        },
      ],
      'hasOlder': false,
      'hasMore': false,
    };

    api.teamPayload = makeTeamPayload(approvalResolved: false);
    final leadSession = _sessionJson('s_lead', cliState: 'idle', cliSince: now - 600000);
    final feSession = _sessionJson('s_fe', cliState: 'waiting', cliSince: now - 180000);
    final beTrustSession = _sessionJson(
      's_be',
      agent: 'codex',
      cliState: 'waiting',
      cliSince: now - 120000,
      prompt: 'trust',
      worktree: {
        'name': 'be',
        'path': '/srv/web-app/.tap-code/worktrees/be',
        'branch': 'tap/be',
        'base': 'main',
        'baseCommit': 'abc',
      },
    );
    final qaChoiceSession = _sessionJson(
      's_qa',
      agent: 'codex',
      cliState: 'waiting',
      cliSince: now - 60000,
      prompt: 'choice',
    );
    space.setSessions([leadSession, feSession, beTrustSession, qaChoiceSession]);

    final opened = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
        builder: (context, child) => UiScale(
          touch: false,
          child: ViewPrefs(
            data: const ViewPrefsData(uiSize: 14, chatSize: 15, enterSends: true, keybar: false, mascots: false),
            child: TapThemeScope(
              brightness: Brightness.light,
              child: DefaultTextStyle.merge(
                style: const TextStyle(fontFamily: testSans),
                child: child!,
              ),
            ),
          ),
        ),
        home: SessionScreen(
          session: leadSession,
          space: space,
          now: now,
          waiting: 0,
          visible: true,
          onMenu: () {},
          onMissing: (_) {},
          teamLead: TeamLeadSetup(teamId: 'team_1', onOpenSession: opened.add, onArchived: () {}, plugins: const []),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 狀態列「3 待处理」與三張底部卡片在「对话」分頁即可見，置頂提醒不在「对话」分頁。
    expect(find.text('3 待处理'), findsOneWidget);
    expect(find.byKey(const ValueKey('team-pending-pinned-bar')), findsNothing);
    expect(find.text('允许'), findsOneWidget);
    expect(find.text('信任此文件夹'), findsOneWidget);
    expect(find.textContaining('不会自动选择'), findsOneWidget);

    // 切到「团队动态」分頁：頂部出現置頂提醒「待处理 (3)」。
    await tester.tap(find.byKey(const ValueKey('leader-tab:team')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byKey(const ValueKey('team-pending-pinned-bar')), findsOneWidget);
    expect(find.text('待处理 (3)'), findsOneWidget);

    // 在置頂提醒中點擊「后端开发」就地展開並按「信任此文件夹」：送出 POST /sessions/s_be/trust。
    await tester.tap(find.byKey(const ValueKey('team-pending-row:startup:s_be:trust')));
    await tester.pump();
    final expandedBe = find.byKey(const ValueKey('team-pending-expanded:startup:s_be:trust'));
    expect(expandedBe, findsOneWidget);
    await tester.tap(find.descendant(of: expandedBe, matching: find.text('信任此文件夹')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final trustPost = api.posts.firstWhere((req) => req.$1 == '/sessions/s_be/trust');
    expect(
      trustPost.$2,
      isA<Map<String, Object?>>()
          .having((m) => m['page'], 'page', isA<String>().having((s) => s.isNotEmpty, '非空', isTrue))
          .having((m) => m['ownerKey'], 'ownerKey', isA<String>().having((s) => s.isNotEmpty, '非空', isTrue)),
    );

    // 點擊「审查验证」（choice）並按「打开成员会话」：跳轉到成員 s_qa 會話。
    await tester.tap(find.byKey(const ValueKey('team-pending-row:startup:s_qa:choice')));
    await tester.pump();
    final expandedQa = find.byKey(const ValueKey('team-pending-expanded:startup:s_qa:choice'));
    await tester.tap(find.descendant(of: expandedQa, matching: find.text('打开成员会话')));
    await tester.pump();
    expect(opened, ['s_qa']);

    // 先收起展開卡回到清單，再處理成員 A 審批，並直接斷言送出 /approvals/ap_fe_1。
    await tester.tap(find.bySemanticsLabel('收起当前待处理卡片').first);
    await tester.pump();
    api.teamPayload = makeTeamPayload(approvalResolved: true);
    await tester.tap(find.byKey(const ValueKey('team-pending-row:approval:ap_fe_1')));
    await tester.pump();
    final expandedFe = find.byKey(const ValueKey('team-pending-expanded:approval:ap_fe_1'));
    await tester.tap(find.descendant(of: expandedFe, matching: find.text('允许')));
    await tester.pump();
    expect(api.posts.any((req) => req.$1 == '/sessions/s_fe/approvals/ap_fe_1'), isTrue);
    space.setSessions([
      leadSession,
      _sessionJson('s_fe', cliState: 'idle', cliSince: now),
      _sessionJson('s_be', agent: 'codex', cliState: 'idle', cliSince: now),
      _sessionJson('s_qa', agent: 'codex', cliState: 'idle', cliSince: now),
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 全部處理完成後，置頂提醒自動消失，狀態列不再顯示待處理數字。
    expect(find.byKey(const ValueKey('team-pending-pinned-bar')), findsNothing);
    expect(find.text('3 待处理'), findsNothing);
    expect(find.text('1 待处理'), findsNothing);
    expect(find.text('信任此文件夹'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('手機螢幕鍵盤打開時置頂提醒不溢出，展開卡可輸入拒絕理由；信任卡具完整說明且終端項列尾寫「查看」', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final now = testNow;
    SessionStream.debugConnect = (url, token) async => _FakeSocket();
    final api = _TestApi();
    final space = _TestSpace(api);
    addTearDown(space.dispose);

    api.teamPayload = {
      'id': 'team_1',
      'projectId': 'p1',
      'name': '键盘验证组',
      'status': 'active',
      'createdAt': now - 600000,
      'updatedAt': now - 10000,
      'lastSeq': 1,
      'members': [
        {
          'sessionId': 's_lead',
          'displayName': '统筹',
          'role': 'leader',
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
          'useWorktree': false,
          'sortOrder': 0,
        },
        {
          'sessionId': 's_fe',
          'displayName': '前端开发',
          'role': 'member',
          'agent': 'claude',
          'status': 'running',
          'liveState': 'waiting_approval',
          'useWorktree': false,
          'sortOrder': 1,
        },
        {
          'sessionId': 's_be',
          'displayName': '后端开发',
          'role': 'member',
          'agent': 'codex',
          'status': 'running',
          'liveState': 'running',
          'useWorktree': false,
          'sortOrder': 2,
        },
        {
          'sessionId': 's_qa',
          'displayName': '审查验证',
          'role': 'member',
          'agent': 'codex',
          'status': 'running',
          'liveState': 'running',
          'useWorktree': false,
          'sortOrder': 3,
        },
      ],
      'tasks': <Object?>[],
      'events': [
        {
          'seq': 1,
          'teamId': 'team_1',
          'kind': 'approval',
          'sessionId': 's_fe',
          'createdAt': now - 180000,
          'payload': {
            'approvalId': 'ap_kb',
            'tool': 'Bash',
            'summary': 'npm run build',
            'detail': 'npm run build',
            'detailKind': 'command',
            'resolved': false,
          },
        },
      ],
      'hasOlder': false,
      'hasMore': false,
    };

    final leadSession = _sessionJson('s_lead', cliState: 'idle', cliSince: now - 600000);
    space.setSessions([
      leadSession,
      _sessionJson('s_fe', cliState: 'waiting', cliSince: now - 180000),
      _sessionJson('s_be', agent: 'codex', cliState: 'waiting', cliSince: now - 120000, prompt: 'trust'),
      _sessionJson('s_qa', agent: 'codex', cliState: 'waiting', cliSince: now - 60000, prompt: 'choice'),
    ]);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
        builder: (context, child) => UiScale(
          touch: true,
          child: ViewPrefs(
            data: const ViewPrefsData(uiSize: 14, chatSize: 15, enterSends: true, keybar: false, mascots: false),
            child: TapThemeScope(
              brightness: Brightness.light,
              child: DefaultTextStyle.merge(
                style: const TextStyle(fontFamily: testSans),
                child: child!,
              ),
            ),
          ),
        ),
        home: SessionScreen(
          session: leadSession,
          space: space,
          now: now,
          waiting: 0,
          visible: true,
          onMenu: () {},
          onMissing: (_) {},
          teamLead: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 切到「团队动态」分頁：只能開會話的 choice 項列尾寫「查看」，可就地處理的審批與信任寫「处理」。
    await tester.tap(find.byKey(const ValueKey('leader-tab:team')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byKey(const ValueKey('leader-pinned-pending-slot')), findsOneWidget);
    final qaRow = find.byKey(const ValueKey('team-pending-row:startup:s_qa:choice'));
    expect(find.descendant(of: qaRow, matching: find.text('查看')), findsOneWidget);

    // 檢查資料夾信任卡包含會話頁同等說明（「如不信任，请在终端里选择退出，会话将结束」），隨後收起卡片回到清單。
    await tester.tap(find.byKey(const ValueKey('team-pending-row:startup:s_be:trust')));
    await tester.pump();
    final expandedBe = find.byKey(const ValueKey('team-pending-expanded:startup:s_be:trust'));
    expect(find.descendant(of: expandedBe, matching: find.textContaining('如不信任，请在终端里选择退出，会话将结束')), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('收起当前待处理卡片').first);
    await tester.pump();

    // 尚未展開卡片時模擬 iPhone 螢幕鍵盤彈起（320px）：置頂提醒自動收合成單行，不溢出且不佔多列空間。
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pump();
    expect(find.byKey(const ValueKey('team-pending-row:approval:ap_kb')), findsNothing);
    expect(tester.takeException(), isNull);
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pump();

    // 展開審批卡、點「拒绝并说明…」並模擬 iPhone 螢幕鍵盤彈起（320px）：不發生 RenderFlex 溢出，輸入框可打字。
    await tester.tap(find.byKey(const ValueKey('team-pending-row:approval:ap_kb')));
    await tester.pump();
    final expandedAp = find.byKey(const ValueKey('team-pending-expanded:approval:ap_kb'));
    expect(expandedAp, findsOneWidget);
    await tester.tap(find.descendant(of: expandedAp, matching: find.text('拒绝并说明…')));
    await tester.pump();

    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
    final denyField = find.descendant(of: expandedAp, matching: find.byType(EditableText));
    expect(denyField, findsOneWidget);
    await tester.enterText(denyField, '先补充单元测试');
    await tester.pump();
    expect(find.text('先补充单元测试'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 關閉鍵盤、收起審批卡並檢查 hook 信任卡的規則說明。
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('收起当前待处理卡片').first);
    await tester.pump();
    space.setSessions([
      leadSession,
      _sessionJson('s_fe', cliState: 'waiting', cliSince: now - 180000),
      _sessionJson('s_be', agent: 'codex', cliState: 'waiting', cliSince: now - 120000, prompt: 'hooks'),
      _sessionJson('s_qa', agent: 'codex', cliState: 'waiting', cliSince: now - 60000, prompt: 'choice'),
    ]);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('team-pending-row:startup:s_be:hooks')));
    await tester.pump();
    final expandedHooks = find.byKey(const ValueKey('team-pending-expanded:startup:s_be:hooks'));
    expect(find.descendant(of: expandedHooks, matching: find.textContaining('在此期间发送的消息将加入队列')), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('同審批由 sessionApproval 轉為時間線 approval 且外層橫幅切換時，置頂展開狀態與已輸入文字不遺失', (tester) async {
    final now = testNow;
    final event = syntheticApprovalEvent(
      teamId: 'team_1',
      sessionId: 's_fe',
      approval: Approval.fromJson(const {'id': 'ap_keep', 'tool': 'Bash', 'summary': 'git status'}),
      createdAt: now - 60000,
    );
    final itemsNotifier = ValueNotifier<List<TeamPendingItem>>([
      TeamPendingItem(
        id: 'approval:ap_keep',
        kind: TeamPendingKind.sessionApproval,
        sessionId: 's_fe',
        memberName: '前端开发',
        agent: 'claude',
        summary: '等待批准 · Bash',
        sinceMs: now - 60000,
        tone: TeamPendingTone.waiting,
        event: event,
      ),
    ]);
    final showBanner = ValueNotifier<bool>(false);
    addTearDown(itemsNotifier.dispose);
    addTearDown(showBanner.dispose);

    await tester.pumpWidget(
      wrap(
        ValueListenableBuilder<bool>(
          valueListenable: showBanner,
          builder: (_, hasBanner, _) => ValueListenableBuilder<List<TeamPendingItem>>(
            valueListenable: itemsNotifier,
            builder: (_, items, _) => Column(
              children: [
                if (hasBanner) const SizedBox(key: ValueKey('leader-banner-slot'), height: 24),
                Padding(
                  key: const ValueKey('leader-pinned-pending-slot'),
                  padding: const EdgeInsets.all(8),
                  child: TeamPendingPinnedBar(
                    key: const ValueKey('team-pending-pinned:team_1'),
                    items: items,
                    nowMs: now,
                    cardBuilder: (_, item) => TeamApprovalCard(
                      event: item.event!,
                      agent: 'claude',
                      approving: null,
                      onDecide: (decision, {message, answers, option, persist = false}) {},
                      onOpenSession: () {},
                    ),
                    onLocate: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('team-pending-row:approval:ap_keep')));
    await tester.pump();
    await tester.tap(find.text('拒绝并说明…'));
    await tester.pump();
    final input = find.byType(EditableText);
    await tester.enterText(input, '保留草稿不丢失');
    await tester.pump();

    // 同時發生：1) 審批由 sessionApproval 升級為時間線 approval；2) 上方統籌橫幅出現。
    itemsNotifier.value = [
      TeamPendingItem(
        id: 'approval:ap_keep',
        kind: TeamPendingKind.approval,
        sessionId: 's_fe',
        memberName: '前端开发',
        agent: 'claude',
        summary: '等待批准 · Bash',
        sinceMs: now - 60000,
        tone: TeamPendingTone.waiting,
        event: event,
      ),
    ];
    showBanner.value = true;
    await tester.pump();

    expect(find.byKey(const ValueKey('team-pending-expanded:approval:ap_keep')), findsOneWidget);
    expect(find.text('保留草稿不丢失'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('電腦矮視口 1280×720 展開高審批卡時隱藏其餘條目，「允许」「拒绝」免捲動直接可見並可送出', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final now = testNow;
    SessionStream.debugConnect = (url, token) async => _FakeSocket();
    final api = _TestApi();
    final space = _TestSpace(api);
    addTearDown(space.dispose);

    final longCommand = [
      'git diff --stat',
      'cargo test --workspace -- --nocapture',
      'flutter analyze --no-pub',
      'flutter test test/team_member_pending_test.dart',
      'npm run build && npm test',
    ].join('\n');

    api.teamPayload = {
      'id': 'team_1',
      'projectId': 'p1',
      'name': '矮视口校验组',
      'status': 'active',
      'createdAt': now - 600000,
      'updatedAt': now - 10000,
      'lastSeq': 1,
      'members': [
        {
          'sessionId': 's_lead',
          'displayName': '统筹',
          'role': 'leader',
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
          'useWorktree': false,
          'sortOrder': 0,
        },
        {
          'sessionId': 's_fe',
          'displayName': '前端开发',
          'role': 'member',
          'agent': 'claude',
          'status': 'running',
          'liveState': 'waiting_approval',
          'useWorktree': false,
          'sortOrder': 1,
        },
        {
          'sessionId': 's_be',
          'displayName': '后端开发',
          'role': 'member',
          'agent': 'codex',
          'status': 'running',
          'liveState': 'running',
          'useWorktree': false,
          'sortOrder': 2,
        },
        {
          'sessionId': 's_qa',
          'displayName': '审查验证',
          'role': 'member',
          'agent': 'codex',
          'status': 'running',
          'liveState': 'running',
          'useWorktree': false,
          'sortOrder': 3,
        },
      ],
      'tasks': <Object?>[],
      'events': [
        {
          'seq': 1,
          'teamId': 'team_1',
          'kind': 'approval',
          'sessionId': 's_fe',
          'createdAt': now - 180000,
          'payload': {
            'approvalId': 'ap_tall',
            'tool': 'Bash',
            'summary': '执行多行构建与测试命令',
            'detail': longCommand,
            'detailKind': 'command',
            'resolved': false,
          },
        },
      ],
      'hasOlder': false,
      'hasMore': false,
    };

    final leadSession = _sessionJson('s_lead', cliState: 'idle', cliSince: now - 600000);
    space.setSessions([
      leadSession,
      _sessionJson('s_fe', cliState: 'waiting', cliSince: now - 180000),
      _sessionJson('s_be', agent: 'codex', cliState: 'waiting', cliSince: now - 120000, prompt: 'trust'),
      _sessionJson('s_qa', agent: 'codex', cliState: 'waiting', cliSince: now - 60000, prompt: 'choice'),
    ]);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
        builder: (context, child) => UiScale(
          touch: false,
          child: ViewPrefs(
            data: const ViewPrefsData(uiSize: 14, chatSize: 15, enterSends: true, keybar: false, mascots: false),
            child: TapThemeScope(
              brightness: Brightness.light,
              child: DefaultTextStyle.merge(
                style: const TextStyle(fontFamily: testSans),
                child: child!,
              ),
            ),
          ),
        ),
        home: SessionScreen(
          session: leadSession,
          space: space,
          now: now,
          waiting: 0,
          visible: true,
          onMenu: () {},
          onMissing: (_) {},
          teamLead: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.byKey(const ValueKey('leader-tab:team')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    await tester.tap(find.byKey(const ValueKey('team-pending-row:approval:ap_tall')));
    await tester.pump();

    // 展開後其餘清單列隱藏，「允许」「拒绝」位於置頂提醒可視範圍內且無須捲動即可點擊送出。
    expect(find.byKey(const ValueKey('team-pending-row:startup:s_be:trust')), findsNothing);
    final pinnedBox = tester.getRect(find.byKey(const ValueKey('team-pending-pinned-bar')));
    final expanded = find.byKey(const ValueKey('team-pending-expanded:approval:ap_tall'));
    final allowBtn = find.descendant(of: expanded, matching: find.text('允许'));
    final denyBtn = find.descendant(of: expanded, matching: find.text('拒绝'));
    expect(allowBtn, findsOneWidget);
    expect(denyBtn, findsOneWidget);
    expect(tester.getRect(allowBtn).bottom, lessThanOrEqualTo(pinnedBox.bottom));
    expect(tester.getRect(denyBtn).bottom, lessThanOrEqualTo(pinnedBox.bottom));

    await tester.tap(allowBtn);
    await tester.pump();
    expect(api.posts.any((req) => req.$1 == '/sessions/s_fe/approvals/ap_tall'), isTrue);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('手機兩條統籌橫幅（休假＋看守）＋鍵盤 320px＋置頂展開卡不溢出，鍵盤下點收起標題會失焦收起鍵盤', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final now = testNow;
    SessionStream.debugConnect = (url, token) async => _FakeSocket();
    final api = _TestApi();
    final space = _TestSpace(api);
    space.capabilities = const {'teamLeaderControl': true, 'teamWatchdog': true, 'teamLeaderLeave': true};
    addTearDown(space.dispose);

    api.teamPayload = {
      'id': 'team_1',
      'projectId': 'p1',
      'name': '双横幅键盘校验组',
      'status': 'active',
      'watchdogProfile': 'standard',
      'watchdog': {'pendingLeaderNotices': 3, 'oldestPendingAt': now - 180000, 'leaderBlockReason': 'offline'},
      'leaderVacation': {
        'id': 'lv_1',
        'phase': 'active',
        'startedAt': now - 600000,
        'until': now + 3600000,
        'revision': 1,
        'handoffRevision': 1,
        'actingLeaderName': '代理统筹',
      },
      'createdAt': now - 900000,
      'updatedAt': now - 10000,
      'lastSeq': 1,
      'members': [
        {
          'sessionId': 's_lead',
          'displayName': '统筹',
          'role': 'leader',
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
          'useWorktree': false,
          'sortOrder': 0,
        },
        {
          'sessionId': 's_fe',
          'displayName': '前端开发',
          'role': 'member',
          'agent': 'claude',
          'status': 'running',
          'liveState': 'waiting_approval',
          'useWorktree': false,
          'sortOrder': 1,
        },
        {
          'sessionId': 's_be',
          'displayName': '后端开发',
          'role': 'member',
          'agent': 'codex',
          'status': 'running',
          'liveState': 'running',
          'useWorktree': false,
          'sortOrder': 2,
        },
      ],
      'tasks': <Object?>[],
      'events': [
        {
          'seq': 1,
          'teamId': 'team_1',
          'kind': 'approval',
          'sessionId': 's_fe',
          'createdAt': now - 180000,
          'payload': {
            'approvalId': 'ap_two_banners',
            'tool': 'Bash',
            'summary': 'npm run build',
            'detail': 'npm run build',
            'detailKind': 'command',
            'resolved': false,
          },
        },
      ],
      'hasOlder': false,
      'hasMore': false,
    };

    final leadSession = _sessionJson('s_lead', cliState: 'idle', cliSince: now - 600000);
    space.setSessions([
      leadSession,
      _sessionJson('s_fe', cliState: 'waiting', cliSince: now - 180000),
      _sessionJson('s_be', agent: 'codex', cliState: 'waiting', cliSince: now - 120000, prompt: 'trust'),
    ]);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
        builder: (context, child) => UiScale(
          touch: true,
          child: ViewPrefs(
            data: const ViewPrefsData(uiSize: 14, chatSize: 15, enterSends: true, keybar: false, mascots: false),
            child: TapThemeScope(
              brightness: Brightness.light,
              child: DefaultTextStyle.merge(
                style: const TextStyle(fontFamily: testSans),
                child: child!,
              ),
            ),
          ),
        ),
        home: SessionScreen(
          session: leadSession,
          space: space,
          now: now,
          waiting: 0,
          visible: true,
          onMenu: () {},
          onMissing: (_) {},
          teamLead: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}, plugins: const []),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.byKey(const ValueKey('leader-tab:team')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // 確認雙橫幅外層存在，且置頂提醒在下方獨立 body-slot 中（高度依實際剩餘空間分配）。
    expect(find.byKey(const ValueKey('leader-banner-slot')), findsOneWidget);
    expect(find.byKey(const ValueKey('leader-body-slot')), findsOneWidget);
    expect(find.byKey(const ValueKey('leader-pinned-pending-slot')), findsOneWidget);

    // 鍵盤打開且未展開卡片時：置頂提醒收起並提示點擊收起鍵盤，點標題會把目前焦點失焦。
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pump();
    expect(tester.takeException(), isNull);
    final kbHeader = find.bySemanticsLabel(RegExp('^收起键盘并展开'));
    expect(kbHeader, findsWidgets);
    await tester.tap(kbHeader.first);
    await tester.pump();
    expect(tester.takeException(), isNull);

    // 收回鍵盤、展開審批卡、再彈起 320px 鍵盤（同時上方有雙橫幅）：不得出現任何 RenderFlex 溢出。
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('team-pending-row:approval:ap_two_banners')));
    await tester.pump();
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
  });

  test('TeamController.trustMemberStartup 在請求進行中 dispose 不建立殘留計時器或拋錯', () async {
    final api = _TestApi();
    final gate = Completer<void>();
    api.hold = gate;
    final space = _TestSpace(api);
    addTearDown(space.dispose);
    final controller = TeamController(space: space, teamId: 'team_1');

    final future = controller.trustMemberStartup('s_be', 'trust');
    controller.dispose();
    gate.complete();
    final ok = await future;
    expect(ok, isTrue);
    expect(controller.answeredMemberWaits, isEmpty);
  });

  test('TeamController.trustMemberStartup 依 control 帶上統籌頁輸入權憑證', () async {
    final api = _TestApi();
    final space = _TestSpace(api);
    addTearDown(space.dispose);
    final controller = TeamController(space: space, teamId: 'team_1');
    addTearDown(controller.dispose);

    await controller.trustMemberStartup('s_be', 'trust', control: (page: 'lead-page-1', ownerKey: 'lead-owner-1'));
    await controller.trustMemberStartup('s_fe', 'hooks', control: (page: 'lead-page-2', ownerKey: 'lead-owner-2'));
    await controller.trustMemberStartup('s_qa', 'trust');

    expect(api.posts.length, 3);
    expect(api.posts[0].$1, '/sessions/s_be/trust');
    expect(api.posts[0].$2, {'page': 'lead-page-1', 'ownerKey': 'lead-owner-1'});
    expect(api.posts[1].$1, '/sessions/s_fe/trust-hooks');
    expect(api.posts[1].$2, {'page': 'lead-page-2', 'ownerKey': 'lead-owner-2'});
    expect(api.posts[2].$1, '/sessions/s_qa/trust');
    expect(api.posts[2].$2, isNull);
  });

  testWidgets('TeamOps.trustMemberStartup 帶入統籌串流的 page 與 ownerKey；無 controlContext 時不開放直接信任', (tester) async {
    final api = _TestApi();
    final space = _TestSpace(api);
    addTearDown(space.dispose);
    final controller = TeamController(space: space, teamId: 'team_1');
    addTearDown(controller.dispose);

    late BuildContext captured;
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) {
            captured = context;
            return const SizedBox.shrink();
          },
        ),
        Brightness.dark,
      ),
    );

    final withControl = TeamOps(
      controller: controller,
      space: space,
      contextOf: () => captured,
      onOpenSession: (_) {},
      onArchived: () {},
      controlContext: () => (page: 'leader-page-xyz', ownerKey: 'leader-owner-xyz'),
    );
    expect(withControl.canAnswerScreen, isTrue);
    await withControl.trustMemberStartup('s_be', 'trust');
    await withControl.trustMemberStartup('s_fe', 'hooks');
    expect(api.posts.length, 2);
    expect(api.posts[0].$1, '/sessions/s_be/trust');
    expect(api.posts[0].$2, {'page': 'leader-page-xyz', 'ownerKey': 'leader-owner-xyz'});
    expect(api.posts[1].$1, '/sessions/s_fe/trust-hooks');
    expect(api.posts[1].$2, {'page': 'leader-page-xyz', 'ownerKey': 'leader-owner-xyz'});

    final withoutControl = TeamOps(
      controller: controller,
      space: space,
      contextOf: () => captured,
      onOpenSession: (_) {},
      onArchived: () {},
    );
    expect(withoutControl.canAnswerScreen, isFalse);

    // 清理測試後端背景計時器避免遺留 pending timers。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });
}
