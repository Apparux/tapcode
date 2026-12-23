// 團隊流程分頁的元件與狀態控制器測試：
// 涵蓋真接口擷取的 prototype.json 與 stress.json（20 需求 / 200 任務）、執行中／排隊／提問卡協議樣例、
// 頁首收斂、空階段收窄與手機實質階段、單一外框泳道表與琥珀色規則、展開並行分支與下一步、
// 生命週期清理、推送不遺失、怪異輸入容錯、凍結與自動解除、篩選外跳轉與讀取失敗保留快照。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Brightness, MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart' show Api, ApiError;
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/logic/team.dart' show TeamAttention;
import 'package:tap_code/logic/team_flow.dart' show FlowWait;
import 'package:tap_code/logic/team_pending.dart' show TeamPendingItem, TeamPendingKind, TeamPendingTone;
import 'package:tap_code/logic/team_session.dart' show LeaderTab;
import 'package:tap_code/pages/team/team_dashboard.dart' show TeamDashboardView;
import 'package:tap_code/pages/team/team_flow.dart';
import 'package:tap_code/pages/team/team_lead.dart';
import 'package:tap_code/pages/team/team_lead_tabs.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/team_dashboard.dart' show TeamDashboardController;
import 'package:tap_code/state/team_flow.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/builtin_themes.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;
import 'team_dashboard_fixture.dart' show sampleDashboardJson;

Map<String, dynamic> _loadFixture(String name) =>
    jsonDecode(File('test/fixtures/flow/$name').readAsStringSync()) as Map<String, dynamic>;

Map<String, dynamic> _emptyTeamJson() => {
  'schema': 1,
  'teamId': 'team-empty',
  'revision': 100,
  'lastSeq': 0,
  'asOf': 1797483600000,
  'digest': 'sha256:empty',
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
    'openRequirements': 0,
    'executingMembers': 0,
    'queuedMembers': 0,
    'userPending': {'items': 0, 'targets': 0, 'unknownTargets': 0},
    'failures': 0,
    'attentionRequirements': 0,
    'unownedTasks': 0,
  },
  'members': [
    {
      'memberId': 'sess-lead',
      'name': '统筹',
      'agent': 'claude',
      'role': 'leader',
      'state': 'idle',
      'liveState': 'idle',
      'cli': 'idle',
      'executing': [],
      'queued': [],
      'assigned': [],
    },
  ],
  'requirements': [],
  'ended': {'count': 0, 'limit': 20, 'requirements': []},
  'unowned': {'count': 0, 'nodes': []},
  'dependencies': [],
  'waits': [],
  'deliveries': [],
};

Map<String, dynamic> _activeProtocolJson({int revision = 500, bool r1First = true}) => {
  'schema': 1,
  'teamId': 'team-active',
  'revision': revision,
  'lastSeq': revision,
  'asOf': 1797472800000 + revision,
  'digest': 'sha256:active-$revision-$r1First',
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
    'openRequirements': 3,
    'executingMembers': 2,
    'queuedMembers': 1,
    'userPending': {'items': 2, 'targets': 1, 'unknownTargets': 1},
    'failures': 1,
    'attentionRequirements': 2,
    'unownedTasks': 0,
  },
  'members': [
    {
      'memberId': 'sess-lin',
      'name': '小林',
      'agent': 'codex',
      'role': 'member',
      'state': 'executing',
      'liveState': 'running',
      'cli': 'busy',
      'executing': ['task:T1', 'task:T2'],
      'queued': [],
      'assigned': [],
    },
    {
      'memberId': 'sess-ze',
      'name': '阿泽',
      'agent': 'claude',
      'role': 'member',
      'state': 'executing',
      'liveState': 'running',
      'cli': 'busy',
      'executing': ['task:T3'],
      'queued': [],
      'assigned': [],
    },
    {
      'memberId': 'sess-ning',
      'name': '阿宁',
      'agent': 'agy',
      'role': 'member',
      'state': 'standby',
      'liveState': 'standby',
      'cli': 'stopped',
      'executing': [],
      'queued': ['task:T4'],
      'assigned': [],
    },
  ],
  'requirements': [
    {
      'id': 'R1',
      'title': 'Windows 端支持',
      'status': 'open',
      'attention': r1First ? 'userPending' : 'running',
      'rank': [r1First ? 0 : 3, 1, 'R1'],
      'stages': {
        'plan': {'state': 'notRecorded', 'nodes': []},
        'develop': {'state': 'notRecorded', 'nodes': []},
        'review': {'state': 'partial', 'passed': 1, 'rework': 0, 'notReviewed': 1, 'nodes': []},
        'verify': {'state': 'notStarted', 'failed': 0, 'nodes': []},
        'deliver': {'state': 'notStarted', 'nodes': []},
        'other': {
          'state': 'running',
          'nodes': ['task:T1'],
        },
      },
      'batches': [
        {'id': 'B1', 'title': '基础支持', 'status': 'running', 'current': true, 'home': true},
      ],
      'counts': {'tasks': 2, 'open': 2, 'done': 0, 'cancelled': 0, 'reworks': 0},
      'nodes': [
        {
          'id': 'task:T1',
          'kind': 'task',
          'taskCode': 'T1',
          'title': '内核适配',
          'requirementId': 'R1',
          'batchId': 'B1',
          'stage': 'other',
          'stageSource': 'notRecorded',
          'state': 'running',
          'owner': {'memberId': 'sess-lin', 'name': '小林', 'agent': 'codex'},
          'round': 1,
          'waitIds': ['approval:ap-1'],
        },
      ],
      'waitIds': ['approval:ap-1'],
    },
    {
      'id': 'R4',
      'title': '团队面板优化',
      'status': 'open',
      'attention': 'failed',
      'rank': [1, 4, 'R4'],
      'stages': {
        'plan': {'state': 'notRecorded', 'nodes': []},
        'develop': {'state': 'notRecorded', 'nodes': []},
        'review': {'state': 'done', 'passed': 1, 'rework': 0, 'notReviewed': 0, 'nodes': []},
        'verify': {
          'state': 'failed',
          'failed': 2,
          'nodes': ['verify:B4:vj-1'],
        },
        'deliver': {'state': 'notStarted', 'nodes': []},
        'other': {
          'state': 'running',
          'nodes': ['task:T3'],
        },
      },
      'batches': [
        {'id': 'B4', 'title': '面板整合', 'status': 'integrating', 'current': true, 'home': true},
      ],
      'counts': {'tasks': 1, 'open': 1, 'done': 0, 'cancelled': 0, 'reworks': 0},
      'nodes': [
        {
          'id': 'task:T3',
          'kind': 'task',
          'taskCode': 'T3',
          'title': '图表渲染',
          'requirementId': 'R4',
          'batchId': 'B4',
          'stage': 'other',
          'stageSource': 'notRecorded',
          'state': 'running',
          'owner': {'memberId': 'sess-ze', 'name': '阿泽', 'agent': 'claude'},
          'round': 1,
        },
      ],
      'waitIds': [],
    },
    {
      'id': 'R3',
      'title': '会话断线恢复',
      'status': 'open',
      'attention': 'queued',
      'rank': [4, 3, 'R3'],
      'stages': {
        'plan': {'state': 'notRecorded', 'nodes': []},
        'develop': {'state': 'notRecorded', 'nodes': []},
        'review': {'state': 'notRecorded', 'nodes': []},
        'verify': {'state': 'notRecorded', 'nodes': []},
        'deliver': {'state': 'notRecorded', 'nodes': []},
        'other': {
          'state': 'queued',
          'nodes': ['task:T4'],
        },
      },
      'counts': {'tasks': 1, 'open': 1, 'done': 0, 'cancelled': 0, 'reworks': 0},
      'nodes': [
        {
          'id': 'task:T4',
          'kind': 'task',
          'taskCode': 'T4',
          'title': '重连状态机',
          'requirementId': 'R3',
          'stage': 'other',
          'stageSource': 'notRecorded',
          'state': 'queued',
          'stateReason': 'waitingResource',
          'owner': {'memberId': 'sess-ning', 'name': '阿宁', 'agent': 'agy'},
          'round': 1,
        },
      ],
      'waitIds': [],
    },
  ],
  'ended': {'count': 0, 'limit': 20, 'requirements': []},
  'unowned': {'count': 0, 'nodes': []},
  'dependencies': [],
  'waits': [
    {
      'id': 'approval:q-1',
      'kind': 'question',
      'source': {'sessionId': 'sess-lead', 'role': 'leader', 'approvalId': 'q-1', 'seq': 90},
      'reason': '需要支持 Windows 10 吗？',
      'tool': 'AskUserQuestion',
      'since': 1797470000000,
      'userPending': true,
      'options': [
        {'label': 'Windows 10 和 11', 'description': null},
      ],
      'targets': [
        {'requirementId': null, 'nodeId': null, 'impact': 'unknown'},
      ],
      'targetsKnown': false,
      'related': [],
      'action': {'kind': 'locate', 'sessionId': 'sess-lead', 'seq': 90},
      'state': 'open',
    },
    {
      'id': 'approval:ap-1',
      'kind': 'approval',
      'source': {'sessionId': 'sess-lin', 'role': 'member', 'approvalId': 'ap-1', 'nodeId': 'task:T1', 'seq': 95},
      'reason': '允许运行测试？',
      'tool': 'Bash',
      'since': 1797471500000,
      'userPending': true,
      'options': [],
      'targets': [
        {'requirementId': 'R1', 'nodeId': 'task:T1', 'impact': 'direct'},
      ],
      'targetsKnown': true,
      'related': [],
      'action': {'kind': 'locate', 'sessionId': 'sess-lin', 'seq': 95},
      'state': 'open',
    },
  ],
  'deliveries': [],
};

Widget _host(Widget child, {Brightness brightness = Brightness.light, bool touch = false}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, inner) => UiScale(
    touch: touch,
    child: TapThemeScope(
      brightness: brightness,
      pack: builtinClaudePack,
      child: Builder(
        builder: (context) => ColoredBox(color: TapTheme.colorsOf(context).bg, child: inner!),
      ),
    ),
  ),
  home: child,
);

Future<(FakeApi, TeamFlowController)> _pumpFlow(
  WidgetTester tester, {
  required Map<String, dynamic> Function(String path)? onGet,
  Size size = const Size(1280, 860),
  Brightness brightness = Brightness.light,
  bool touch = false,
  bool supported = true,
  bool visible = true,
  Link initialLink = Link.online,
  Prefs? prefs,
  int? teamPendingCount,
  VoidCallback? onOpenTeamPending,
  List<String>? openedNodes,
  List<String>? openedWaits,
  List<FlowWait>? locatedWaits,
  List<String>? askedLeader,
  List<(String, int?)>? located,
  VoidCallback? onOpenUpdate,
  List<String>? openedMembers,
  Duration debounce = const Duration(milliseconds: 300),
  Duration poll = const Duration(seconds: 60),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  final api = FakeApi()
    ..answer = (method, path) {
      if (method == 'GET' && path.contains('/flow') && onGet != null) {
        return onGet(path);
      }
      return null;
    };
  final controller = TeamFlowController(
    api: api,
    teamId: 't1',
    supported: supported,
    initialLink: initialLink,
    debounce: debounce,
    poll: poll,
  );
  addTearDown(controller.dispose);

  await tester.pumpWidget(
    _host(
      TeamFlowView(
        controller: controller,
        visible: visible,
        prefs: prefs,
        teamPendingCount: teamPendingCount,
        onOpenTeamPending: onOpenTeamPending,
        onOpenNode: openedNodes?.add,
        onOpenWait: openedWaits?.add,
        onLocateWait: locatedWaits?.add,
        onAskLeader: askedLeader?.add,
        onLocate: located == null ? null : (sid, seq) => located.add((sid, seq)),
        onOpenUpdate: onOpenUpdate,
        onOpenMember: openedMembers?.add,
      ),
      brightness: brightness,
      touch: touch,
    ),
  );
  await tester.pumpAndSettle();
  return (api, controller);
}

void main() {
  group('TeamFlowView 真接口樣例渲染與響應式佈局', () {
    for (final (label, size, brightness, touch) in [
      ('desktop-light', const Size(1280, 860), Brightness.light, false),
      ('desktop-dark', const Size(1280, 860), Brightness.dark, false),
      ('phone-light', const Size(390, 844), Brightness.light, true),
      ('phone-dark', const Size(390, 844), Brightness.dark, true),
    ]) {
      testWidgets('真接口 prototype.json 在 $label 正常渲染、無溢位、手機無橫向捲動', (tester) async {
        final proto = _loadFixture('prototype.json');
        await _pumpFlow(tester, onGet: (_) => proto, size: size, brightness: brightness, touch: touch);

        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('team-flow-stats')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('flow-stat:members')),
            matching: find.text(size.width >= 760 ? '3' : '3 人'),
          ),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('team-flow-alerts')), findsOneWidget);
        expect(find.text('团队面板优化'), findsOneWidget);
        expect(find.text('Windows 端支持'), findsOneWidget);
        expect(find.text('私有版发布'), findsOneWidget);
        expect(find.text('会话断线恢复'), findsOneWidget);
        expect(find.text('需要支持 Windows 10 吗？'), findsOneWidget);
        expect(find.text('关联未知'), findsOneWidget);
        expect(find.byKey(const ValueKey('team-flow-unowned')), findsOneWidget);
        expect(find.text('不计作需求'), findsOneWidget);
        expect(find.byKey(const ValueKey('team-flow-ended')), findsOneWidget);
        // 方案 1：常規結構缺口收進「数据说明」按鈕，預設不展開噪音橫幅。
        expect(find.byKey(const ValueKey('team-flow-gap-toggle')), findsOneWidget);
        expect(find.byKey(const ValueKey('team-flow-gap-notes')), findsNothing);

        if (size.width >= 760) {
          // 方案 2、3：電腦端單一外框泳道表，全空「方案／开发」收窄合併，顯示「当前任务」。
          expect(find.byKey(const ValueKey('team-flow-desktop-table')), findsOneWidget);
          expect(find.byKey(const ValueKey('team-flow-desktop-header')), findsOneWidget);
          expect(find.text('方案 / 开发'), findsOneWidget);
          expect(find.text('当前任务'), findsOneWidget);
        } else {
          // 方案 2：手機收合卡片不堆滿「方案 · 未记录」「开发 · 未记录」。
          expect(find.text('方案 · 未记录'), findsNothing);
          expect(find.text('开发 · 未记录'), findsNothing);
          final horiz = tester
              .widgetList<Scrollable>(find.byType(Scrollable))
              .where(
                (s) =>
                    (s.axisDirection == AxisDirection.left || s.axisDirection == AxisDirection.right) &&
                    s.restorationId != 'editable',
              );
          expect(horiz, isEmpty);
        }

        // 獨立展開 R4，不影響 R1；展開明細含批次分組、下一步：未记录與未記錄階段交代。
        await tester.ensureVisible(find.byKey(const ValueKey('flow-req-toggle:R4')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R4')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('flow-req-detail:R4')), findsOneWidget);
        expect(find.byKey(const ValueKey('flow-req-detail:R1')), findsNothing);
        expect(find.text('按批次分组（依赖未记录）'), findsOneWidget);
        expect(find.text('下一步：未记录'), findsOneWidget);
        expect(find.textContaining('未记录阶段：方案、开发'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('真接口 stress.json（20 需求 / 200 任務）預設緊湊、記憶偏好、桌面與手機皆無溢位', (tester) async {
      final prefs = Prefs.memory()..useWorkspace('ws-stress');
      final stress = _loadFixture('stress.json');

      await _pumpFlow(tester, onGet: (_) => stress, prefs: prefs, size: const Size(1280, 860));
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('team-flow-stats')), findsOneWidget);
      expect(find.text('20'), findsOneWidget);
      expect(find.byKey(const ValueKey('team-flow-unowned')), findsOneWidget);

      // 切換標準並展開 R4，確認偏好落盤。
      await tester.tap(find.text('标准'));
      await tester.pumpAndSettle();
      expect(prefs.teamFlowCompact('t1'), isFalse);

      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R4')));
      await tester.pumpAndSettle();
      expect(prefs.teamFlowExpanded('t1'), {'R4'});

      // 手機 390×844 同樣無溢位。
      await _pumpFlow(tester, onGet: (_) => stress, prefs: prefs, size: const Size(390, 844), touch: true);
      expect(tester.takeException(), isNull);
    });

    testWidgets('執行中成員去重、全局提醒不受篩選隱藏、等待時長排序與定位回呼', (tester) async {
      final openedWaits = <String>[];
      final located = <(String, int?)>[];
      await _pumpFlow(tester, onGet: (_) => _activeProtocolJson(), openedWaits: openedWaits, located: located);

      // 頂部統計：執行中成員 2（小林 2 任務去重 + 阿泽 1 任務；阿宁排隊不計入）。
      expect(
        find.descendant(of: find.byKey(const ValueKey('flow-stat:members')), matching: find.text('2')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: find.byKey(const ValueKey('flow-stat:pending')), matching: find.text('2 件')),
        findsOneWidget,
      );

      // 等待較久的提問卡排在較新的權限審批上方。
      final yQ = tester.getTopLeft(find.byKey(const ValueKey('flow-wait:approval:q-1'))).dy;
      final yAp = tester.getTopLeft(find.byKey(const ValueKey('flow-wait:approval:ap-1'))).dy;
      expect(yQ, lessThan(yAp));

      // 搜尋 R3（非 R1），全局提醒仍保留且標出「含筛选外需求」。
      await tester.enterText(find.byKey(const ValueKey('team-flow-search')), 'R3');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req:R3')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-req:R1')), findsNothing);
      expect(find.byKey(const ValueKey('team-flow-alerts')), findsOneWidget);
      expect(find.text('含筛选外需求'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('flow-wait-action:approval:ap-1')));
      await tester.pump();
      expect(openedWaits, ['approval:ap-1']);
    });

    testWidgets('空團隊顯示尚无开放的需求，零待處理時收起全局提醒區', (tester) async {
      await _pumpFlow(tester, onGet: (_) => _emptyTeamJson());
      expect(find.text('尚无开放的需求'), findsOneWidget);
      expect(find.byKey(const ValueKey('team-flow-alerts')), findsNothing);
    });

    testWidgets('舊內核（/info 無 teamFlow）顯示需要更新内核；真核心回 404 視為团队不存在；401 顯示無權限書面語', (tester) async {
      var updateClicks = 0;
      await _pumpFlow(
        tester,
        onGet: (_) => throw StateError('不應請求 /flow'),
        supported: false,
        onOpenUpdate: () => updateClicks++,
      );
      expect(find.byKey(const ValueKey('team-flow-unsupported')), findsOneWidget);
      expect(find.text('需要更新内核'), findsOneWidget);
      await tester.tap(find.text('前往更新'));
      await tester.pump();
      expect(updateClicks, 1);

      // 協議第 14 節：支援 teamFlow 的核心回 404 是團隊不存在，不當成舊核心。
      await _pumpFlow(tester, onGet: (_) => throw const ApiError('团队不存在', 404), supported: true);
      expect(find.byKey(const ValueKey('team-flow-unsupported')), findsNothing);
      expect(find.text('团队不存在'), findsOneWidget);

      // 401 顯示無權限（不寫「账号」）。
      await _pumpFlow(tester, onGet: (_) => throw const ApiError('unauthorized', 401), supported: true);
      expect(find.text('没有权限查看流程'), findsOneWidget);
      expect(find.text('此网页来源未获允许查看该团队的流程。'), findsOneWidget);
    });

    testWidgets('元件拆掉與換控制器後停止輪詢，不再多發請求；重新掛上時補讀', (tester) async {
      var calls = 0;
      final api = FakeApi()
        ..answer = (method, path) {
          if (method == 'GET' && path.contains('/flow')) {
            calls++;
            return _activeProtocolJson(revision: 500 + calls);
          }
          return null;
        };
      final c1 = TeamFlowController(api: api, teamId: 't1', poll: const Duration(milliseconds: 120));
      final c2 = TeamFlowController(api: api, teamId: 't2', poll: const Duration(milliseconds: 120));
      addTearDown(c1.dispose);
      addTearDown(c2.dispose);

      await tester.pumpWidget(_host(TeamFlowView(controller: c1, visible: true)));
      await tester.pump();
      expect(c1.visible, isTrue);
      expect(calls, 1);

      // 換成 c2：c1 立即設為不可見。
      await tester.pumpWidget(_host(TeamFlowView(controller: c2, visible: true)));
      await tester.pump();
      expect(c1.visible, isFalse);
      expect(c2.visible, isTrue);

      // 拆掉元件（如同切到終端）：c2 設為不可見，推進數個輪詢週期不再請求。
      await tester.pumpWidget(_host(const SizedBox.shrink()));
      await tester.pump();
      expect(c2.visible, isFalse);
      final afterDispose = calls;
      await tester.pump(const Duration(milliseconds: 450));
      expect(calls, afterDispose);

      // 期間有推送標記為待補讀，重新掛上後補讀一次。
      c2.noteTeam(lastSeq: 1, revision: 1);
      c2.noteTeam(lastSeq: 2, revision: 2);
      await tester.pumpWidget(_host(TeamFlowView(controller: c2, visible: true)));
      await tester.pump();
      expect(calls, afterDispose + 1);
    });

    testWidgets('S4：缺 id 與非物件項目渲染不拋出 Duplicate keys 並於数据说明提示部分记录不完整', (tester) async {
      final bad = _activeProtocolJson();
      bad['requirements'] = <Object?>[
        ...(bad['requirements'] as List),
        {'title': '缺 id 一'},
        {'title': '缺 id 二'},
        'x',
        1,
      ];
      await _pumpFlow(tester, onGet: (_) => bad);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey('team-flow-gap-toggle')));
      await tester.pumpAndSettle();
      expect(find.textContaining('部分记录不完整'), findsOneWidget);
    });

    testWidgets('S5：收起回原狀或點擊刷新自動解除凍結；凍結期間新增高優先需求照 rank 插入頂部', (tester) async {
      var current = _activeProtocolJson(revision: 500, r1First: false);
      final (_, controller) = await _pumpFlow(tester, onGet: (_) => current);

      // 展開 R4 凍結行序，接著新增 rank 0 的 R99，凍結中仍插在最上方。
      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R4')));
      await tester.pumpAndSettle();

      final withUrgent = _activeProtocolJson(revision: 501, r1First: false);
      (withUrgent['requirements'] as List).add({
        'id': 'R99',
        'title': '紧急待决',
        'status': 'open',
        'attention': 'userPending',
        'rank': [0, 99, 'R99'],
        'stages': {
          'plan': {'state': 'notRecorded'},
          'develop': {'state': 'notRecorded'},
        },
      });
      current = withUrgent;
      await controller.load();
      await tester.pumpAndSettle();

      expect(
        tester.getTopLeft(find.byKey(const ValueKey('flow-req:R99'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('flow-req:R4'))).dy),
      );

      // 收起 R4 回到凍結前狀態，再把 R1 改為 rank 0 刷新：因已自動解除凍結，R1 立即排回 R4 之前。
      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R4')));
      await tester.pumpAndSettle();
      current = _activeProtocolJson(revision: 502, r1First: true);
      await controller.load();
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('flow-req:R1'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('flow-req:R4'))).dy),
      );
    });

    testWidgets('S8 + S9 + 方案 1–4：頂部異常差額跳轉、點受影響需求清除篩選並展開、分支路徑與空階段切換', (tester) async {
      var teamPendingTapped = 0;
      final openedNodes = <String>[];
      final json = _activeProtocolJson();
      final r1 = (json['requirements'] as List).first as Map<String, dynamic>;
      r1['branches'] = [
        {
          'root': 'task:T1',
          'tip': 'task:T1',
          'path': ['task:T1', 'task:T_GONE'],
          'state': 'passed',
          'round': 2,
        },
      ];

      await _pumpFlow(
        tester,
        onGet: (_) => json,
        teamPendingCount: 5,
        onOpenTeamPending: () => teamPendingTapped++,
        openedNodes: openedNodes,
      );

      // 頂部寫「待你决定 2 件」並顯示可點擊的「另有 3 项异常，见「团队动态」›」。
      expect(find.text('待你决定'), findsOneWidget);
      expect(find.text('另有 3 项异常，见「团队动态」›'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('flow-stat:other-pending')));
      await tester.pump();
      expect(teamPendingTapped, 1);

      // 方案 2：電腦端顯示收窄的「方案 / 开发」與「当前任务」（含成員與任務編號），可點「展开空阶段」還原五欄。
      expect(find.text('方案 / 开发'), findsOneWidget);
      expect(find.textContaining('小林 · T1'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('team-flow-empty-stage-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('方案'), findsOneWidget);
      expect(find.text('开发'), findsOneWidget);

      // 先搜尋 R3 把 R1 篩掉，點全域提醒的「影响 R1」會自動清篩選並展開 R1。
      await tester.enterText(find.byKey(const ValueKey('team-flow-search')), 'R3');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req:R1')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('flow-wait-impact:approval:ap-1:R1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req:R1')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-req-detail:R1')), findsOneWidget);

      // 展開可見並行分支（無顯式依賴不畫箭頭、不在快照標「不在当前快照」）、下一步：未记录，點擊節點回呼。
      expect(find.byKey(const ValueKey('flow-req-branches')), findsOneWidget);
      expect(find.text('并行分支（1）'), findsOneWidget);
      expect(find.textContaining('不在当前快照'), findsOneWidget);
      expect(find.text('下一步：未记录'), findsOneWidget);
      expect(find.text('→'), findsNothing);
      await tester.tap(find.text('T1（小林）'));
      await tester.pump();
      expect(openedNodes, ['task:T1']);
    });

    testWidgets('琥珀色規則與已有快照時讀取失敗：保留快照、寫读取失败 · 最后同步、停用操作且不外露錯誤原文', (tester) async {
      var now = DateTime(2026, 12, 17, 10, 5, 0);
      var fail = false;
      await withClock(Clock(() => now), () async {
        final json = _activeProtocolJson();
        (json['requirements'] as List)[1]['attention'] = 'blocked';
        final (_, controller) = await _pumpFlow(
          tester,
          onGet: (_) {
            if (fail) throw const ApiError('团队数据读写失败：database is locked', 500);
            return json;
          },
        );
        expect(controller.actionsDisabled, isFalse);

        // 受阻徽章使用危險色，不使用琥珀色；只有待你决定條使用琥珀色。
        final ctx = tester.element(find.byKey(const ValueKey('team-flow-stats')));
        final colors = TapTheme.colorsOf(ctx);
        final blockedText = tester.widget<Text>(find.text('受阻').first);
        expect(blockedText.style?.color, colors.destructive);
        expect(blockedText.style?.color, isNot(colors.warning));

        // 5 秒後讀取回 500，保留快照、顯示「读取失败 · 最后同步 10:05」、不露 database is locked、停用操作。
        now = now.add(const Duration(seconds: 5));
        fail = true;
        await controller.load();
        await tester.pumpAndSettle();
        expect(find.text('Windows 端支持'), findsOneWidget);
        expect(find.text('读取失败 · 最后同步 10:05'), findsOneWidget);
        expect(find.textContaining('database is locked'), findsNothing);
        expect(controller.actionsDisabled, isTrue);

        // 橫幅使用說明灰，不用琥珀色。
        final bannerBox = tester.widget<Container>(find.byKey(const ValueKey('team-flow-status-banner')));
        final bannerDec = bannerBox.decoration as BoxDecoration;
        expect(bannerDec.color, colors.muted);
        expect(bannerDec.color, isNot(colors.warningSoft));

        // 超過 60 秒仍失敗時，維持顯示「读取失败 · 最后同步 10:05」，不被過期文案蓋掉。
        now = now.add(const Duration(seconds: 65));
        await controller.load();
        await tester.pumpAndSettle();
        expect(find.text('读取失败 · 最后同步 10:05'), findsOneWidget);

        // 下一次讀取成功自動恢復。
        fail = false;
        await controller.load();
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('team-flow-status-banner')), findsNothing);
        expect(controller.actionsDisabled, isFalse);
      });
    });

    testWidgets('背景刷新排序改變時凍結行序不跳行，點按最新顺序排列才重排', (tester) async {
      var current = _activeProtocolJson(revision: 500, r1First: true);
      final (_, controller) = await _pumpFlow(tester, onGet: (_) => current);

      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R1')));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('flow-req:R1'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('flow-req:R4'))).dy),
      );

      // 伺服器更新 rank：R4 排在 R1 前面。
      current = _activeProtocolJson(revision: 501, r1First: false);
      await controller.load();
      await tester.pumpAndSettle();

      expect(
        tester.getTopLeft(find.byKey(const ValueKey('flow-req:R1'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('flow-req:R4'))).dy),
      );
      expect(find.text('按最新顺序排列'), findsOneWidget);

      await tester.tap(find.text('按最新顺序排列'));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('flow-req:R4'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('flow-req:R1'))).dy),
      );
    });

    testWidgets('斷線停用操作並標最後同步時間、重連自動重取，請求不帶 page 與 ownerKey', (tester) async {
      var fetches = 0;
      String? lastPath;
      final openedWaits = <String>[];
      final asked = <String>[];
      final (_, controller) = await _pumpFlow(
        tester,
        onGet: (path) {
          fetches++;
          lastPath = path;
          return _activeProtocolJson(revision: 500 + fetches);
        },
        openedWaits: openedWaits,
        askedLeader: asked,
      );
      expect(fetches, 1);
      expect(lastPath, contains('ended=20'));
      expect(lastPath, isNot(contains('page=')));
      expect(lastPath, isNot(contains('ownerKey=')));

      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R1')));
      await tester.pumpAndSettle();

      controller.noteLink(Link.offline);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('team-flow-status-banner')), findsOneWidget);
      expect(find.textContaining('最后同步'), findsOneWidget);
      expect(controller.actionsDisabled, isTrue);

      await tester.tap(find.byKey(const ValueKey('flow-wait-action:approval:ap-1')));
      await tester.pump();
      expect(openedWaits, isEmpty);

      controller.noteLink(Link.online);
      await tester.pumpAndSettle();
      expect(fetches, 2);
      expect(controller.actionsDisabled, isFalse);

      await tester.ensureVisible(find.text('向统筹询问此需求'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('向统筹询问此需求'));
      await tester.pump();
      expect(asked.single, contains('R1'));
    });

    testWidgets('settled 狀態顯示任务已完成，待关闭；reworkOf 有值才可點擊、outsideSnapshot 僅顯示源自編號', (tester) async {
      final openedNodes = <String>[];
      final json = _activeProtocolJson();
      (json['requirements'] as List).add({
        'id': 'R9',
        'title': '待关闭需求',
        'status': 'open',
        'attention': 'settled',
        'rank': [6, 9, 'R9'],
        'stages': {
          'plan': {'state': 'notRecorded', 'nodes': []},
          'develop': {'state': 'notRecorded', 'nodes': []},
          'review': {'state': 'done', 'passed': 1, 'rework': 0, 'notReviewed': 0, 'nodes': []},
          'verify': {'state': 'passed', 'failed': 0, 'nodes': []},
          'deliver': {'state': 'done', 'nodes': []},
          'other': {
            'state': 'done',
            'nodes': ['task:T90', 'task:T91'],
          },
        },
        'batches': [
          {'id': 'B9', 'title': '收尾批', 'status': 'merged', 'current': false, 'home': true},
        ],
        'rework': {'rounds': 2, 'reworks': 1, 'reworkTasks': 2, 'retries': 0, 'unknownChains': 0},
        'counts': {'tasks': 2, 'open': 0, 'done': 2, 'cancelled': 0, 'reworks': 1, 'reworkTasks': 2},
        'nodes': [
          {
            'id': 'task:T90',
            'kind': 'task',
            'taskCode': 'T90',
            'title': '快照内返工',
            'requirementId': 'R9',
            'batchId': 'B9',
            'stage': 'other',
            'stageSource': 'notRecorded',
            'state': 'done',
            'round': 2,
            'reworkOf': 'task:T1',
            'reworkOfCode': 'T1',
            'reworkSource': 'recorded',
          },
          {
            'id': 'task:T91',
            'kind': 'task',
            'taskCode': 'T91',
            'title': '快照外返工',
            'requirementId': 'R9',
            'batchId': 'B9',
            'stage': 'other',
            'stageSource': 'notRecorded',
            'state': 'done',
            'round': 2,
            'reworkOf': null,
            'reworkOfCode': 'T0',
            'reworkSource': 'outsideSnapshot',
          },
        ],
        'waitIds': [],
      });

      await _pumpFlow(tester, onGet: (_) => json, openedNodes: openedNodes);
      expect(find.text('任务已完成，待关闭'), findsOneWidget);

      await tester.ensureVisible(find.byKey(const ValueKey('flow-req-toggle:R9')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R9')));
      await tester.pumpAndSettle();

      expect(find.text('返工任务 2 项'), findsOneWidget);
      expect(find.text('第 2 轮，返工 1 次（源自 T1）'), findsOneWidget);
      expect(find.text('第 2 轮，返工 1 次（源自 T0）'), findsOneWidget);

      // reworkOf 有值時點擊來源膠囊觸發 onOpenNode('task:T1')。
      await tester.ensureVisible(find.text('第 2 轮，返工 1 次（源自 T1）'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('第 2 轮，返工 1 次（源自 T1）'));
      await tester.pump();
      expect(openedNodes, ['task:T1']);
    });
  });

  group('TeamFlowController 防抖、修訂號守衛與過期偵測', () {
    testWidgets('300ms 尾端防抖合併連續推送，並丟棄晚到的舊修訂號快照', (tester) async {
      final c1 = Completer<Map<String, dynamic>>();
      final c2 = Completer<Map<String, dynamic>>();
      var call = 0;
      late Future<Map<String, dynamic>> Function(String path) handler;
      handler = (_) {
        call++;
        if (call == 1) return c1.future;
        return c2.future;
      };
      final api = _AsyncFlowApi((path) => handler(path));

      final controller = TeamFlowController(
        api: api,
        teamId: 't1',
        debounce: const Duration(milliseconds: 300),
        poll: const Duration(minutes: 10),
      );
      addTearDown(controller.dispose);
      controller.setVisible(true);

      final secondLoad = controller.load();
      c2.complete(_activeProtocolJson(revision: 600));
      await secondLoad;
      expect(controller.snapshot!.revision, 600);

      // 舊回應晚到，不得覆蓋修訂號 600。
      c1.complete(_activeProtocolJson(revision: 500));
      await tester.pump();
      expect(controller.snapshot!.revision, 600);

      // 連續推送合併成 1 次讀取：以虛擬時鐘推進 300ms，不依賴真實計時器。
      var burstCalls = 0;
      handler = (_) async {
        burstCalls++;
        return _activeProtocolJson(revision: 700);
      };
      controller.noteTeam(lastSeq: 1, revision: 1);
      controller.noteTeam(lastSeq: 2, revision: 2);
      controller.noteTeam(lastSeq: 3, revision: 3);
      controller.noteTeam(lastSeq: 4, revision: 4);
      await tester.pump(const Duration(milliseconds: 250));
      expect(burstCalls, 0);
      await tester.pump(const Duration(milliseconds: 60));
      expect(burstCalls, 1);
      expect(controller.snapshot!.revision, 700);
    });

    testWidgets('S1：防抖中或讀取中切走分頁再回來時，不會遺失推送並立即補讀', (tester) async {
      // 案例 1：防抖計時中切走再回來。
      var calls1 = 0;
      final api1 = FakeApi()
        ..answer = (method, path) {
          if (method == 'GET' && path.contains('/flow')) {
            calls1++;
            return _activeProtocolJson(revision: 500 + calls1);
          }
          return null;
        };
      final c1 = TeamFlowController(
        api: api1,
        teamId: 't1',
        debounce: const Duration(milliseconds: 200),
        poll: const Duration(minutes: 10),
      );
      addTearDown(c1.dispose);
      c1.setVisible(true);
      await tester.pump();
      expect(calls1, 1);

      c1.noteTeam(lastSeq: 1, revision: 1);
      c1.noteTeam(lastSeq: 2, revision: 2);
      // 防抖尚未觸發前切走，推進 250ms 也不應讀取。
      c1.setVisible(false);
      await tester.pump(const Duration(milliseconds: 250));
      expect(calls1, 1);
      // 切回可見立即補讀。
      c1.setVisible(true);
      await tester.pump();
      expect(calls1, 2);

      // 案例 2：讀取進行中收到推送，接著切走再回來。
      final firstLoad = Completer<Map<String, dynamic>>();
      var calls2 = 0;
      final api2 = _AsyncFlowApi((_) {
        calls2++;
        if (calls2 == 1) return firstLoad.future;
        return Future.value(_activeProtocolJson(revision: 600 + calls2));
      });
      final c2 = TeamFlowController(api: api2, teamId: 't1', poll: const Duration(minutes: 10));
      addTearDown(c2.dispose);
      c2.setVisible(true);
      expect(calls2, 1);
      c2.noteTeam(lastSeq: 10, revision: 10);
      c2.noteTeam(lastSeq: 11, revision: 11);
      c2.setVisible(false);
      firstLoad.complete(_activeProtocolJson(revision: 601));
      await tester.pump();
      expect(calls2, 1);
      c2.setVisible(true);
      await tester.pump();
      expect(calls2, 2);
    });

    test('超過 60 秒未同步標記 isStale 並停用操作', () async {
      var now = DateTime(2026, 12, 17, 10, 0, 0);
      await withClock(Clock(() => now), () async {
        final api = FakeApi()..answer = (_, _) => _activeProtocolJson();
        final controller = TeamFlowController(api: api, teamId: 't1', poll: const Duration(minutes: 10));
        addTearDown(controller.dispose);

        await controller.load();
        expect(controller.isStale, isFalse);
        expect(controller.actionsDisabled, isFalse);

        now = now.add(const Duration(seconds: 61));
        expect(controller.isStale, isTrue);
        expect(controller.actionsDisabled, isTrue);
      });
    });
  });

  group('TeamLeadTabs 與 TeamLead 整合', () {
    testWidgets('TeamLeadTabs 依序顯示「对话」「流程」「团队动态」「面板」', (tester) async {
      LeaderTab? selected;
      await tester.pumpWidget(
        _host(TeamLeadTabs(tab: LeaderTab.chat, unread: 2, dashboard: true, onSelect: (tab) => selected = tab)),
      );
      await tester.pumpAndSettle();

      final xChat = tester.getTopLeft(find.byKey(const ValueKey('leader-tab:chat'))).dx;
      final xFlow = tester.getTopLeft(find.byKey(const ValueKey('leader-tab:flow'))).dx;
      final xTeam = tester.getTopLeft(find.byKey(const ValueKey('leader-tab:team'))).dx;
      final xDash = tester.getTopLeft(find.byKey(const ValueKey('leader-tab:dashboard'))).dx;
      expect(xChat, lessThan(xFlow));
      expect(xFlow, lessThan(xTeam));
      expect(xTeam, lessThan(xDash));

      await tester.tap(find.byKey(const ValueKey('leader-tab:flow')));
      expect(selected, LeaderTab.flow);
    });

    testWidgets('TeamLead 記住上次分頁，且 askLeaderFromFlow 不覆蓋已有草稿', (tester) async {
      final prefs = Prefs.memory()..useWorkspace('ws-1');
      final space = ServerSpace(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));
      addTearDown(space.dispose);
      final draft = TextEditingController();
      final focus = FocusNode();
      addTearDown(draft.dispose);
      addTearDown(focus.dispose);

      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      final lead1 = TeamLead(
        space: space,
        setup: TeamLeadSetup(teamId: 'team-1', onOpenSession: (_) {}, onArchived: () {}),
        draft: draft,
        focus: focus,
        contextOf: () => ctx,
        onMissing: (_) {},
        reveal: (_) {},
        openInspector: (_, {verifyJob}) {},
        prefs: prefs,
      );
      expect(lead1.tab, LeaderTab.chat);

      lead1.showTab(LeaderTab.flow);
      expect(prefs.teamLeaderTab('team-1'), 'flow');

      lead1.askLeaderFromFlow('关于 R1（Windows 端支持）：');
      expect(draft.text, '关于 R1（Windows 端支持）：');
      draft.text = '我原本打的草稿';
      lead1.askLeaderFromFlow('关于 R2（私有版发布）：');
      expect(draft.text, '我原本打的草稿');
      lead1.dispose();

      final lead2 = TeamLead(
        space: space,
        setup: TeamLeadSetup(teamId: 'team-1', onOpenSession: (_) {}, onArchived: () {}),
        draft: draft,
        focus: focus,
        contextOf: () => ctx,
        onMissing: (_) {},
        reveal: (_) {},
        openInspector: (_, {verifyJob}) {},
        prefs: prefs,
      );
      expect(lead2.tab, LeaderTab.flow);
      lead2.dispose();
    });

    testWidgets('S6：TeamFlowView 點擊定位將完整 FlowWait 交給 onLocateWait，TeamLead 依 seq 定位時間線事件', (tester) async {
      final locatedWaits = <FlowWait>[];
      await _pumpFlow(tester, onGet: (_) => _activeProtocolJson(), locatedWaits: locatedWaits);
      await tester.tap(find.byKey(const ValueKey('flow-wait-action:approval:ap-1')));
      await tester.pump();
      expect(locatedWaits.length, 1);
      expect(locatedWaits.single.sourceApprovalId, 'ap-1');
      expect(locatedWaits.single.sourceNodeId, 'task:T1');
      expect(locatedWaits.single.action?.seq, 95);

      final space = ServerSpace(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));
      addTearDown(space.dispose);
      final draft = TextEditingController();
      final focus = FocusNode();
      addTearDown(draft.dispose);
      addTearDown(focus.dispose);
      final revealed = <String>[];

      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      final lead = TeamLead(
        space: space,
        setup: TeamLeadSetup(teamId: 'team-1', onOpenSession: (_) {}, onArchived: () {}),
        draft: draft,
        focus: focus,
        contextOf: () => ctx,
        onMissing: (_) {},
        reveal: revealed.add,
        openInspector: (_, {verifyJob}) {},
      );
      addTearDown(lead.dispose);
      lead.showTab(LeaderTab.flow);

      lead.locateWaitFromFlow(
        const FlowWait(
          id: 'watchdog:wd-1',
          kind: 'watchdog',
          watchdogKind: 'disconnected',
          sourceSeq: 77,
          state: 'open',
        ),
      );
      tester.binding.scheduleFrame();
      await tester.pump();
      expect(lead.tab, LeaderTab.team);
      expect(revealed, ['insert:event:77']);
    });

    testWidgets('N1：父層結構改變（如開關下方終端）重建 TeamFlowView 時，控制器維持可見、繼續輪詢與照推送重取', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      var calls = 0;
      final api = FakeApi()
        ..answer = (method, path) {
          if (method == 'GET' && path.contains('/flow')) {
            calls++;
            return _activeProtocolJson(revision: 900 + calls);
          }
          return null;
        };
      final controller = TeamFlowController(
        api: api,
        teamId: 'team-n1-flow',
        poll: const Duration(seconds: 60),
        debounce: const Duration(milliseconds: 300),
      );
      addTearDown(controller.dispose);

      Widget buildView({required bool docked}) {
        final content = TeamFlowView(controller: controller, visible: true);
        if (!docked) return _host(content);
        return _host(
          LayoutBuilder(
            builder: (context, constraints) => Stack(
              children: [
                Column(
                  children: [
                    Expanded(child: content),
                    const SizedBox(height: 180),
                  ],
                ),
              ],
            ),
          ),
        );
      }

      await tester.pumpWidget(buildView(docked: false));
      await tester.pumpAndSettle();
      expect(controller.visible, isTrue);
      expect(calls, 1);

      // 模擬打開「下面的终端」：父層外包一層 LayoutBuilder / Stack / Column，舊元件在新元件 initState 後才 dispose。
      await tester.pumpWidget(buildView(docked: true));
      await tester.pumpAndSettle();
      expect(controller.visible, isTrue);

      // 超過輪詢週期仍照常輪詢，不會因不可見而停止並出現過期橫幅。
      await tester.pump(const Duration(seconds: 65));
      await tester.pumpAndSettle();
      expect(calls, greaterThanOrEqualTo(2));
      expect(find.textContaining('超过 60 秒未同步'), findsNothing);

      // 收到推送仍照常在 300ms 防抖後重取。
      final beforePush = calls;
      controller.noteTeam(lastSeq: 10, revision: 10);
      controller.noteTeam(lastSeq: 11, revision: 11);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(calls, beforePush + 1);

      // 收起下方終端再次換回父層結構，仍維持可見。
      await tester.pumpWidget(buildView(docked: false));
      await tester.pumpAndSettle();
      expect(controller.visible, isTrue);

      // 真正拆掉整個元件後，控制器應正常切為不可見並停止輪詢。
      await tester.pumpWidget(_host(const SizedBox.shrink()));
      await tester.pumpAndSettle();
      expect(controller.visible, isFalse);
      final afterDispose = calls;
      await tester.pump(const Duration(seconds: 70));
      expect(calls, afterDispose);
    });

    testWidgets('N1：父層結構改變重建 TeamDashboardView 時，面板控制器同樣維持可見、繼續輪詢與照推送重取', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      var calls = 0;
      final api = FakeApi()
        ..answer = (method, path) {
          if (method == 'GET' && path.contains('/dashboard?')) {
            calls++;
            return sampleDashboardJson();
          }
          return null;
        };
      final controller = TeamDashboardController(
        api: api,
        teamId: 'team-n1-dash',
        poll: const Duration(seconds: 60),
        debounce: const Duration(milliseconds: 300),
      );
      addTearDown(controller.dispose);

      Widget buildView({required bool docked}) {
        final content = TeamDashboardView(
          controller: controller,
          visible: true,
          pending: 0,
          onOpenTask: (_) {},
          onOpenPending: () {},
          onOpenMember: (_) {},
        );
        if (!docked) return _host(content);
        return _host(
          LayoutBuilder(
            builder: (context, constraints) => Stack(
              children: [
                Column(
                  children: [
                    Expanded(child: content),
                    const SizedBox(height: 180),
                  ],
                ),
              ],
            ),
          ),
        );
      }

      await tester.pumpWidget(buildView(docked: false));
      await tester.pumpAndSettle();
      expect(controller.visible, isTrue);
      expect(calls, 1);

      await tester.pumpWidget(buildView(docked: true));
      await tester.pumpAndSettle();
      expect(controller.visible, isTrue);

      await tester.pump(const Duration(seconds: 65));
      await tester.pumpAndSettle();
      expect(calls, greaterThanOrEqualTo(2));

      final beforePush = calls;
      controller.noteTeam(lastSeq: 1, revision: 1);
      controller.noteTeam(lastSeq: 2, revision: 2);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(calls, greaterThan(beforePush));

      await tester.pumpWidget(_host(const SizedBox.shrink()));
      await tester.pumpAndSettle();
      expect(controller.visible, isFalse);
      final afterDispose = calls;
      await tester.pump(const Duration(seconds: 70));
      expect(calls, afterDispose);
    });

    testWidgets('O1 與 O2：摘要扣除重複提問看守異常、當前任務區分執行中與排隊成員', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final api = FakeApi()
        ..answer = (method, path) {
          if (method == 'GET' && path.contains('/flow')) {
            return {
              'schema': 1,
              'teamId': 'team-o12',
              'revision': 50,
              'asOf': 1797472800000,
              'capabilities': {'stages': 'derived'},
              'access': {'scope': 'team', 'hiddenCount': 0},
              'summary': {
                'openRequirements': 5,
                'executingMembers': 1,
                'queuedMembers': 2,
                'userPending': {'items': 1, 'targets': 1, 'unknownTargets': 0},
                'failures': 0,
                'attentionRequirements': 2,
                'unownedTasks': 0,
              },
              'requirements': [
                {
                  'id': 'R1',
                  'title': '核心改造',
                  'status': 'open',
                  'rank': [0, 1, 'R1'],
                  'stages': {
                    'plan': {'state': 'notRecorded', 'nodes': []},
                    'develop': {'state': 'notRecorded', 'nodes': []},
                    'review': {'state': 'notApplicable', 'nodes': []},
                    'verify': {'state': 'notStarted', 'nodes': []},
                    'deliver': {'state': 'notStarted', 'nodes': []},
                    'other': {
                      'state': 'running',
                      'nodes': ['task:T1', 'task:T2', 'task:T3'],
                    },
                  },
                  'nodes': [
                    {
                      'id': 'task:T1',
                      'kind': 'task',
                      'taskId': 't1',
                      'taskCode': 'T1',
                      'title': '執行中任務',
                      'state': 'running',
                      'owner': {'memberId': 'm_run', 'name': '后端主力', 'agent': 'claude'},
                    },
                    {
                      'id': 'task:T2',
                      'kind': 'task',
                      'taskId': 't2',
                      'taskCode': 'T2',
                      'title': '排隊任務',
                      'state': 'queued',
                      'owner': {'memberId': 'm_q', 'name': '阿宁', 'agent': 'codex'},
                    },
                    {
                      'id': 'task:T3',
                      'kind': 'task',
                      'taskId': 't3',
                      'taskCode': 'T3',
                      'title': '已分配任務',
                      'state': 'assigned',
                      'owner': {'memberId': 'm_a', 'name': '小乔', 'agent': 'claude'},
                    },
                  ],
                },
                {
                  'id': 'R2',
                  'title': '多態成員狀態驗證',
                  'status': 'open',
                  'rank': [2, 2, 'R2'],
                  'stages': {
                    'plan': {'state': 'notRecorded', 'nodes': []},
                    'develop': {'state': 'notRecorded', 'nodes': []},
                    'review': {'state': 'notApplicable', 'nodes': []},
                    'verify': {'state': 'notStarted', 'nodes': []},
                    'deliver': {'state': 'notStarted', 'nodes': []},
                    'other': {
                      'state': 'running',
                      'nodes': ['task:T4', 'task:T5', 'task:T6'],
                    },
                  },
                  'nodes': [
                    {
                      'id': 'task:T4',
                      'kind': 'task',
                      'taskId': 't4',
                      'taskCode': 'T4',
                      'title': '等待中任務',
                      'state': 'waiting',
                      'owner': {'memberId': 'm_w', 'name': '小林', 'agent': 'claude'},
                    },
                    {
                      'id': 'task:T5',
                      'kind': 'task',
                      'taskId': 't5',
                      'taskCode': 'T5',
                      'title': '受阻任務',
                      'state': 'blocked',
                      'owner': {'memberId': 'm_b', 'name': '阿泽', 'agent': 'codex'},
                    },
                    {
                      'id': 'task:T6',
                      'kind': 'task',
                      'taskId': 't6',
                      'taskCode': 'T6',
                      'title': '已分配任務',
                      'state': 'assigned',
                      'owner': {'memberId': 'm_a2', 'name': '小禾', 'agent': 'claude'},
                    },
                  ],
                },
                {
                  'id': 'R3',
                  'title': '純已分配驗證',
                  'status': 'open',
                  'rank': [4, 3, 'R3'],
                  'stages': {
                    'plan': {'state': 'notRecorded', 'nodes': []},
                    'develop': {'state': 'notRecorded', 'nodes': []},
                    'review': {'state': 'notApplicable', 'nodes': []},
                    'verify': {'state': 'notStarted', 'nodes': []},
                    'deliver': {'state': 'notStarted', 'nodes': []},
                    'other': {
                      'state': 'assigned',
                      'nodes': ['task:T7'],
                    },
                  },
                  'nodes': [
                    {
                      'id': 'task:T7',
                      'kind': 'task',
                      'taskId': 't7',
                      'taskCode': 'T7',
                      'title': '僅已分配',
                      'state': 'assigned',
                      'owner': {'memberId': 'm_a3', 'name': '小雨', 'agent': 'claude'},
                    },
                  ],
                },
                {
                  'id': 'R4',
                  'title': '啟動失敗驗證',
                  'status': 'open',
                  'rank': [4, 4, 'R4'],
                  'stages': {
                    'plan': {'state': 'notRecorded', 'nodes': []},
                    'develop': {'state': 'notRecorded', 'nodes': []},
                    'review': {'state': 'notApplicable', 'nodes': []},
                    'verify': {'state': 'notStarted', 'nodes': []},
                    'deliver': {'state': 'notStarted', 'nodes': []},
                    'other': {
                      'state': 'queued',
                      'nodes': ['task:T8'],
                    },
                  },
                  'nodes': [
                    {
                      'id': 'task:T8',
                      'kind': 'task',
                      'taskId': 't8',
                      'taskCode': 'T8',
                      'title': '啟動失敗任務',
                      'state': 'queued',
                      'stateReason': 'startFailed',
                      'owner': {'memberId': 'm_sf', 'name': '小陈', 'agent': 'codex'},
                    },
                  ],
                },
                {
                  'id': 'R5',
                  'title': '完成取消未知狀態驗證',
                  'status': 'open',
                  'rank': [5, 5, 'R5'],
                  'stages': {
                    'plan': {'state': 'notRecorded', 'nodes': []},
                    'develop': {'state': 'notRecorded', 'nodes': []},
                    'review': {'state': 'notApplicable', 'nodes': []},
                    'verify': {'state': 'notStarted', 'nodes': []},
                    'deliver': {'state': 'notStarted', 'nodes': []},
                    'other': {
                      'state': 'running',
                      'nodes': ['task:T9', 'task:T10', 'task:T11'],
                    },
                  },
                  'nodes': [
                    {
                      'id': 'task:T9',
                      'kind': 'task',
                      'taskId': 't9',
                      'taskCode': 'T9',
                      'title': '未知狀態任務',
                      'state': 'unknown',
                      'owner': {'memberId': 'm_unk', 'name': '小周', 'agent': 'claude'},
                    },
                    {
                      'id': 'task:T10',
                      'kind': 'task',
                      'taskId': 't10',
                      'taskCode': 'T10',
                      'title': '已完成任務',
                      'state': 'done',
                      'owner': {'memberId': 'm_dn', 'name': '小吴', 'agent': 'claude'},
                    },
                    {
                      'id': 'task:T11',
                      'kind': 'task',
                      'taskId': 't11',
                      'taskCode': 'T11',
                      'title': '已取消任務',
                      'state': 'cancelled',
                      'owner': {'memberId': 'm_cn', 'name': '小郑', 'agent': 'claude'},
                    },
                  ],
                },
              ],
              'waits': [
                {
                  'id': 'question:ap1',
                  'kind': 'question',
                  'source': {'sessionId': 'm_run', 'approvalId': 'ap1'},
                  'reason': '确认接口字段',
                  'userPending': true,
                  'targets': [
                    {'id': 'R1', 'title': '核心改造'},
                  ],
                  'targetsKnown': true,
                  'state': 'open',
                },
              ],
              'ended': {'count': 0, 'requirements': []},
              'unowned': [],
              'gaps': [],
            };
          }
          return null;
        };
      final controller = TeamFlowController(api: api, teamId: 'team-o12', poll: const Duration(minutes: 10));
      addTearDown(controller.dispose);

      // 重複提問＋awaitingAnswer 看守事故：差額為 0，不顯示「另有 N 项异常」。
      await tester.pumpWidget(
        _host(
          TeamFlowView(
            controller: controller,
            visible: true,
            teamPendingCount: 2,
            teamPendingItems: [
              TeamPendingItem(
                id: 'sa:m_run:ap1',
                kind: TeamPendingKind.sessionApproval,
                memberName: '后端主力',
                sessionId: 'm_run',
                summary: '确认接口字段',
                tone: TeamPendingTone.waiting,
              ),
              TeamPendingItem(
                id: 'wd:inc1',
                kind: TeamPendingKind.watchdog,
                memberName: '后端主力',
                sessionId: 'm_run',
                summary: '等待回答',
                tone: TeamPendingTone.critical,
                attention: TeamAttention.fromJson({'id': 'inc1', 'kind': 'awaitingAnswer', 'since': 1000}),
              ),
            ],
            onOpenTeamPending: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('flow-stat:other-pending')), findsNothing);
      final colors = TapTheme.colorsOf(tester.element(find.byType(TeamFlowView)));
      // Q1 + P5 + Q2 + 啟動失敗 + 唯一同態省略：
      expect(find.text('后端主力 · T1'), findsOneWidget);
      expect(find.text('阿宁 · T2（排队） +1'), findsOneWidget);
      expect(find.text('小林 · T4（等待）'), findsOneWidget);
      expect(find.text('阿泽 · T5（受阻） +1'), findsOneWidget);
      // 唯一成員狀態與格子「已分配」相同，不再重複寫「（已分配）」。
      expect(find.text('小雨 · T7'), findsOneWidget);
      expect(find.text('小雨 · T7（已分配）'), findsNothing);
      // 啟動失敗寫「（启动失败）」、用危險色、不淡化。
      expect(find.text('小陈 · T8（启动失败）'), findsOneWidget);
      // 未知狀態畫面上寫「（未知）」並淡化，與執行中區分。
      expect(find.text('小周 · T9（未知）'), findsOneWidget);
      final runningText = tester.widget<Text>(find.text('后端主力 · T1'));
      final queuedText = tester.widget<Text>(find.text('阿宁 · T2（排队） +1'));
      final waitingText = tester.widget<Text>(find.text('小林 · T4（等待）'));
      final blockedText = tester.widget<Text>(find.text('阿泽 · T5（受阻） +1'));
      final assignedText = tester.widget<Text>(find.text('小雨 · T7'));
      final startFailedText = tester.widget<Text>(find.text('小陈 · T8（启动失败）'));
      final unknownText = tester.widget<Text>(find.text('小周 · T9（未知）'));
      expect(runningText.style?.color, isNot(equals(queuedText.style?.color)));
      expect(assignedText.style?.color, equals(queuedText.style?.color));
      expect(unknownText.style?.color, equals(queuedText.style?.color));
      expect(waitingText.style?.color, equals(runningText.style?.color));
      expect(blockedText.style?.color, equals(runningText.style?.color));
      expect(startFailedText.style?.color, equals(colors.destructive));
      // Q2：電腦版讀屏標籤列出每位成員的明確狀態（含執行中、排隊、已分配、等待、受阻、啟動失敗、已完成、已取消、未知，無 +N）；
      // 唯一成員與格子狀態相同（R3 已分配）不重複寫狀態字。
      expect(find.bySemanticsLabel('R1 当前任务：执行中 · 后端主力 T1（执行中）、阿宁 T2（排队）、小乔 T3（已分配）'), findsOneWidget);
      expect(find.bySemanticsLabel('R2 当前任务：执行中 · 小林 T4（等待）、阿泽 T5（受阻）、小禾 T6（已分配）'), findsOneWidget);
      expect(find.bySemanticsLabel('R3 当前任务：已分配 · 小雨 T7'), findsOneWidget);
      expect(find.bySemanticsLabel('R4 当前任务：排队中 · 小陈 T8（启动失败）'), findsOneWidget);
      expect(find.bySemanticsLabel('R5 当前任务：执行中 · 小周 T9（未知）、小吴 T10（已完成）、小郑 T11（已取消）'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 手機版（寬 < 760）膠囊畫面文字與讀屏標籤套用同一套規則（不重複寫、列出全部成員與狀態）。
      tester.view.physicalSize = const Size(390, 1400);
      await tester.pumpAndSettle();
      expect(find.text('当前任务 · 执行中 · 小林 T4（等待） +2'), findsOneWidget);
      expect(find.text('当前任务 · 已分配 · 小雨 T7'), findsOneWidget);
      expect(find.text('当前任务 · 排队中 · 小陈 T8（启动失败）'), findsOneWidget);
      expect(find.text('当前任务 · 执行中 · 小周 T9（未知） +2'), findsOneWidget);
      expect(find.bySemanticsLabel('R1 当前任务：执行中 · 后端主力 T1（执行中）、阿宁 T2（排队）、小乔 T3（已分配）'), findsOneWidget);
      expect(find.bySemanticsLabel('R2 当前任务：执行中 · 小林 T4（等待）、阿泽 T5（受阻）、小禾 T6（已分配）'), findsOneWidget);
      expect(find.bySemanticsLabel('R3 当前任务：已分配 · 小雨 T7'), findsOneWidget);
      expect(find.bySemanticsLabel('R4 当前任务：排队中 · 小陈 T8（启动失败）'), findsOneWidget);
      expect(find.bySemanticsLabel('R5 当前任务：执行中 · 小周 T9（未知）、小吴 T10（已完成）、小郑 T11（已取消）'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('明确阶段、原名、计划步骤、下一步、显式依赖（含跨需求点击定位与关联未知）与手机卡片', (tester) async {
      final explicitJson = <String, dynamic>{
        'schema': 1,
        'teamId': 'team-explicit-ui',
        'revision': 310,
        'lastSeq': 80,
        'asOf': 1797500000000,
        'digest': 'sha256:explicit-ui',
        'complete': true,
        'gaps': [
          {
            'code': 'stageNotRecorded',
            'count': 1,
            'nodes': ['task:T99'],
          },
          {
            'code': 'unknownReference',
            'count': 1,
            'refs': [
              {'node': 'dependency:L3', 'field': 'before'},
            ],
          },
          {
            'code': 'selfDependency',
            'count': 2,
            'nodes': ['dependency:L4', 'dependency:L6'],
          },
        ],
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
          'sharedWaits': false,
          'deliveryRecords': false,
          'decisions': 'locate',
        },
        'access': {'scope': 'team', 'hiddenCount': 0},
        'summary': {
          'openRequirements': 2,
          'executingMembers': 1,
          'queuedMembers': 0,
          'userPending': {'items': 0, 'targets': 0, 'unknownTargets': 0},
          'failures': 1,
          'attentionRequirements': 1,
          'unownedTasks': 0,
        },
        'members': [
          {
            'memberId': 's_fe',
            'name': '前端主力',
            'agent': 'claude',
            'role': 'member',
            'state': 'executing',
            'liveState': 'busy',
            'cli': 'busy',
            'executing': ['task:T10'],
            'queued': [],
            'assigned': [],
          },
        ],
        'requirements': [
          {
            'id': 'R1',
            'title': '流程步骤与依赖界面',
            'status': 'open',
            'attention': 'failed',
            'rank': [1, 1, 'R1'],
            'stages': {
              'plan': {
                'state': 'running',
                'nodes': ['task:T10'],
              },
              'develop': {
                'state': 'partial',
                'nodes': ['task:T11', 'step:S2'],
              },
              'review': {'state': 'notRecorded', 'nodes': []},
              'verify': {
                'state': 'planned',
                'nodes': ['step:S3'],
              },
              'deliver': {
                'state': 'notApplicable',
                'nodes': ['step:S5'],
              },
              'other': {
                'state': 'assigned',
                'nodes': ['task:T99'],
              },
            },
            'next': ['step:S2', 'step:S3'],
            'batches': [],
            'branches': [],
            'rework': {'rounds': 1, 'reworks': 0, 'reworkTasks': 0, 'retries': 0, 'unknownChains': 0},
            'counts': {'tasks': 3, 'open': 2, 'done': 1, 'cancelled': 0, 'reworks': 0, 'reworkTasks': 0},
            'nodes': [
              {
                'id': 'task:T10',
                'kind': 'task',
                'taskId': 't-10',
                'taskCode': 'T10',
                'title': '方案调研',
                'requirementId': 'R1',
                'stage': 'plan',
                'stageName': '调研',
                'stageSource': 'explicit',
                'state': 'running',
                'status': 'running',
                'owner': {'memberId': 's_fe', 'name': '前端主力', 'agent': 'claude'},
              },
              {
                'id': 'task:T11',
                'kind': 'task',
                'taskId': 't-11',
                'taskCode': 'T11',
                'title': '协议模型扩展',
                'requirementId': 'R1',
                'stage': 'develop',
                'stageSource': 'explicit',
                'state': 'done',
                'status': 'done',
              },
              {
                'id': 'task:T99',
                'kind': 'task',
                'taskId': 't-99',
                'taskCode': 'T99',
                'title': '旧任务杂项',
                'requirementId': 'R1',
                'stage': 'other',
                'stageSource': 'notRecorded',
                'state': 'assigned',
                'status': 'running',
              },
              {
                'id': 'step:S2',
                'kind': 'step',
                'stepId': 'S2',
                'requirementId': 'R1',
                'stage': 'develop',
                'stageSource': 'explicit',
                'name': '界面渲染适配',
                'state': 'planned',
                'status': 'planned',
              },
              {
                'id': 'step:S3',
                'kind': 'step',
                'stepId': 'S3',
                'requirementId': 'R1',
                'stage': 'verify',
                'stageSource': 'explicit',
                'name': '安装测试',
                'state': 'planned',
                'status': 'planned',
              },
              {
                'id': 'step:S5',
                'kind': 'step',
                'stepId': 'S5',
                'requirementId': 'R1',
                'stage': 'deliver',
                'stageSource': 'explicit',
                'name': null,
                'state': 'notApplicable',
                'status': 'skipped',
              },
            ],
            'waitIds': [],
          },
          {
            'id': 'R2',
            'title': '后端步骤投影',
            'status': 'open',
            'attention': 'undispatched',
            'rank': [5, 2, 'R2'],
            'stages': {
              'plan': {'state': 'done', 'nodes': []},
              'develop': {'state': 'notRecorded', 'nodes': []},
              'review': {'state': 'notRecorded', 'nodes': []},
              'verify': {'state': 'notRecorded', 'nodes': []},
              'deliver': {'state': 'notRecorded', 'nodes': []},
              'other': {'state': 'none', 'nodes': []},
            },
            'batches': [],
            'branches': [],
            'rework': {'rounds': 0, 'reworks': 0, 'reworkTasks': 0, 'retries': 0, 'unknownChains': 0},
            'counts': {'tasks': 0, 'open': 0, 'done': 0, 'cancelled': 0, 'reworks': 0, 'reworkTasks': 0},
            'nodes': [],
            'waitIds': [],
          },
        ],
        'ended': {'count': 0, 'limit': 20, 'requirements': []},
        'unowned': {'count': 0, 'nodes': []},
        'dependencies': [
          {
            'id': 'L1',
            'kind': 'requires',
            'when': 'done',
            'before': 'task:T10',
            'beforeAnchor': 'task:T10',
            'beforeRef': 'task:T10',
            'beforeRequirementId': 'R1',
            'beforeState': 'running',
            'after': 'step:S2',
            'afterAnchor': 'step:S2',
            'afterRef': 'step:S2',
            'afterRequirementId': 'R1',
            'satisfied': false,
          },
          {
            'id': 'L2',
            'kind': 'requires',
            'when': 'merged',
            'before': 'requirement:R2',
            'beforeAnchor': 'requirement:R2',
            'beforeRef': 'requirement:R2',
            'beforeRequirementId': 'R2',
            'beforeState': 'open',
            'after': 'step:S3',
            'afterAnchor': 'step:S3',
            'afterRef': 'step:S3',
            'afterRequirementId': 'R1',
            'satisfied': false,
          },
          {
            'id': 'L3',
            'kind': 'requires',
            'when': 'passed',
            'before': null,
            'beforeAnchor': null,
            'beforeRef': null,
            'beforeRequirementId': null,
            'beforeState': null,
            'after': 'step:S3',
            'afterAnchor': 'step:S3',
            'afterRef': 'step:S3',
            'afterRequirementId': 'R1',
            'satisfied': null,
          },
          {
            'id': 'L4',
            'kind': 'requires',
            'when': 'done',
            'before': 'task:T11',
            'beforeAnchor': 'task:T11',
            'beforeRef': 'task:T11',
            'beforeRequirementId': 'R1',
            'beforeState': 'done',
            'after': 'task:T11',
            'afterAnchor': 'task:T11',
            'afterRef': 'task:T11',
            'afterRequirementId': 'R1',
            'satisfied': null,
          },
          {
            'id': 'L5',
            'kind': 'requires',
            'when': 'done',
            'before': null,
            'beforeAnchor': null,
            'beforeRef': 'step:S_cancelled',
            'beforeRequirementId': 'R1',
            'beforeState': 'cancelled',
            'after': 'step:S2',
            'afterAnchor': 'step:S2',
            'afterRef': 'step:S2',
            'afterRequirementId': 'R1',
            'satisfied': false,
          },
          {
            'id': 'L6',
            'kind': 'requires',
            'when': 'done',
            'before': 'requirement:R1',
            'beforeAnchor': 'requirement:R1',
            'beforeRef': 'requirement:R1',
            'beforeRequirementId': 'R1',
            'beforeState': 'open',
            'after': 'task:T10',
            'afterAnchor': 'task:T10',
            'afterRef': 'task:T10',
            'afterRequirementId': 'R1',
            'satisfied': null,
          },
          {
            'id': '',
            'kind': 'requires',
            'when': 'future_cond',
            'before': 'task:T10',
            'beforeAnchor': 'task:T10',
            'beforeRef': 'task:T10',
            'beforeRequirementId': 'R1',
            'beforeState': 'running',
            'after': 'step:S3',
            'afterAnchor': 'step:S3',
            'afterRef': 'step:S3',
            'afterRequirementId': 'R1',
            'satisfied': false,
          },
          {
            'id': '',
            'kind': 'requires',
            'when': 'done',
            'before': 'task:T11',
            'beforeAnchor': 'task:T11',
            'beforeRef': 'task:T11',
            'beforeRequirementId': 'R1',
            'beforeState': 'done',
            'after': 'step:S3',
            'afterAnchor': 'step:S3',
            'afterRef': 'step:S3',
            'afterRequirementId': 'R1',
            'satisfied': true,
          },
        ],
        'waits': [],
        'deliveries': [],
      };

      await _pumpFlow(tester, onGet: (_) => explicitJson, size: const Size(1280, 960), touch: false);

      // 1) explicit 階段不合併「方案 / 开发」，顯示完整五欄＋「其他」。
      expect(find.text('方案 / 开发'), findsNothing);
      expect(find.text('方案'), findsOneWidget);
      expect(find.text('开发'), findsOneWidget);
      expect(find.text('其他'), findsOneWidget);

      // 2) 原名「调研」、新狀態「部分完成」「已计划」「不适用」與收合列「下一步：…」均正確顯示。
      expect(find.text('调研'), findsOneWidget);
      expect(find.text('部分完成'), findsOneWidget);
      expect(find.text('已计划'), findsOneWidget);
      expect(find.text('不适用'), findsOneWidget);
      expect(find.text('下一步：开发 · S2 界面渲染适配（共 2 步）'), findsOneWidget);

      // 讀屏標籤列出原名、負責人與計畫步驟。
      expect(find.bySemanticsLabel('R1 方案（调研）：执行中 · 前端主力 T10'), findsOneWidget);
      expect(find.bySemanticsLabel('R1 整合验证：已计划 · S3 安装测试（已计划）'), findsOneWidget);

      // 3) 展開數據說明：不再寫「依赖未记录」，顯示「1 项任务未标注阶段」與「2 条依赖等待自身工作」。
      await tester.tap(find.byKey(const ValueKey('team-flow-gap-toggle')));
      await tester.pumpAndSettle();
      expect(find.textContaining('依赖未记录'), findsNothing);
      expect(find.textContaining('1 项任务未标注阶段'), findsOneWidget);
      expect(find.textContaining('2 条依赖等待自身工作'), findsOneWidget);

      // 4) 開啟「需要关注」篩選（隱藏 R2），展開 R1 查看「下一步」與「依赖关系」整句呈現：
      //    無「前置／后续」與「后解锁」，支援跨節點 selfDependency（L6 寫「依赖两端是同一项工作」「不计入」）、
      //    未知條件寫「满足条件」、缺 id 依賴不觸發重複 key 斷言。
      await tester.tap(find.textContaining('需要关注'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req:R2')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R1')));
      await tester.pumpAndSettle();
      expect(find.text('下一步：未记录'), findsNothing);
      expect(find.byKey(const ValueKey('flow-req-deps:R1')), findsOneWidget);
      expect(find.text('依赖关系（8）'), findsOneWidget);
      expect(find.text('本需求在等（8）'), findsOneWidget);
      expect(find.text('前置'), findsNothing);
      expect(find.text('后续'), findsNothing);
      expect(find.textContaining('后解锁'), findsNothing);
      expect(find.text('关联未知'), findsWidgets);
      expect(find.text('依赖两端是同一项工作'), findsNWidgets(2));
      expect(find.text('不计入'), findsNWidgets(2));
      expect(find.text('满足条件'), findsOneWidget);
      expect(find.text('前置已取消'), findsOneWidget);
      expect(find.bySemanticsLabel('S2 界面渲染适配 等待 T10 方案调研完成 · 未满足'), findsOneWidget);
      expect(find.bySemanticsLabel('T10 方案调研 与 R1 流程步骤与依赖界面 依赖两端是同一项工作 · 不计入'), findsOneWidget);
      // 兩端 anchor 相同（L4）與跨節點 selfDependency（L6）直接註明在節點上，不拆成等待箭頭；L5 null 落點不做連結。
      expect(find.byKey(const ValueKey('flow-node-self-dep:task:T11:L4')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-node-self-dep:task:T10:L6')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-dep-jump:L5:')), findsNothing);
      expect(find.text('不适用阶段：交付'), findsOneWidget);
      expect(find.text('计划步骤'), findsOneWidget);

      final jumpR2 = find.byKey(const ValueKey('flow-dep-jump:L2:R2'));
      expect(jumpR2, findsOneWidget);
      await tester.ensureVisible(jumpR2);
      await tester.tap(jumpR2);
      await tester.pumpAndSettle();
      // 跨需求依賴點擊定位：自動關閉「需要关注」篩選、展開 R2 並顯示「在等本需求（1）」與等的一方在前的整句。
      expect(find.byKey(const ValueKey('flow-req:R2')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-req-detail:R2')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-req-deps:R2')), findsOneWidget);
      expect(find.text('在等本需求（1）'), findsOneWidget);
      expect(find.bySemanticsLabel('R1 · S3 安装测试 等待 R2 后端步骤投影合入 · 未满足'), findsOneWidget);

      // 5) 搜尋原名「调研」與步驟名「安装测试」皆命中 R1。
      await tester.enterText(find.byKey(const ValueKey('team-flow-search')), '安装测试');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req:R1')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-req:R2')), findsNothing);
      await tester.enterText(find.byKey(const ValueKey('team-flow-search')), '调研');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req:R1')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-req:R2')), findsNothing);
      await tester.enterText(find.byKey(const ValueKey('team-flow-search')), '');
      await tester.pumpAndSettle();

      // 6) 手機版（390px）：收合卡片帶原名「方案（调研）」與「下一步（共 2 步）」，不適用不佔收合膠囊。
      await _pumpFlow(tester, onGet: (_) => explicitJson, size: const Size(390, 1200), touch: true);
      expect(find.text('方案（调研） · 执行中 · 前端主力 T10'), findsOneWidget);
      expect(find.text('整合验证 · 已计划 · 安装测试'), findsOneWidget);
      expect(find.textContaining('交付 · 不适用'), findsNothing);
      expect(find.text('下一步：开发 · S2 界面渲染适配（共 2 步）'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('真接口 steps.json 元件渲染：阶段原名、步骤、下一步、L10 挂在 T48、跨需求 L7 跳转、L9 关联未知与手机卡片', (tester) async {
      final stepsJson = _loadFixture('steps.json');
      final openedNodes = <String>[];
      await _pumpFlow(
        tester,
        onGet: (_) => stepsJson,
        openedNodes: openedNodes,
        size: const Size(1280, 960),
        touch: false,
      );

      // 1) 完整五欄＋「其他」，不合併「方案 / 开发」；原名（移植、复现）顯示且已取消 T54 原名「上传」與 verify 衍生名稱皆不顯示。
      expect(find.text('方案 / 开发'), findsNothing);
      expect(find.text('方案'), findsOneWidget);
      expect(find.text('开发'), findsOneWidget);
      expect(find.text('其他'), findsOneWidget);
      expect(find.text('移植'), findsOneWidget);
      expect(find.text('复现'), findsOneWidget);
      expect(find.text('上传'), findsNothing);
      expect(find.text('Flutter 相关测试'), findsNothing);
      expect(find.text('不适用'), findsOneWidget);
      expect(find.text('下一步：整合验证 · S2 安装测试（共 2 步）'), findsOneWidget);
      expect(find.text('下一步：整合验证 · S9 弱网回归'), findsOneWidget);

      // 讀屏標籤含原名、負責人與計畫步驟。
      expect(find.bySemanticsLabel(RegExp('^R1 开发（移植）：执行中')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('^R3 方案（复现）：已完成')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('^R1 整合验证：尚未启动 · S2 安装测试（已计划）')), findsOneWidget);

      // 2) 展開 R3：檢驗 L10 整句讀屏寫「S9 弱网回归 等待 S8 复审断线恢复完成 · 未满足」、點擊打開落點 task:T48、
      //    節點 T48 帶「S9 弱网回归 等待 S8 完成 · 未满足」；點擊跨需求依賴 L7（R2 私有版发布）跳轉並展開 R2。
      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R3')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req-deps:R3')), findsOneWidget);
      expect(find.text('本需求在等（4）'), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-dep:L10')), findsOneWidget);
      expect(find.bySemanticsLabel('S9 弱网回归 等待 S8 复审断线恢复完成 · 未满足'), findsOneWidget);
      expect(find.bySemanticsLabel('R3 会话断线恢复 等待 R2 私有版发布合入 · 未满足'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('flow-node:task:T48')),
          matching: find.textContaining('S9 弱网回归 等待 S8 完成 · 未满足'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: find.byKey(const ValueKey('flow-node:step:S8')), matching: find.textContaining('S9 弱网回归')),
        findsNothing,
      );

      final jumpT48 = find.byKey(const ValueKey('flow-dep-jump:L10:task:T48'));
      expect(jumpT48, findsOneWidget);
      await tester.ensureVisible(jumpT48);
      await tester.tap(jumpT48);
      await tester.pump();
      expect(openedNodes, ['task:T48']);

      final jumpR2 = find.byKey(const ValueKey('flow-dep-jump:L7:R2'));
      expect(jumpR2, findsOneWidget);
      await tester.ensureVisible(jumpR2);
      await tester.tap(jumpR2);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req-detail:R2')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-dep:L2')), findsOneWidget);
      expect(find.text('本需求在等（1）'), findsOneWidget);
      expect(find.text('在等本需求（1）'), findsOneWidget);
      expect(find.bySemanticsLabel('R3 会话断线恢复 等待 R2 私有版发布合入 · 未满足'), findsWidgets);
      expect(find.text('不适用阶段：审查'), findsOneWidget);

      // 3) 展開 R1：檢驗 L9 整句顯示「关联未知」與「作出决定」。
      final toggleR1 = find.byKey(const ValueKey('flow-req-toggle:R1'));
      await tester.ensureVisible(toggleR1);
      await tester.tap(toggleR1);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-dep:L9')), findsOneWidget);
      expect(find.bySemanticsLabel('S2 安装测试 等待的决定已无法读取 · 关联未知'), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('flow-dep:L9')), matching: find.text('关联未知')), findsWidgets);

      // 4) 手機版（390px）：收合卡片帶原名、步驟與下一步；R2 交付略過已取消 T54，顯示「交付 · 尚未启动 · 上传签名包」。
      await _pumpFlow(tester, onGet: (_) => stepsJson, size: const Size(390, 1400), touch: true);
      expect(find.textContaining('开发（移植） · 执行中'), findsOneWidget);
      expect(find.textContaining('方案（复现） · 已完成'), findsOneWidget);
      expect(find.text('整合验证 · 尚未启动 · 安装测试'), findsOneWidget);
      expect(find.text('交付 · 尚未启动 · 上传签名包'), findsOneWidget);
      expect(find.textContaining('阿宁 T54'), findsNothing);
      expect(find.text('下一步：整合验证 · S2 安装测试（共 2 步）'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('共同等待與頁內直接選擇（協議第 4、11、15、17 節）', () {
    Map<String, dynamic> sharedWaitJson({
      String decisions = 'sharedWait',
      bool resolved = false,
      bool includeApproval = false,
      int revision = 10,
    }) => {
      'schema': 1,
      'teamId': 'team-waits',
      'revision': revision,
      'lastSeq': revision,
      'asOf': 1797472800000 + revision,
      'digest': 'sha256:waits-$revision-$resolved-$decisions',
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
        'decisions': decisions,
      },
      'access': {'scope': 'team', 'hiddenCount': 0},
      'summary': {
        'openRequirements': 2,
        'executingMembers': 0,
        'queuedMembers': 0,
        'userPending': {
          'items': (resolved ? 0 : 1) + (includeApproval ? 1 : 0),
          'targets': (resolved ? 0 : 2) + (includeApproval ? 1 : 0),
          'unknownTargets': 0,
        },
        'failures': 0,
        'attentionRequirements': resolved ? 0 : 2,
        'unownedTasks': 0,
      },
      'members': [
        {'memberId': 'sess-lead', 'name': '统筹', 'agent': 'claude', 'role': 'leader', 'state': 'idle'},
      ],
      'requirements': [
        {
          'id': 'R1',
          'title': 'Windows 安装器',
          'status': 'open',
          'attention': resolved ? 'undispatched' : 'userPending',
          'rank': [resolved ? 5 : 0, 1, 'R1'],
          'stages': {
            'verify': {
              'state': resolved ? 'planned' : 'waiting',
              'nodes': ['step:S2', 'step:S4'],
            },
          },
          'next': ['step:S2', 'step:S4'],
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
            {
              'id': 'step:S4',
              'kind': 'step',
              'stepId': 'S4',
              'name': '签名验证',
              'requirementId': 'R1',
              'stage': 'verify',
              'stageSource': 'explicit',
              'state': 'planned',
            },
          ],
          'waitIds': resolved ? [] : ['wait:D1'],
        },
        {
          'id': 'R2',
          'title': '私有版发布',
          'status': 'open',
          'attention': resolved ? 'undispatched' : 'userPending',
          'rank': [resolved ? 5 : 0, 2, 'R2'],
          'stages': {
            'deliver': {
              'state': resolved ? 'planned' : 'waiting',
              'nodes': ['step:S7'],
            },
          },
          'next': ['step:S7'],
          'nodes': [
            {
              'id': 'step:S7',
              'kind': 'step',
              'stepId': 'S7',
              'name': '上传安装包',
              'requirementId': 'R2',
              'stage': 'deliver',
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
        {
          'id': 'L8',
          'kind': 'requires',
          'when': 'done',
          'before': 'step:S2',
          'beforeAnchor': 'step:S2',
          'beforeRef': 'step:S2',
          'beforeRequirementId': 'R1',
          'beforeState': resolved ? 'planned' : 'waiting',
          'after': 'step:S4',
          'afterAnchor': 'step:S4',
          'afterRef': 'step:S4',
          'afterRequirementId': 'R1',
          'satisfied': false,
        },
      ],
      'waits': [
        if (!resolved)
          {
            'id': 'wait:D1',
            'waitId': 'D1',
            'kind': 'shared',
            'watchdogKind': null,
            'source': {'sessionId': 'sess-lead', 'role': 'leader'},
            'reason': '需要支持 Windows 10 吗？',
            'detail': '选择只影响测试范围，不会直接发布。',
            'since': 1797471420000,
            'userPending': true,
            'options': [
              {'id': 'o1', 'label': 'Windows 10 和 11', 'description': '覆盖两代系统'},
              {'id': 'o2', 'label': '仅 Windows 11', 'description': null},
            ],
            'targets': [
              {'requirementId': 'R1', 'nodeId': 'step:S2', 'impact': 'direct'},
              {'requirementId': 'R2', 'nodeId': 'step:S7', 'impact': 'direct'},
              {
                'requirementId': 'R1',
                'nodeId': 'step:S4',
                'impact': 'potential',
                'via': ['L8'],
              },
            ],
            'targetsKnown': true,
            'related': [],
            'action': {'kind': 'resolveWait', 'path': '/teams/team-waits/waits/D1/resolve', 'revision': 1},
            'state': 'open',
            'revision': 1,
          },
        if (includeApproval)
          {
            'id': 'approval:ap-9',
            'kind': 'approval',
            'source': {'sessionId': 'sess-1', 'role': 'member', 'approvalId': 'ap-9', 'seq': 42},
            'reason': '执行发布脚本',
            'tool': 'Bash',
            'since': 1797472000000,
            'userPending': true,
            'options': [],
            'targets': [
              {'requirementId': 'R2', 'nodeId': 'step:S7', 'impact': 'direct'},
            ],
            'targetsKnown': true,
            'related': [],
            'action': {'kind': 'locate', 'sessionId': 'sess-1', 'seq': 42},
            'state': 'open',
          },
      ],
      'deliveries': [],
    };

    testWidgets('共同等待計 1 件、決策面板列直接與潛在影響、依賴整句點擊開啟面板、送出中防連點並依新快照收尾', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var resolved = false;
      var rev = 10;
      final postCalls = <(String, Object?)>[];
      Completer<Map<String, dynamic>>? postCompleter;

      final api = _SharedWaitApi(
        onGet: (_) async => sharedWaitJson(resolved: resolved, revision: rev, includeApproval: true),
        onPost: (path, body) {
          postCalls.add((path, body));
          postCompleter = Completer<Map<String, dynamic>>();
          return postCompleter!.future;
        },
      );
      var reqNum = 0;
      final controller = TeamFlowController(
        api: api,
        teamId: 'team-waits',
        controlContext: () => (page: 'page-a', ownerKey: 'owner-a'),
        requestIdGenerator: () => 'req-fixed-${++reqNum}',
      );
      addTearDown(controller.dispose);
      final locatedWaits = <FlowWait>[];

      await tester.pumpWidget(
        _host(TeamFlowView(controller: controller, visible: true, onLocateWait: locatedWaits.add)),
      );
      await tester.pumpAndSettle();

      // 頂部計件：1 件共同等待 + 1 件審批 = 2 件；共同等待條含直接影響與「另有 1 项潜在影响」。
      expect(find.text('共同等待 D1'), findsOneWidget);
      expect(find.text('另有 1 项潜在影响'), findsOneWidget);

      // 審批照舊只定位，不顯示選擇按鈕。
      await tester.tap(find.byKey(const ValueKey('flow-wait-action:approval:ap-9')));
      await tester.pump();
      expect(locatedWaits.map((w) => w.id), ['approval:ap-9']);
      expect(find.byKey(const ValueKey('team-flow-decision-panel:approval:ap-9')), findsNothing);

      // 展開 R1：依賴寫整句「S2 安装测试 等待 D1 作出决定 · 未满足」，點擊 D1 開啟決策面板。
      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R1')));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('S2 安装测试 等待 D1 作出决定 · 未满足'), findsOneWidget);
      final depJumpWait = find.byKey(const ValueKey('flow-dep-jump:L1:wait:D1'));
      expect(depJumpWait, findsOneWidget);
      await tester.tap(depJumpWait);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('team-flow-decision-panel:wait:D1')), findsOneWidget);
      expect(find.text('选择只影响测试范围，不会直接发布。'), findsOneWidget);
      expect(find.text('直接影响（2 项）'), findsOneWidget);
      expect(find.text('间接影响（1 项 · 潜在）'), findsOneWidget);
      expect(find.text('不计入待决定件数，不表示当前已停工'), findsOneWidget);
      expect(find.textContaining('经 L8'), findsOneWidget);

      // 點擊選項 o1：送出中防連點，連按兩次只送 1 次 POST，本文帶 optionId、revision、requestId、page、ownerKey。
      final opt1 = find.byKey(const ValueKey('flow-wait-option:wait:D1:o1'));
      await tester.tap(opt1);
      await tester.pump();
      expect(postCalls.length, 1);
      expect(find.text('Windows 10 和 11（正在提交…）'), findsOneWidget);
      await tester.tap(opt1);
      await tester.pump();
      expect(postCalls.length, 1);

      expect(postCalls.single.$1, '/teams/team-waits/waits/D1/resolve');
      expect(postCalls.single.$2, {
        'optionId': 'o1',
        'revision': 1,
        'requestId': 'req-fixed-1',
        'page': 'page-a',
        'ownerKey': 'owner-a',
      });

      // 完成 200 回應並更新快照：等待移出、保留成功提示、依賴改為「已满足」、步驟回到「已计划」（非「执行中」）。
      resolved = true;
      rev = 11;
      postCompleter!.complete({
        'ok': true,
        'wait': {
          'id': 'wait:D1',
          'waitId': 'D1',
          'state': 'resolved',
          'revision': 2,
          'resolution': {'optionId': 'o1', 'label': 'Windows 10 和 11', 'via': 'page'},
        },
        'flowRevision': 11,
      });
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('team-flow-decision-panel:wait:D1')), findsNothing);
      expect(find.byKey(const ValueKey('team-flow-wait-feedback')), findsOneWidget);
      expect(find.text('已选择「Windows 10 和 11」，已通知统筹'), findsOneWidget);
      expect(find.bySemanticsLabel('已选择「Windows 10 和 11」，已通知统筹'), findsOneWidget);
      expect(find.bySemanticsLabel('S2 安装测试 等待 D1 作出决定 · 已满足'), findsOneWidget);
      expect(
        find.descendant(of: find.byKey(const ValueKey('flow-node:step:S2')), matching: find.text('已计划')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: find.byKey(const ValueKey('flow-node:step:S2')), matching: find.text('执行中')),
        findsNothing,
      );
    });

    testWidgets('網路失敗重試沿用同一 requestId，改選其他選項換新 requestId；409 衝突重取並提示已由其他设备处理', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var resolved = false;
      var rev = 10;
      var attempt = 0;
      final sentReqIds = <String>[];
      final sentOptionIds = <String>[];

      final api = _SharedWaitApi(
        onGet: (_) async => sharedWaitJson(resolved: resolved, revision: rev),
        onPost: (path, body) async {
          attempt++;
          final map = body as Map<String, Object?>;
          sentReqIds.add(map['requestId'] as String);
          sentOptionIds.add(map['optionId'] as String);
          if (attempt == 1) {
            throw const ApiError.unreachable();
          }
          if (attempt == 2) {
            throw const ApiError.unreachable();
          }
          // 第 3 次改選 o2 時模擬已被另一台處理（409 wait_conflict）。
          resolved = true;
          rev = 11;
          throw const ApiError('等待已处理', 409, {
            'error': '等待已处理',
            'code': 'wait_conflict',
            'wait': {
              'id': 'wait:D1',
              'waitId': 'D1',
              'state': 'resolved',
              'revision': 2,
              'resolution': {'optionId': 'o1', 'label': 'Windows 10 和 11', 'via': 'page'},
            },
          });
        },
      );
      var reqNum = 0;
      final controller = TeamFlowController(
        api: api,
        teamId: 'team-waits',
        requestIdGenerator: () => 'req-retry-${++reqNum}',
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(_host(TeamFlowView(controller: controller, visible: true)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('flow-wait-action:wait:D1')));
      await tester.pumpAndSettle();

      // 第一次點 o1 網路失敗 → 顯示重試；點擊重試沿用同一個 requestId。
      await tester.tap(find.byKey(const ValueKey('flow-wait-option:wait:D1:o1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-decision-retry-bar:wait:D1')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('flow-wait-feedback-retry')));
      await tester.pumpAndSettle();
      expect(sentReqIds, ['req-retry-1', 'req-retry-1']);
      expect(sentOptionIds, ['o1', 'o1']);

      // 改點 o2 → 使用新 requestId，回 409 wait_conflict 後重取快照並顯示「已由其他设备处理」。
      await tester.tap(find.byKey(const ValueKey('flow-wait-option:wait:D1:o2')));
      await tester.pumpAndSettle();
      expect(sentReqIds, ['req-retry-1', 'req-retry-1', 'req-retry-2']);
      expect(find.byKey(const ValueKey('team-flow-decision-panel:wait:D1')), findsNothing);
      expect(find.text('D1 已由其他设备处理（Windows 10 和 11），已刷新最新状态'), findsOneWidget);
    });

    testWidgets('無統籌輸入權時停用選項按鈕並提示切換控制權；decisions == locate 時只查看與定位，不顯示提交按鈕', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var posts = 0;
      var takeControlClicks = 0;
      final api = _SharedWaitApi(
        onGet: (_) async => sharedWaitJson(decisions: 'sharedWait'),
        onPost: (_, _) async {
          posts++;
          return {'ok': true};
        },
      );
      final controller = TeamFlowController(api: api, teamId: 'team-waits');
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        _host(
          TeamFlowView(
            controller: controller,
            visible: true,
            leaderControlAvailable: false,
            onTakeLeaderControl: () => takeControlClicks++,
          ),
          touch: true,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('flow-wait-action:wait:D1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-decision-no-control:wait:D1')), findsOneWidget);
      expect(find.text('当前设备未持有统筹输入权，请先切换到这台后再选择'), findsOneWidget);

      // 點擊已停用的選項按鈕不觸發任何 POST；點擊「切换到这台」觸發回呼。
      await tester.tap(find.byKey(const ValueKey('flow-wait-option:wait:D1:o1')));
      await tester.pump();
      expect(posts, 0);

      await tester.tap(find.text('切换到这台'));
      await tester.pump();
      expect(takeControlClicks, 1);
      expect(tester.takeException(), isNull);

      // decisions == 'locate'：只查看與定位，不顯示任何可點擊的選項提交鈕。
      final locateApi = _SharedWaitApi(
        onGet: (_) async => sharedWaitJson(decisions: 'locate'),
        onPost: (_, _) async => throw StateError('locate mode must not post'),
      );
      final locateCtrl = TeamFlowController(api: locateApi, teamId: 'team-waits');
      addTearDown(locateCtrl.dispose);

      await tester.pumpWidget(
        _host(TeamFlowView(controller: locateCtrl, visible: true), brightness: Brightness.dark, touch: true),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('flow-wait-action:wait:D1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-decision-locate-only:wait:D1')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-wait-option:wait:D1:o1')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('審查對象與受阻原因分類渲染（協議第 18、19 節）', () {
    Map<String, dynamic> reviewBlockedViewJson({bool reviewTargets = true, bool blockedReasons = true}) => {
      'schema': 1,
      'teamId': 'team-rb',
      'revision': 40,
      'lastSeq': 40,
      'asOf': 1797485000000,
      'digest': 'sha256:rb-$reviewTargets-$blockedReasons',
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
        'explicitDependencies': false,
        'sharedWaits': false,
        'deliveryRecords': false,
        'decisions': 'locate',
        if (reviewTargets) 'reviewTargets': true,
        if (blockedReasons) 'blockedReasons': true,
      },
      'access': {'scope': 'team', 'hiddenCount': 0},
      'summary': {
        'openRequirements': 2,
        'executingMembers': 1,
        'queuedMembers': 1,
        'userPending': {'items': blockedReasons ? 1 : 0, 'targets': blockedReasons ? 1 : 0, 'unknownTargets': 0},
        'failures': 0,
        'attentionRequirements': 2,
        'unownedTasks': 0,
        if (blockedReasons) 'blocked': {'explicit': 2, 'unclassified': 1, 'waitingUser': 1},
      },
      'members': [
        {
          'memberId': 'm1',
          'name': '阿宁',
          'agent': 'claude',
          'role': 'member',
          'state': 'idle',
          'queued': ['task:T48'],
        },
        {
          'memberId': 'm2',
          'name': '小禾',
          'agent': 'codex',
          'role': 'member',
          'state': 'executing',
          'executing': ['task:T50'],
        },
      ],
      'requirements': [
        {
          'id': 'R1',
          'title': '重連審查與使用者受阻',
          'status': 'open',
          'attention': blockedReasons ? 'userPending' : 'blocked',
          'rank': [blockedReasons ? 0 : 2, 1, 'R1'],
          'stages': {
            'develop': {
              'state': 'blocked',
              'nodes': ['task:T47'],
            },
            'review': {
              'state': 'running',
              'nodes': ['task:T48', 'task:T50', 'task:T51'],
            },
          },
          'nodes': [
            {
              'id': 'task:T47',
              'kind': 'task',
              'taskId': 'id-47',
              'taskCode': 'T47',
              'title': '斷線續傳修復',
              'requirementId': 'R1',
              'stage': 'develop',
              'stageSource': 'explicit',
              'state': 'blocked',
              'owner': {'memberId': 'm2', 'name': '小禾', 'agent': 'codex'},
              'waitIds': ['blocked:T47'],
            },
            {
              'id': 'task:T48',
              'kind': 'task',
              'taskId': 'id-48',
              'taskCode': 'T48',
              'title': '複審斷線續傳',
              'requirementId': 'R1',
              'stage': 'review',
              'stageSource': 'explicit',
              'state': 'queued',
              'owner': {'memberId': 'm1', 'name': '阿宁', 'agent': 'claude'},
              'reviewOf': 'task:T47',
              'reviewOfCode': 'T47',
              'reviewTargetSource': 'recorded',
            },
            {
              'id': 'task:T50',
              'kind': 'task',
              'taskId': 'id-50',
              'taskCode': 'T50',
              'title': '審查舊任務',
              'requirementId': 'R1',
              'stage': 'review',
              'stageSource': 'explicit',
              'state': 'running',
              'owner': {'memberId': 'm2', 'name': '小禾', 'agent': 'codex'},
              'reviewOfCode': 'T12',
              'reviewTargetSource': 'outsideSnapshot',
            },
            {
              'id': 'task:T51',
              'kind': 'task',
              'taskId': 'id-51',
              'taskCode': 'T51',
              'title': '審查失效目標',
              'requirementId': 'R1',
              'stage': 'review',
              'stageSource': 'explicit',
              'state': 'assigned',
              'reviewTargetSource': 'unknown',
            },
          ],
          'waitIds': ['blocked:T47'],
        },
        {
          'id': 'R2',
          'title': '統籌與未分類受阻',
          'status': 'open',
          'attention': 'blocked',
          'rank': [2, 2, 'R2'],
          'stages': {
            'develop': {
              'state': 'blocked',
              'nodes': ['task:T60'],
            },
          },
          'nodes': [
            {
              'id': 'task:T60',
              'kind': 'task',
              'taskId': 'id-60',
              'taskCode': 'T60',
              'title': '打包驗證腳本',
              'requirementId': 'R2',
              'stage': 'develop',
              'stageSource': 'explicit',
              'state': 'blocked',
              'waitIds': ['blocked:T61', 'blocked:T65'],
            },
          ],
          'waitIds': ['blocked:T61', 'blocked:T65'],
        },
      ],
      'ended': {'count': 0, 'limit': 20, 'requirements': []},
      'unowned': {'count': 0, 'nodes': []},
      'dependencies': [],
      'waits': [
        {
          'id': 'blocked:T47',
          'kind': 'blocked',
          'waitingOn': 'user',
          'reason': '需要用户确认证书密码',
          'since': 1797484000000,
          'userPending': blockedReasons,
          'targets': [
            {'requirementId': 'R1', 'nodeId': 'task:T47', 'impact': 'direct'},
          ],
          'targetsKnown': true,
          'action': {'kind': 'locate', 'sessionId': 'm2', 'seq': 15},
          'state': 'open',
        },
        {
          'id': 'blocked:T61',
          'kind': 'blocked',
          'waitingOn': 'leader',
          'reason': '等统筹确认方案',
          'since': 1797484100000,
          'userPending': false,
          'targets': [
            {'requirementId': 'R2', 'nodeId': 'task:T60', 'impact': 'direct'},
          ],
          'targetsKnown': true,
          'state': 'open',
        },
        {
          'id': 'blocked:T65',
          'kind': 'blocked',
          'reason': '旧版未分类阻塞',
          'since': 1797484200000,
          'userPending': false,
          'targets': [
            {'requirementId': 'R2', 'nodeId': 'task:T60', 'impact': 'direct'},
          ],
          'targetsKnown': true,
          'state': 'open',
        },
      ],
      'deliveries': [],
    };

    testWidgets('開啟 reviewTargets 與 blockedReasons：審查欄與節點可點擊定位被審任務，受阻分類與頂部摘要一致', (tester) async {
      final openedNodes = <String>[];
      final locatedWaits = <FlowWait>[];
      await _pumpFlow(
        tester,
        onGet: (_) => reviewBlockedViewJson(reviewTargets: true, blockedReasons: true),
        openedNodes: openedNodes,
        locatedWaits: locatedWaits,
      );

      // 頂部摘要照 summary.blocked 呈現「受阻 2 件（未分类 1 件 · 等待用户 1 件已计入待你决定）」。
      expect(find.byKey(const ValueKey('flow-stat:blocked')), findsOneWidget);
      expect(
        find.descendant(of: find.byKey(const ValueKey('flow-stat:blocked')), matching: find.text('2 件')),
        findsOneWidget,
      );
      expect(find.textContaining('未分类 1 件 · 等待用户 1 件已计入待你决定'), findsOneWidget);

      // 全域「待你决定」橫條只含 waitingOn == user 的受阻項（受阻 · 等待用户），且僅提供定位。
      expect(find.byKey(const ValueKey('flow-wait:blocked:T47')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-wait:blocked:T61')), findsNothing);
      expect(find.byKey(const ValueKey('flow-wait:blocked:T65')), findsNothing);
      expect(find.text('受阻 · 等待用户'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('flow-wait-action:blocked:T47')));
      await tester.pump();
      expect(locatedWaits.map((w) => w.id), ['blocked:T47']);

      // 需求列受阻標籤依 waitingOn 寫「受阻 · 等待统筹」與「受阻 · 原因未分类」。
      expect(find.textContaining('受阻 · 等待统筹 · 等统筹确认方案'), findsOneWidget);
      expect(find.textContaining('受阻 · 原因未分类 · 旧版未分类阻塞'), findsOneWidget);

      // 電腦審查欄列審查任務（狀態＋審查對象）。
      expect(find.textContaining('小禾 · T50 · 审查 T12'), findsOneWidget);
      expect(find.textContaining('阿宁 · T48 · 审查 T47（排队）'), findsOneWidget);

      // 展開 R1：T48 的「审查 T47」可點擊定位 task:T47；T50「审查 T12」不可定位；T51「审查：关联未知」不可定位。
      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R1')));
      await tester.pumpAndSettle();

      final target48 = find.byKey(const ValueKey('flow-node-review-target:task:T48'));
      final target50 = find.byKey(const ValueKey('flow-node-review-target:task:T50'));
      final target51 = find.byKey(const ValueKey('flow-node-review-target:task:T51'));
      expect(target48, findsOneWidget);
      expect(target50, findsOneWidget);
      expect(target51, findsOneWidget);
      expect(find.descendant(of: target51, matching: find.text('审查：关联未知')), findsOneWidget);

      await tester.ensureVisible(target48);
      await tester.tap(target48);
      await tester.pump();
      expect(openedNodes, ['task:T47']);
      expect(find.descendant(of: target48, matching: find.bySemanticsLabel('定位被审任务 T47')), findsOneWidget);

      // outsideSnapshot（T50）與 unknown（T51）僅顯示純文字標籤、不包成可點連結，點下去不定位到 T12。
      expect(find.descendant(of: target50, matching: find.bySemanticsLabel(RegExp('定位被审任务'))), findsNothing);
      expect(find.descendant(of: target51, matching: find.bySemanticsLabel(RegExp('定位被审任务'))), findsNothing);
      expect(find.descendant(of: target50, matching: find.text('审查 T12')), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
    });

    testWidgets('省略 reviewTargets 與 blockedReasons 旗標時畫面維持原樣，手機窄屏無溢位', (tester) async {
      await _pumpFlow(
        tester,
        onGet: (_) => reviewBlockedViewJson(reviewTargets: false, blockedReasons: false),
        size: const Size(390, 844),
        touch: true,
      );
      expect(find.byKey(const ValueKey('flow-stat:blocked')), findsNothing);
      expect(find.byKey(const ValueKey('team-flow-alerts')), findsNothing);
      expect(find.textContaining('任务受阻 · 等统筹确认方案'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-node-review-target:task:T48')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('驗證輪次與交付記錄介面', () {
    Map<String, dynamic> verifyDeliveryViewJson({bool batchRound = true, bool deliveryRecords = true}) => {
      'schema': 1,
      'teamId': 'team-vd-ui',
      'revision': 60,
      'lastSeq': 60,
      'asOf': 1797500000000,
      'digest': 'sha256:vd-ui-$batchRound-$deliveryRecords',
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
        'verifyMatch': batchRound ? 'batchRound' : 'integratingWindow',
        'explicitDependencies': false,
        'sharedWaits': false,
        'deliveryRecords': deliveryRecords,
        'decisions': 'none',
      },
      'access': {'scope': 'team', 'hiddenCount': 0},
      'summary': {
        'openRequirements': 3,
        'executingMembers': 0,
        'queuedMembers': 0,
        'userPending': {'items': 0, 'targets': 0, 'unknownTargets': 0},
        'failures': 0,
        'attentionRequirements': 0,
        'unownedTasks': 0,
      },
      'members': [],
      'requirements': [
        {
          'id': 'R12',
          'title': 'Windows 端支持',
          'status': 'open',
          'attention': 'settled',
          'rank': [6, 12, 'R12'],
          'stages': {
            'plan': {'state': 'done', 'nodes': []},
            'develop': {'state': 'done', 'nodes': []},
            'review': {'state': 'done', 'nodes': []},
            'verify': {
              'state': 'passed',
              'passed': 2,
              'failed': 0,
              'nodes': ['verify:B7:job-2'],
            },
            'deliver': {'state': 'done', 'nodes': []},
            'other': {'state': 'none', 'nodes': []},
          },
          'batches': [
            {
              'id': 'B7',
              'title': 'Windows 内核与客户端',
              'status': 'merged',
              'current': false,
              'home': true,
              'mergedCommit': 'a1b2c3d',
              'verify': {
                'state': 'passed',
                'match': batchRound ? 'batchRound' : 'integratingWindow',
                if (batchRound) 'round': 2,
                'snapshot': 'abc1234567',
                'passed': 2,
                'total': 2,
                'active': 0,
                'failed': 0,
                'interrupted': 0,
                'nodes': ['verify:B7:job-2'],
                if (batchRound)
                  'history': [
                    {
                      'jobId': 'job-1',
                      'name': '后端测试',
                      'round': 1,
                      'status': 'failed',
                      'snapshot': 'deadbeef00',
                      'queuedAt': 1797490000000,
                      'endedAt': 1797490500000,
                    },
                    {
                      'jobId': 'job-0',
                      'name': '前端测试',
                      'round': 1,
                      'status': 'interrupted',
                      'snapshot': 'deadbeef00',
                      'queuedAt': 1797489000000,
                      'endedAt': 1797489500000,
                    },
                  ],
              },
            },
          ],
          'nodes': [
            {
              'id': 'verify:B7:job-2',
              'kind': 'verify',
              'jobId': 'job-2',
              'name': '全量测试',
              'requirementId': 'R12',
              'batchId': 'B7',
              'stage': 'verify',
              'stageSource': 'derived',
              'match': batchRound ? 'batchRound' : 'integratingWindow',
              if (batchRound) 'round': 2,
              'state': 'done',
              'status': 'passed',
              'snapshot': 'abc1234567',
            },
          ],
          if (deliveryRecords)
            'milestones': {
              'tasks': {'state': 'done', 'done': 3, 'total': 3, 'at': 1797491000000},
              'merged': {
                'state': 'done',
                'batches': ['B7'],
                'at': 1797492000000,
              },
              'closed': {'state': 'open', 'at': null},
              'delivered': {
                'state': 'recorded',
                'records': ['DL2'],
                'at': 1797493000000,
              },
            },
        },
        {
          'id': 'R13',
          'title': '整合中本轮尚未验证',
          'status': 'open',
          'attention': 'settled',
          'rank': [6, 13, 'R13'],
          'stages': {
            'plan': {'state': 'done', 'nodes': []},
            'develop': {'state': 'done', 'nodes': []},
            'review': {'state': 'done', 'nodes': []},
            'verify': {'state': 'notStarted', 'nodes': []},
            'deliver': {'state': 'done', 'nodes': []},
            'other': {'state': 'none', 'nodes': []},
          },
          'batches': [
            {
              'id': 'B8',
              'title': '二次整合批次',
              'status': 'integrating',
              'current': true,
              'home': true,
              'verify': {
                'state': 'notStarted',
                'match': batchRound ? 'batchRound' : 'integratingWindow',
                if (batchRound) 'round': 2,
                'passed': 0,
                'total': 0,
                'active': 0,
                'failed': 0,
                'interrupted': 0,
                'nodes': [],
                if (batchRound)
                  'history': [
                    {'jobId': 'job-b8-r1', 'name': '后端测试', 'round': 1, 'status': 'passed', 'snapshot': 'cafe1234'},
                  ],
              },
            },
          ],
          'nodes': [
            {
              'id': 'task:T80',
              'kind': 'task',
              'taskId': 't80',
              'taskCode': 'T80',
              'title': '二次整合任务',
              'requirementId': 'R13',
              'batchId': 'B8',
              'stage': 'develop',
              'stageSource': 'explicit',
              'state': 'done',
            },
          ],
          if (deliveryRecords)
            'milestones': {
              'tasks': {'state': 'done', 'done': 1, 'total': 1, 'at': 1797491000000},
              'merged': {
                'state': 'done',
                'batches': ['B8'],
                'at': 1797492000000,
              },
              'closed': {'state': 'open', 'at': null},
              'delivered': {'state': 'notRecorded', 'records': [], 'at': null},
            },
        },
        {
          'id': 'R14',
          'title': '验证记录已清除',
          'status': 'open',
          'attention': 'settled',
          'rank': [6, 14, 'R14'],
          'stages': {
            'plan': {'state': 'done', 'nodes': []},
            'develop': {'state': 'done', 'nodes': []},
            'review': {'state': 'done', 'nodes': []},
            'verify': {'state': 'expired', 'nodes': []},
            'deliver': {'state': 'done', 'nodes': []},
            'other': {'state': 'none', 'nodes': []},
          },
          'batches': [
            {
              'id': 'B9',
              'title': '旧整合批次',
              'status': 'merged',
              'current': false,
              'home': true,
              'verify': {
                'state': 'expired',
                'match': batchRound ? 'batchRound' : 'integratingWindow',
                if (batchRound) 'round': 3,
                'passed': 0,
                'total': 0,
                'active': 0,
                'failed': 0,
                'interrupted': 0,
                'nodes': [],
              },
            },
          ],
          'nodes': [
            {
              'id': 'task:T81',
              'kind': 'task',
              'taskId': 't81',
              'taskCode': 'T81',
              'title': '已完成任务',
              'requirementId': 'R14',
              'batchId': 'B9',
              'stage': 'develop',
              'stageSource': 'explicit',
              'state': 'done',
            },
          ],
        },
      ],
      'ended': {
        'count': 1,
        'limit': 20,
        'requirements': [
          {
            'id': 'R9',
            'title': '旧版已关闭需求',
            'status': 'done',
            'finishedAt': 1797480000000,
            'counts': {'tasks': 2, 'open': 0, 'done': 2, 'cancelled': 0, 'reworks': 0, 'reworkTasks': 0},
            'merged': [
              {'batchId': 'B5', 'mergedCommit': '9f8e7d6', 'endedAt': 1797479000000},
            ],
            if (deliveryRecords)
              'milestones': {
                'tasks': {'state': 'done', 'done': 2, 'total': 2, 'at': 1797478000000},
                'merged': {
                  'state': 'done',
                  'batches': ['B5'],
                  'at': 1797479000000,
                },
                'closed': {'state': 'done', 'at': 1797480000000},
                'delivered': {'state': 'notRecorded', 'records': [], 'at': null},
              },
          },
        ],
      },
      'unowned': {'count': 0, 'nodes': []},
      'dependencies': [],
      'waits': [],
      'deliveries': deliveryRecords
          ? [
              {
                'id': 'DL2',
                'requirementId': 'R12',
                'batchId': 'B7',
                'kind': 'released',
                'ref': 'v0.42.0',
                'note': '公开仓库发布',
                'createdBy': 'sess-lead',
                'createdAt': 1797493000000,
              },
            ]
          : [],
    };

    testWidgets('電腦端 batchRound 只計本輪、收攏歷史、區分尚未启动與记录已清除；deliveryRecords 分四項且不把合入／關閉寫成已交付', (tester) async {
      await _pumpFlow(
        tester,
        onGet: (_) => verifyDeliveryViewJson(batchRound: true, deliveryRecords: true),
        size: const Size(1280, 960),
      );

      // R12 整合驗證格：只計本輪通過，不計入歷史失敗；次行標明輪次與歷史筆數。
      final row12 = find.byKey(const ValueKey('flow-req:R12'));
      expect(find.descendant(of: row12, matching: find.text('已通过')), findsOneWidget);
      expect(find.descendant(of: row12, matching: find.text('第 2 轮 · 2/2 · 历史 2')), findsOneWidget);
      expect(find.descendant(of: row12, matching: find.text('验证失败')), findsNothing);

      // R13 整合中而本輪沒有驗證：顯示「尚未启动」，上一輪通過不計入本輪。
      final row13 = find.byKey(const ValueKey('flow-req:R13'));
      expect(find.descendant(of: row13, matching: find.text('尚未启动')), findsOneWidget);
      expect(find.descendant(of: row13, matching: find.text('第 2 轮 · 历史 1')), findsOneWidget);

      // R14 驗證記錄已清除：寫「记录已清除」，不寫「未验证」。
      final row14 = find.byKey(const ValueKey('flow-req:R14'));
      expect(find.descendant(of: row14, matching: find.text('记录已清除')), findsOneWidget);
      expect(find.descendant(of: row14, matching: find.textContaining('未验证')), findsNothing);

      // 展開 R12：驗證節點標「第 2 轮」而不誤標返工；歷史驗證區塊列 2 筆並標明「历史」；里程碑分四項＋列 DL2。
      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R12')));
      await tester.pumpAndSettle();

      final verifyNode = find.byKey(const ValueKey('flow-node:verify:B7:job-2'));
      expect(find.descendant(of: verifyNode, matching: find.text('第 2 轮')), findsOneWidget);
      expect(find.descendant(of: verifyNode, matching: find.textContaining('返工')), findsNothing);

      final history12 = find.byKey(const ValueKey('flow-req-verify-history:R12'));
      expect(history12, findsOneWidget);
      expect(find.descendant(of: history12, matching: find.text('历史验证（2）')), findsOneWidget);
      expect(find.descendant(of: history12, matching: find.text('历史 · 不计入本轮通过或失败')), findsOneWidget);
      expect(find.descendant(of: history12, matching: find.text('B7 · 第 1 轮')), findsNWidgets(2));
      expect(find.descendant(of: history12, matching: find.text('后端测试')), findsOneWidget);
      expect(find.descendant(of: history12, matching: find.text('deadbee')), findsNWidgets(2));

      final ms12 = find.byKey(const ValueKey('flow-req-milestones:R12'));
      expect(ms12, findsOneWidget);
      expect(find.descendant(of: ms12, matching: find.text('任务完成：')), findsOneWidget);
      expect(find.descendant(of: ms12, matching: find.text('已完成（3/3）')), findsOneWidget);
      expect(find.descendant(of: ms12, matching: find.text('合入：')), findsOneWidget);
      expect(find.descendant(of: ms12, matching: find.text('已合入（B7）')), findsOneWidget);
      expect(find.descendant(of: ms12, matching: find.text('需求关闭：')), findsOneWidget);
      expect(find.descendant(of: ms12, matching: find.text('尚未关闭')), findsOneWidget);
      expect(find.descendant(of: ms12, matching: find.text('交付：')), findsOneWidget);
      expect(find.descendant(of: ms12, matching: find.text('已记录交付（1 条）')), findsOneWidget);

      final dl2 = find.byKey(const ValueKey('flow-delivery:DL2'));
      expect(dl2, findsOneWidget);
      expect(find.descendant(of: dl2, matching: find.text('DL2')), findsOneWidget);
      expect(find.descendant(of: dl2, matching: find.text('发布')), findsOneWidget);
      expect(find.descendant(of: dl2, matching: find.text('v0.42.0')), findsOneWidget);
      expect(find.descendant(of: dl2, matching: find.text('批次 B7')), findsOneWidget);
      expect(find.descendant(of: dl2, matching: find.text('公开仓库发布')), findsOneWidget);

      // 展開 R13：已合入但無交付記錄，必須寫「未记录交付」；同時展開歷史驗證 1 筆。
      await tester.ensureVisible(find.byKey(const ValueKey('flow-req-toggle:R13')));
      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R13')));
      await tester.pumpAndSettle();

      final ms13 = find.byKey(const ValueKey('flow-req-milestones:R13'));
      expect(find.descendant(of: ms13, matching: find.text('已合入（B8）')), findsOneWidget);
      expect(find.descendant(of: ms13, matching: find.text('未记录交付')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-req-verify-history:R13')), findsOneWidget);

      // 展開已結束需求 R9：已合入且已關閉但無交付記錄，同樣寫「未记录交付」。
      final endedToggle = find.byKey(const ValueKey('team-flow-ended-toggle'));
      await tester.ensureVisible(endedToggle);
      await tester.tap(endedToggle);
      await tester.pumpAndSettle();

      final ms9 = find.byKey(const ValueKey('flow-req-milestones:R9'));
      expect(ms9, findsOneWidget);
      expect(find.descendant(of: ms9, matching: find.text('已关闭')), findsOneWidget);
      expect(find.descendant(of: ms9, matching: find.text('未记录交付')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('手機端展示尚未启动、记录已清除、歷史驗證與交付四項且無溢位；旗標關閉時維持原樣', (tester) async {
      await _pumpFlow(
        tester,
        onGet: (_) => verifyDeliveryViewJson(batchRound: true, deliveryRecords: true),
        size: const Size(390, 844),
        touch: true,
      );

      expect(find.textContaining('整合验证 · 尚未启动 · 第 2 轮'), findsOneWidget);
      expect(find.textContaining('整合验证 · 记录已清除'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R12')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req-milestones:R12')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-req-verify-history:R12')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 旗標關閉（integratingWindow + deliveryRecords=false）時不顯示里程碑與歷史驗證區塊。
      await _pumpFlow(
        tester,
        onGet: (_) => verifyDeliveryViewJson(batchRound: false, deliveryRecords: false),
        size: const Size(1280, 900),
      );
      await tester.tap(find.byKey(const ValueKey('flow-req-toggle:R12')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req-milestones:R12')), findsNothing);
      expect(find.byKey(const ValueKey('flow-req-verify-history:R12')), findsNothing);
      expect(find.text('第 2 轮 · 2/2 · 历史 2'), findsNothing);

      final endedToggle = find.byKey(const ValueKey('team-flow-ended-toggle'));
      await tester.ensureVisible(endedToggle);
      await tester.tap(endedToggle);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req-milestones:R9')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('流程頁收尾與執行中成員快覽條介面', () {
    Map<String, dynamic> polishJson() => {
      'schema': 1,
      'teamId': 'team-polish',
      'revision': 70,
      'lastSeq': 70,
      'asOf': 1797510000000,
      'digest': 'sha256:polish-70',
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
        'explicitDependencies': false,
        'sharedWaits': false,
        'deliveryRecords': false,
        'decisions': 'locate',
      },
      'access': {'scope': 'team', 'hiddenCount': 0},
      'summary': {
        'openRequirements': 2,
        'executingMembers': 1,
        'queuedMembers': 1,
        'userPending': {'items': 0, 'targets': 0, 'unknownTargets': 0},
        'failures': 0,
        'attentionRequirements': 0,
        'unownedTasks': 0,
      },
      'members': [
        {
          'memberId': 'm-lead',
          'name': '统筹',
          'agent': 'claude',
          'role': 'leader',
          'state': 'idle',
          'executing': [],
          'queued': [],
        },
        {
          'memberId': 'm-lin',
          'name': '小林',
          'agent': 'codex',
          'state': 'executing',
          'executing': ['task:T41'],
          'queued': [],
        },
        {
          'memberId': 'm-ning',
          'name': '阿宁',
          'agent': 'claude',
          'state': 'standby',
          'executing': [],
          'queued': ['task:T48'],
        },
      ],
      'requirements': [
        {
          'id': 'R1',
          'title': 'Windows 端支持',
          'status': 'open',
          'attention': 'running',
          'rank': [3, 1, 'R1'],
          'stages': {
            'plan': {'state': 'done', 'nodes': []},
            'develop': {
              'state': 'running',
              'nodes': ['task:T41'],
            },
            'review': {'state': 'partial', 'passed': 2, 'rework': 0, 'notReviewed': 6, 'nodes': []},
            'verify': {'state': 'notStarted', 'nodes': []},
            'deliver': {'state': 'notStarted', 'nodes': []},
            'other': {'state': 'none', 'nodes': []},
          },
          'nodes': [
            {
              'id': 'task:T41',
              'kind': 'task',
              'taskId': 't41',
              'taskCode': 'T41',
              'title': '内核适配',
              'requirementId': 'R1',
              'stage': 'develop',
              'stageSource': 'explicit',
              'state': 'running',
              'owner': {'memberId': 'm-lin', 'name': '小林', 'agent': 'codex'},
            },
          ],
        },
        {
          'id': 'R3',
          'title': '会话断线恢复',
          'status': 'open',
          'attention': 'queued',
          'rank': [4, 3, 'R3'],
          'stages': {
            'plan': {'state': 'done', 'nodes': []},
            'develop': {'state': 'done', 'nodes': []},
            'review': {
              'state': 'partial',
              'passed': 2,
              'rework': 1,
              'notReviewed': 6,
              'nodes': ['task:T48'],
            },
            'verify': {'state': 'notStarted', 'nodes': []},
            'deliver': {'state': 'notStarted', 'nodes': []},
            'other': {'state': 'none', 'nodes': []},
          },
          'nodes': [
            {
              'id': 'task:T48',
              'kind': 'task',
              'taskId': 't48',
              'taskCode': 'T48',
              'title': '复审回归',
              'requirementId': 'R3',
              'stage': 'review',
              'stageSource': 'explicit',
              'state': 'queued',
              'owner': {'memberId': 'm-ning', 'name': '阿宁', 'agent': 'claude'},
            },
          ],
        },
      ],
      'ended': {'count': 0, 'limit': 20, 'requirements': []},
      'unowned': {'count': 0, 'nodes': []},
      'dependencies': [],
      'waits': [],
      'deliveries': [],
    };

    testWidgets('舊內核提示改寫為平實說法且不含「接口」', (tester) async {
      await _pumpFlow(
        tester,
        onGet: (_) => throw const ApiError('Not Found', 404),
        supported: false,
        size: const Size(1000, 760),
      );
      expect(find.byKey(const ValueKey('team-flow-unsupported')), findsOneWidget);
      expect(find.textContaining('尚未支持团队流程视图'), findsOneWidget);
      expect(find.textContaining('接口'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('電腦端緊湊模式審查格不截斷數字，且執行中成員快覽條點擊篩選、再點取消', (tester) async {
      await _pumpFlow(tester, onGet: (_) => polishJson(), size: const Size(960, 860));

      // 電腦端摘要下方常駐執行中成員快覽條：只列小林與阿宁，不含空閒的統籌。
      final strip = find.byKey(const ValueKey('team-flow-active-members'));
      expect(strip, findsOneWidget);
      expect(find.descendant(of: strip, matching: find.text('小林 · R1 T41')), findsOneWidget);
      expect(find.descendant(of: strip, matching: find.text('阿宁 · 排队')), findsOneWidget);
      expect(find.descendant(of: strip, matching: find.textContaining('统筹')), findsNothing);

      // 點擊小林：篩出 R1、隱藏 R3；再點一次取消篩選，兩者恢復。
      await tester.tap(find.byKey(const ValueKey('flow-member-chip:m-lin')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req:R1')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-req:R3')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('flow-member-chip:m-lin')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req:R1')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-req:R3')), findsOneWidget);

      // 切到緊湊模式：審查格使用「2 过 · 6 未审」「2 过 · 1 返 · 6 未审」且允許多行折行，不截斷未審數字。
      await tester.tap(find.text('紧凑'));
      await tester.pumpAndSettle();
      expect(find.text('2 过 · 6 未审'), findsOneWidget);
      expect(find.text('2 过 · 1 返 · 6 未审'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('手機端執行中成員快覽條預設收在摘要內，點擊展開後可按成員篩選且無溢位', (tester) async {
      await _pumpFlow(tester, onGet: (_) => polishJson(), size: const Size(390, 844), touch: true);

      // 手機首屏不顯示成員條。
      expect(find.byKey(const ValueKey('team-flow-active-members')), findsNothing);
      final toggle = find.byKey(const ValueKey('flow-stat:members-toggle'));
      expect(toggle, findsOneWidget);

      // 點擊摘要「执行中 1 人」展開成員條。
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('team-flow-active-members')), findsOneWidget);
      expect(find.text('小林 · R1 T41'), findsOneWidget);
      expect(find.text('阿宁 · 排队'), findsOneWidget);

      // 點擊阿宁：只留 R3；再點取消恢復 R1 與 R3。
      await tester.tap(find.byKey(const ValueKey('flow-member-chip:m-ning')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req:R1')), findsNothing);
      expect(find.byKey(const ValueKey('flow-req:R3')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('flow-member-chip:m-ning')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('flow-req:R1')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-req:R3')), findsOneWidget);

      // 再次點擊摘要按鈕收起成員條。
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('team-flow-active-members')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}

class _SharedWaitApi extends Api {
  _SharedWaitApi({required this.onGet, required this.onPost}) : super('http://fake');

  final Future<Map<String, dynamic>> Function(String path) onGet;
  final Future<Object?> Function(String path, Object? body) onPost;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => await onGet(path) as T;

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async => await onPost(path, body) as T;
}

class _AsyncFlowApi extends Api {
  _AsyncFlowApi(this._onGet) : super('http://fake');

  final Future<Map<String, dynamic>> Function(String path) _onGet;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => await _onGet(path) as T;
}
