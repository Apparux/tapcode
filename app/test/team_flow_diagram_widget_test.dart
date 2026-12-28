// 團隊需求流程圖（方案一：对话／需求／统计三頁制）元件與控制器測試：
// 涵蓋舊核心退回四分頁與舊流程頁、缺少 teamFlowGates 時不畫決定按鈕只顯示狀態、
// 節點選取與需求切換、404 自動清選取重讀、revision 更新時保持已選步驟與捲動位置不跳、
// 方案確認卡（退回意見 1–1000 字必填）與返工決定卡（標題與按鈕合一、退回原因不重複、換人必選接手人）、
// 暫時性失敗重送沿用同一 requestId／修改內容換新 requestId／409 重讀不自動重送、
// 29 項大需求與長標題在桌面與手機零水平溢出、方案正文安全 Markdown（禁遠端圖片與原始 HTML），
// 以及手機端右側推入頁面與底部固定方案確認欄。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Brightness, MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart' show Api, ApiError;
import 'package:tap_code/api/models.dart' show Project, Session;
import 'package:tap_code/logic/team.dart' show TeamSummary;
import 'package:tap_code/logic/team_dashboard.dart' show DashboardTab;
import 'package:tap_code/logic/team_flow_diagram.dart';
import 'package:tap_code/logic/team_session.dart' show LeaderTab;
import 'package:tap_code/logic/team_timeline.dart' show TeamFlowMode;
import 'package:tap_code/pages/session/conversation.dart' show chatLatest;
import 'package:tap_code/pages/sidebar.dart' show Sidebar;
import 'package:tap_code/pages/team/team_dashboard.dart' show TeamDashboardView;
import 'package:tap_code/pages/team/team_flow_diagram.dart';
import 'package:tap_code/pages/team/team_lead.dart';
import 'package:tap_code/pages/team/team_lead_tabs.dart';
import 'package:tap_code/pages/team/team_live.dart' show TeamStatusItems;
import 'package:tap_code/pages/team/team_notice.dart' show TeamNoticeLine;
import 'package:tap_code/state/servers.dart' show MemoryStore, Server, Servers;
import 'package:tap_code/state/team_dashboard.dart' show TeamDashboardController;
import 'package:tap_code/state/team_flow_diagram.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/builtin_themes.dart' show builtinClaudePack;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/title_tip.dart' show TitleTip;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;
import 'team_dashboard_fixture.dart' show sampleDashboardJson;

Map<String, Object?> _loadSamples() =>
    (jsonDecode(File('test/fixtures/team_flow_samples.json').readAsStringSync()) as Map).cast<String, Object?>();

FlowDiagramSnapshot _sample(Map<String, Object?> all, String key) =>
    FlowDiagramSnapshot.fromJson((all[key] as Map).cast<String, Object?>());

class _TestSpace extends ServerSpace {
  _TestSpace(this._fakeApi) : super(const Server(id: 'local', name: 'Local', address: 'http://fake', token: 't'));

  final FakeApi _fakeApi;

  @override
  Api get api => _fakeApi;
}

class _SidebarTestWorkspace extends Workspace {
  _SidebarTestWorkspace(this.space) : super(Servers(MemoryStore())) {
    space.addListener(notifyListeners);
  }

  final ServerSpace space;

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

Widget _wrapApp(
  Widget child, {
  bool dark = false,
  bool mobile = false,
  Size size = const Size(1280, 860),
  EdgeInsets padding = EdgeInsets.zero,
}) {
  final brightness = dark ? Brightness.dark : Brightness.light;
  return MediaQuery(
    data: MediaQueryData(size: size, padding: padding, viewPadding: padding),
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(brightness: brightness, fontFamily: testSans),
      builder: (context, inner) => MediaQuery(
        data: MediaQuery.of(context).copyWith(size: size, padding: padding, viewPadding: padding),
        child: UiScale(
          touch: mobile,
          child: TapThemeScope(
            brightness: brightness,
            pack: builtinClaudePack,
            child: Builder(
              builder: (context) => ColoredBox(color: TapTheme.colorsOf(context).sessionBg, child: inner!),
            ),
          ),
        ),
      ),
      home: child,
    ),
  );
}

ServerSpace _makeSpace(FakeApi api, {required Map<String, Object?> capabilities}) {
  final space = _TestSpace(api);
  space.capabilities = Map<String, dynamic>.from(capabilities);
  return space;
}

void main() {
  late Map<String, Object?> samples;

  setUpAll(() {
    samples = _loadSamples();
  });

  testWidgets('舊核心無 teamFlowDiagram 時維持四分頁；開啟後切換為「对话／需求／统计」且统计隱藏概覽', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final oldApi = FakeApi()
      ..answer = (method, path) {
        if (path.startsWith('/teams/demo')) {
          return {'id': 'demo', 'name': '旧核团队', 'projectId': 'p1', 'members': [], 'events': [], 'tasks': []};
        }
        return {'ok': true};
      };
    final oldSpace = _makeSpace(oldApi, capabilities: {'teamFlow': true, 'teamDashboard': true});
    final draft = TextEditingController();
    final focus = FocusNode();
    late BuildContext capturedCtx;

    final oldLead = TeamLead(
      space: oldSpace,
      setup: TeamLeadSetup(teamId: 'demo', onOpenSession: (_) {}, onArchived: () {}),
      draft: draft,
      focus: focus,
      contextOf: () => capturedCtx,
      onMissing: (_) {},
      reveal: (_) {},
      openInspector: (_, {verifyJob}) {},
    );
    addTearDown(() {
      oldLead.dispose();
      oldSpace.dispose();
      draft.dispose();
      focus.dispose();
    });

    expect(oldLead.canFlowDiagram, isFalse);
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          builder: (ctx) {
            capturedCtx = ctx;
            return oldLead.scope(TeamLeadTabs(tab: LeaderTab.chat, unread: 2, dashboard: true, onSelect: (_) {}));
          },
        ),
      ),
    );
    expect(find.text('团队动态'), findsOneWidget);
    expect(find.text('流程'), findsOneWidget);
    expect(find.text('面板'), findsOneWidget);
    expect(find.byKey(const ValueKey('team-lead-three-tabs-bar')), findsNothing);

    // 新核心宣告 teamFlowDiagram: 1 時改為三分頁切換條，且 TeamDashboardView(statsOnly: true) 不顯示「概览」。
    final newApi = FakeApi()
      ..answer = (method, path) {
        if (path.contains('/dashboard/usage')) return {'byAgent': []};
        if (path.contains('/dashboard')) return sampleDashboardJson();
        if (path.startsWith('/teams/demo')) {
          return {
            'id': 'demo',
            'name': '新核团队',
            'projectId': 'p1',
            'flowPendingCount': 2,
            'members': [],
            'events': [],
            'tasks': [],
          };
        }
        return {'ok': true};
      };
    final newSpace = _makeSpace(
      newApi,
      capabilities: {'teamFlowDiagram': 1, 'teamFlowGates': 1, 'teamTimeline': 1, 'teamDashboard': true},
    );
    final newDraft = TextEditingController();
    final newFocus = FocusNode();
    final newLead = TeamLead(
      space: newSpace,
      setup: TeamLeadSetup(teamId: 'demo', onOpenSession: (_) {}, onArchived: () {}),
      draft: newDraft,
      focus: newFocus,
      contextOf: () => capturedCtx,
      onMissing: (_) {},
      reveal: (_) {},
      openInspector: (_, {verifyJob}) {},
    );
    final dashCtrl = TeamDashboardController(api: newApi, teamId: 'demo');
    addTearDown(() {
      dashCtrl.dispose();
      newLead.dispose();
      newSpace.dispose();
      newDraft.dispose();
      newFocus.dispose();
    });

    expect(newLead.canFlowDiagram, isTrue);
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          builder: (ctx) {
            capturedCtx = ctx;
            return newLead.scope(
              Column(
                children: [
                  TeamLeadTabs(tab: LeaderTab.flow, unread: 0, dashboard: true, onSelect: newLead.showTab),
                  Expanded(child: TeamDashboardView(controller: dashCtrl, pending: 0, statsOnly: true)),
                ],
              ),
            );
          },
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('team-lead-three-tabs-bar')), findsOneWidget);
    expect(find.byKey(const ValueKey('leader-tab:flow')), findsOneWidget);
    expect(find.byKey(const ValueKey('flow-mode:byRequirement')), findsOneWidget);
    expect(find.byKey(const ValueKey('flow-mode:byTime')), findsOneWidget);
    expect(find.text('团队动态'), findsNothing);
    expect(find.byKey(ValueKey('dashboard-tab:${DashboardTab.overview.name}')), findsNothing);
    expect(find.byKey(ValueKey('dashboard-tab:${DashboardTab.quality.name}')), findsOneWidget);
  });

  testWidgets('缺少 teamFlowGates 能力時只顯示等待狀態，不畫任何決定或提交按鈕', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final api = FakeApi();
    final ctrlB = TeamFlowDiagramController(
      api: api,
      teamId: 'demo',
      diagramSupported: true,
      gatesSupported: false,
      initialSnapshot: _sample(samples, 'b'),
    );
    addTearDown(ctrlB.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlB, visible: false, utcOffsetMinutes: 480),
        size: const Size(880, 860),
      ),
    );
    expect(find.byKey(const ValueKey('flow-gate-readonly-card')), findsOneWidget);
    expect(find.byKey(const ValueKey('plan-gate-approve-btn')), findsNothing);
    expect(find.byKey(const ValueKey('plan-gate-return-btn')), findsNothing);

    final ctrlC = TeamFlowDiagramController(
      api: api,
      teamId: 'demo',
      diagramSupported: true,
      gatesSupported: false,
      initialSnapshot: _sample(samples, 'c'),
    );
    addTearDown(ctrlC.dispose);

    await tester.pumpWidget(_wrapApp(TeamFlowDiagramView(controller: ctrlC, visible: false, utcOffsetMinutes: 480)));
    expect(find.textContaining('等你决定'), findsWidgets);
    expect(find.byKey(const ValueKey('rework-gate-retry-btn')), findsNothing);
    expect(find.byKey(const ValueKey('rework-gate-reassign-toggle')), findsNothing);
    expect(find.byKey(const ValueKey('rework-gate-pause-btn')), findsNothing);
  });

  testWidgets('選取步驟、切換需求、404 自動清選取恢復，且快照更新時已選步驟與捲動位置不跳', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    var activeDoc = Map<String, Object?>.from(samples['d']! as Map);
    final requestedReqs = <String?>[];
    final api = FakeApi();
    final ctrl = TeamFlowDiagramController(
      api: api,
      teamId: 'demo',
      fetcher: ({required teamId, requirementId, required ended}) async {
        requestedReqs.add(requirementId);
        if (requirementId == 'R-MISSING') {
          throw const ApiError('未找到需求', 404);
        }
        return jsonDecode(jsonEncode(activeDoc)) as Map<String, Object?>;
      },
    );
    final scroll = ScrollController();
    addTearDown(() {
      scroll.dispose();
      ctrl.dispose();
    });

    await ctrl.load();
    // 展開前序折疊區使畫布真實可捲動高度大於視口，驗證背景重讀後捲動偏移與選取節點保持不跳。
    ctrl.togglePrefixExpanded();
    await tester.pumpWidget(
      _wrapApp(TeamFlowDiagramView(controller: ctrl, visible: false, scroll: scroll, utcOffsetMinutes: 480)),
    );
    await tester.pump();

    // 點選進行中任務卡並向下捲動。
    final firstRunningId = ctrl.snapshot!.selected!.nodes.firstWhere((n) => n.isRunning).id;
    await tester.ensureVisible(find.byKey(ValueKey('flow-node:$firstRunningId')));
    await tester.pump();
    await tester.tap(find.byKey(ValueKey('flow-node:$firstRunningId')));
    await tester.pump();
    expect(ctrl.selectedNodeId, firstRunningId);
    expect(find.byKey(const ValueKey('flow-detail-back-summary')), findsOneWidget);

    expect(scroll.position.maxScrollExtent, greaterThan(150.0));
    scroll.jumpTo(120.0);
    await tester.pump();
    expect(scroll.offset, closeTo(120.0, 0.5));

    // 背景 revision 更新後重讀，已選節點與捲動偏移保持不跳。
    activeDoc = {...activeDoc, 'revision': 999};
    await ctrl.load();
    await tester.pump();
    expect(ctrl.selectedNodeId, firstRunningId);
    expect(scroll.offset, closeTo(120.0, 0.5));

    // 切換到已不存在的需求 R-MISSING → 收到 404 後自動清選取並重讀預設需求。
    await ctrl.selectRequirement('R-MISSING');
    await tester.pump();
    expect(requestedReqs.last, isNull);
    expect(ctrl.snapshot?.selected?.id, 'R19');
    expect(ctrl.error, isNull);
  });

  testWidgets('方案確認與返工決定卡：必填驗證、標題與按鈕合一、暫時失敗重用 requestId、修改後換新 requestId、409 重讀不重送', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    var failMode = 'transient';
    var reloadCount = 0;
    var reqSeq = 0;
    final api = FakeApi()
      ..answer = (method, path) {
        if (method == 'POST' && path.endsWith('/resolve')) {
          if (failMode == 'transient') {
            throw const ApiError.unreachable();
          }
          if (failMode == 'conflict') {
            throw const ApiError('关卡版本已变更', 409, {'code': 'stale_revision', 'error': '关卡版本已变更'});
          }
          return {'ok': true, 'flowRevision': 300};
        }
        reloadCount++;
        return samples['b'];
      };

    final ctrlB = TeamFlowDiagramController(
      api: api,
      teamId: 'demo',
      initialSnapshot: _sample(samples, 'b'),
      requestIdGenerator: () => 'req-test-${++reqSeq}',
    );
    addTearDown(ctrlB.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlB, visible: false, utcOffsetMinutes: 480),
        size: const Size(880, 860),
      ),
    );

    // 1. 未填意見時「附意见退回」按鈕呈停用狀態（點擊不發 POST），批准按鈕維持可按，校驗函式亦阻擋空白退回。
    expect(
      TeamFlowDiagramController.validateGateSubmission(
        wait: ctrlB.snapshot!.selected!.openPlanGate!,
        optionId: 'o2',
        comment: '   ',
      ),
      '请填写退回意见',
    );
    await tester.tap(find.byKey(const ValueKey('plan-gate-return-btn')));
    await tester.pump();
    expect(api.postBodies, isEmpty);

    // 2. 填寫意見後送出遇暫時網路逾時 → 重按重用同一個 requestId；修改意見文字後換新 requestId。
    await tester.enterText(find.byKey(const ValueKey('plan-gate-comment-input')), '请补充书签层级边界说明');
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey('plan-gate-return-btn')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('plan-gate-return-btn')));
    await tester.pump();
    expect(api.postBodies, hasLength(1));
    final firstReqId = (api.postBodies[0].$2! as Map)['requestId'];
    expect(firstReqId, 'req-test-1');

    // 原樣重試（頂部出現錯誤條後先 ensureVisible）→ requestId 不變
    await tester.ensureVisible(find.byKey(const ValueKey('plan-gate-return-btn')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('plan-gate-return-btn')));
    await tester.pump();
    expect(api.postBodies, hasLength(2));
    expect((api.postBodies[1].$2! as Map)['requestId'], firstReqId);

    // 修改意見後再送 → 產生新 requestId，且遇 409 時觸發重讀、不自動重送第二次 POST。
    failMode = 'conflict';
    await tester.enterText(find.byKey(const ValueKey('plan-gate-comment-input')), '请补充书签层级与字体子集说明');
    await tester.pump();
    final beforeReloads = reloadCount;
    await tester.ensureVisible(find.byKey(const ValueKey('plan-gate-return-btn')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('plan-gate-return-btn')));
    await tester.pump();
    expect(api.postBodies, hasLength(3));
    expect((api.postBodies[2].$2! as Map)['requestId'], 'req-test-2');
    expect(reloadCount, greaterThan(beforeReloads));

    // 3. 場景 c 返工決定卡：三個選項標題與按鈕合一（全卡「再试一次」只出現一次），不含「上限 3 次」，換人必選接手人。
    failMode = 'ok';
    api.postBodies.clear();
    final ctrlC = TeamFlowDiagramController(
      api: api,
      teamId: 'demo',
      initialSnapshot: _sample(samples, 'c'),
      initialSelectedNodeId: 'review:22',
      requestIdGenerator: () => 'req-c-${++reqSeq}',
    );
    addTearDown(ctrlC.dispose);

    await tester.pumpWidget(_wrapApp(TeamFlowDiagramView(controller: ctrlC, visible: false, utcOffsetMinutes: 480)));
    await tester.pump();

    expect(find.text('再试一次'), findsOneWidget);
    expect(find.textContaining('上限 3 次'), findsNothing);
    // 右欄只顯示第 3 次最新審查詳情，不重複列出第 1、2 次短因（短因僅在中央決定卡出現一次）。
    expect(find.textContaining('第 1 次退回'), findsOneWidget);
    expect(find.textContaining('第 2 次退回'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('rework-gate-reassign-toggle')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('rework-gate-reassign-toggle')));
    await tester.pump();
    expect(find.byKey(const ValueKey('rework-gate-candidate-picker')), findsOneWidget);

    // 未選接手成員前「确认改派」處於停用態，點擊不會送出請求，候選晶片亦未顯示勾號。
    final semHandle = tester.ensureSemantics();
    try {
      await tester.ensureVisible(find.byKey(const ValueKey('rework-gate-reassign-submit')));
      await tester.pump();
      expect(tester.getSemantics(find.bySemanticsLabel('确认改派')).flagsCollection.isEnabled, Tristate.isFalse);
      await tester.tap(find.byKey(const ValueKey('rework-gate-reassign-submit')));
      await tester.pump();
      expect(api.postBodies, isEmpty);

      final candidateId = ctrlC.snapshot!.selected!.openReworkGate!.candidateIds.first;
      final candidateName = ctrlC.snapshot!.memberById[candidateId]!.name;
      final candidateFinder = find.byKey(ValueKey('rework-candidate:$candidateId'));
      expect(find.descendant(of: candidateFinder, matching: find.byType(TapIconView)), findsNothing);

      await tester.ensureVisible(candidateFinder);
      await tester.pump();
      await tester.tap(candidateFinder);
      await tester.pump();

      // 選取接手成員後，該晶片出現明顯已選勾號且讀屏標為 selected，「确认改派」變為啟用可點按。
      expect(find.descendant(of: candidateFinder, matching: find.byType(TapIconView)), findsOneWidget);
      expect(tester.getSemantics(find.bySemanticsLabel(candidateName)).flagsCollection.isSelected, Tristate.isTrue);
      expect(tester.getSemantics(find.bySemanticsLabel('确认改派')).flagsCollection.isEnabled, Tristate.isTrue);

      await tester.ensureVisible(find.byKey(const ValueKey('rework-gate-reassign-submit')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('rework-gate-reassign-submit')));
      await tester.pump();
      expect(api.postBodies, hasLength(1));
      final body = api.postBodies.single.$2! as Map;
      expect(body['optionId'], 'o2');
      expect(body['memberId'], candidateId);
    } finally {
      semHandle.dispose();
    }
  });

  testWidgets('29 步大需求與超長標題在桌面（1280×860）與手機（390×844）均零水平溢出', (tester) async {
    final baseD = _sample(samples, 'd');
    final longTitleNodes = [
      for (final n in baseD.selected!.nodes)
        FlowDiagramNode(
          id: n.id,
          kind: n.kind,
          title: '${n.title}（超长需求任务名称边界压力测试避免在窄屏与双列网格下产生任何横向溢出）',
          stage: n.stage,
          state: n.state,
          ownerId: n.ownerId,
          startedAt: n.startedAt,
          endedAt: n.endedAt,
          result: n.result,
          changes: n.changes,
          model: n.model,
        ),
    ];
    final longSnap = FlowDiagramSnapshot(
      schema: 1,
      teamId: baseD.teamId,
      revision: baseD.revision,
      asOf: baseD.asOf,
      pendingCount: baseD.pendingCount,
      members: baseD.members,
      requirements: baseD.requirements,
      ended: baseD.ended,
      selected: FlowDiagramSelected(
        id: baseD.selected!.id,
        original: baseD.selected!.original,
        next: baseD.selected!.next,
        nodes: longTitleNodes,
        rows: baseD.selected!.rows,
        edges: baseD.selected!.edges,
        details: baseD.selected!.details,
      ),
    );

    for (final (size, mobile) in [(const Size(1280, 860), false), (const Size(390, 844), true)]) {
      await tester.binding.setSurfaceSize(size);
      final ctrl = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: longSnap);
      await tester.pumpWidget(
        _wrapApp(
          TeamFlowDiagramView(controller: ctrl, visible: false, utcOffsetMinutes: 480),
          mobile: mobile,
          size: size,
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'size=$size mobile=$mobile 无排版溢出异常');
      ctrl.dispose();
    }
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('方案正文安全 Markdown（不載入遠端圖片、不執行 HTML）與手機端右側推入頁及底部確認欄', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final baseB = _sample(samples, 'b');
    final unsafePlanNodes = [
      for (final n in baseB.selected!.nodes)
        if (n.isOpenWait && n.gateType == 'plan')
          FlowDiagramNode(
            id: n.id,
            kind: n.kind,
            title: n.title,
            stage: n.stage,
            state: n.state,
            startedAt: n.startedAt,
            waitId: n.waitId,
            revision: n.revision,
            gateType: 'plan',
            options: n.options,
            document: const FlowPlanDocument(
              name: 'design/unsafe.md',
              markdown: '# 方案标题\n\n![远端图片](https://example.invalid/tracker.png)\n\n<script>alert(1)</script>\n\n正文段落。',
            ),
          )
        else
          n,
    ];
    final snapB = FlowDiagramSnapshot(
      schema: 1,
      teamId: baseB.teamId,
      revision: baseB.revision,
      asOf: baseB.asOf,
      pendingCount: baseB.pendingCount,
      members: baseB.members,
      requirements: baseB.requirements,
      ended: baseB.ended,
      selected: FlowDiagramSelected(
        id: baseB.selected!.id,
        original: baseB.selected!.original,
        next: baseB.selected!.next,
        nodes: unsafePlanNodes,
        rows: baseB.selected!.rows,
        edges: baseB.selected!.edges,
        details: baseB.selected!.details,
      ),
    );

    final ctrl = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: snapB);
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _wrapApp(
        Column(
          children: [
            Expanded(child: TeamFlowDiagramView(controller: ctrl, visible: false, utcOffsetMinutes: 480)),
            TeamFlowMobilePlanGateBar(controller: ctrl, wait: snapB.selected!.openPlanGate!),
          ],
        ),
        mobile: true,
        size: const Size(390, 844),
      ),
    );
    await tester.pump();

    // 不建立任何 NetworkImage，且底部固定方案確認欄存在。
    expect(find.byType(Image), findsNothing);
    expect(find.textContaining('正文段落', findRichText: true), findsOneWidget);
    expect(find.byKey(const ValueKey('team-flow-mobile-plan-gate-bar')), findsOneWidget);

    // 點擊「全屏阅读 ›」與頂部需求切換條均以整頁右推開啟。
    await tester.tap(find.byKey(const ValueKey('flow-mobile-plan-full-btn')));
    await tester.pumpAndSettle();
    expect(find.textContaining('design/unsafe.md'), findsWidgets);
    Navigator.of(tester.element(find.byKey(const ValueKey('team-flow-mobile-plan-gate-bar')))).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('team-flow-mobile-req-picker')));
    await tester.pumpAndSettle();
    expect(find.textContaining('全部需求'), findsOneWidget);
  });

  testWidgets('審閱細節：左欄僅待處理與選中項加框、零重複文字、0 次退回省略、下一步無雙冒號、窄卡優先省 CLI 留模型', (tester) async {
    // 880 主區寬度（>= 850 三欄並排：單列寬卡約 326px 足夠容納三項，雙列並行窄卡約 157px 自動省略 CLI 名稱、保留模型名稱）。
    await tester.binding.setSurfaceSize(const Size(880, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final ctrlA = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'a'));
    addTearDown(ctrlA.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlA, visible: false, utcOffsetMinutes: 480),
        size: const Size(880, 860),
      ),
    );
    await tester.pump();

    // 1. 左欄需求軌：待處理 R15 與當前選中 R14 有邊框，未選中的「等待额度恢复」R16 無邊框（不加藍框）。
    BoxDecoration railDecoOf(String reqId) {
      final cardFinder = find.byKey(ValueKey('req-rail-card:$reqId'));
      final containerFinder = find.descendant(
        of: cardFinder,
        matching: find.byWidgetPredicate((w) => w is Container && w.decoration is BoxDecoration),
      );
      final container = tester.widget<Container>(containerFinder.first);
      return container.decoration! as BoxDecoration;
    }

    expect(railDecoOf('R15').border, isNotNull, reason: '待处理项保留琥珀边框');
    expect(railDecoOf('R14').border, isNotNull, reason: '当前选中项保留高亮边框');
    expect(railDecoOf('R16').border, isNull, reason: '未选中的等待额度恢复项为无框列，不加蓝框');

    // 2. 右欄摘要：無「每一步结果（由新到旧）」副標、無重複的「你的需求原话」，且耗時以「·」連接無全形括號。
    expect(find.textContaining('每一步结果'), findsNothing);
    expect(find.text('你的需求原话'), findsNothing);
    expect(find.text('起点 · 你的需求原话'), findsOneWidget);
    expect(find.textContaining('前端开发 · ', findRichText: true), findsWidgets);
    expect(find.textContaining('（11 分钟）', findRichText: true), findsNothing);
    expect(find.textContaining('（7 分钟）', findRichText: true), findsNothing);

    // 3. 標題下方副標：0 次退回時省略不寫，下一步改為「下一步 · 合并前核对与视觉校对」無雙冒號。
    expect(find.textContaining('0 次退回'), findsNothing);
    expect(find.textContaining('下一步：'), findsNothing);
    expect(find.textContaining('下一步 · 合并前核对与视觉校对'), findsOneWidget);

    // 4. 單列寬卡（T1）保留完整「成員 · CLI · 模型」；雙列窄卡（T3）寬度不足時先省略「Claude Code」、完整保留模型「Opus 5.5」，且 TitleTip 保留完整文字。
    final t1Card = find.byKey(const ValueKey('flow-node:task:T1'));
    expect(find.descendant(of: t1Card, matching: find.text('界面设计 · Antigravity · Gemini 3 Pro')), findsOneWidget);
    final t3Card = find.byKey(const ValueKey('flow-node:task:T3'));
    expect(find.descendant(of: t3Card, matching: find.text('前端开发 · Opus 5.5')), findsOneWidget);
    final t3Tip = tester.widget<TitleTip>(find.descendant(of: t3Card, matching: find.byType(TitleTip)));
    expect(t3Tip.message, '前端开发 · Claude Code · Opus 5.5');

    // 5. 場景 b 標題狀態標籤只寫「方案确认」（等待時長僅留在左欄與決定卡）。
    final ctrlB = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'b'));
    addTearDown(ctrlB.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlB, visible: false, utcOffsetMinutes: 480),
        size: const Size(880, 860),
      ),
    );
    await tester.pump();
    expect(find.text('方案确认'), findsOneWidget);
    expect(find.textContaining('方案确认 · 已等待'), findsNothing);
  });

  testWidgets('手機並排雙卡與電腦三項以上並行窄卡：標題最多兩行，同列卡片等高且狀態列貼底對齊', (tester) async {
    // 1. 手機端（390×844）雙列並行：左卡長標題換成兩行、右卡短標題單行，核對兩卡等高且底部狀態列 Y 座標完全一致。
    final baseA = _sample(samples, 'a');
    final asymNodes = [
      for (final n in baseA.selected!.nodes)
        if (n.id == 'task:T2')
          FlowDiagramNode(
            id: n.id,
            kind: n.kind,
            title: '主题令牌与夜间护眼色板跨章节样式实现',
            stage: n.stage,
            state: n.state,
            ownerId: n.ownerId,
            startedAt: n.startedAt,
            model: n.model,
          )
        else if (n.id == 'task:T3')
          FlowDiagramNode(
            id: n.id,
            kind: n.kind,
            title: '阅读页适配',
            stage: n.stage,
            state: n.state,
            ownerId: n.ownerId,
            startedAt: n.startedAt,
            model: n.model,
          )
        else
          n,
    ];
    final snapAsym = FlowDiagramSnapshot(
      schema: 1,
      teamId: baseA.teamId,
      revision: baseA.revision,
      asOf: baseA.asOf,
      pendingCount: baseA.pendingCount,
      members: baseA.members,
      requirements: baseA.requirements,
      ended: baseA.ended,
      selected: FlowDiagramSelected(
        id: baseA.selected!.id,
        original: baseA.selected!.original,
        next: baseA.selected!.next,
        nodes: asymNodes,
        rows: baseA.selected!.rows,
        edges: baseA.selected!.edges,
        details: baseA.selected!.details,
      ),
    );

    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final ctrlPhone = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: snapAsym);
    addTearDown(ctrlPhone.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlPhone, visible: false, utcOffsetMinutes: 480),
        mobile: true,
        size: const Size(390, 844),
      ),
    );
    await tester.pump();

    final leftCard = find.byKey(const ValueKey('flow-node:task:T2'));
    final rightCard = find.byKey(const ValueKey('flow-node:task:T3'));
    final leftTitle = tester.widget<Text>(find.descendant(of: leftCard, matching: find.text('主题令牌与夜间护眼色板跨章节样式实现')));
    expect(leftTitle.maxLines, 2);

    final leftRect = tester.getRect(leftCard);
    final rightRect = tester.getRect(rightCard);
    expect(leftRect.top, closeTo(rightRect.top, 0.5), reason: '手机双分支两张首卡顶部对齐');
    expect(leftRect.height, greaterThan(rightRect.height + 6.0), reason: '手机双分支依各自内容自然收束，短卡不留大片空白');
    expect(rightRect.height, greaterThanOrEqualTo(44.0), reason: '短卡保持不少于 44 的点击高度');
    expect(
      find.descendant(of: leftCard, matching: find.textContaining('GPT-5.4')),
      findsNothing,
      reason: '手机精简节点不放模型',
    );

    final rightStatusRect = tester.getRect(find.descendant(of: rightCard, matching: find.textContaining('● 进行中')));
    expect(rightRect.bottom - rightStatusRect.bottom, lessThan(12.0), reason: '短卡内容靠上收束，状态列紧贴底边无空洞');

    // 2. 電腦端（1032×860）三項以上並行分組（場景 d，10 項並行）：標題 maxLines 為 2，同列卡片等高且狀態列底部對齊。
    final baseD = _sample(samples, 'd');
    final runningIds = [
      for (final n in baseD.selected!.nodes)
        if (n.isRunning) n.id,
    ];
    final asymDNodes = [
      for (final n in baseD.selected!.nodes)
        if (n.id == runningIds[0])
          FlowDiagramNode(
            id: n.id,
            kind: n.kind,
            title: '全文检索分词索引与跨设备增量书签冲突合并策略实现',
            stage: n.stage,
            state: n.state,
            ownerId: n.ownerId,
            startedAt: n.startedAt,
            model: n.model,
          )
        else if (n.id == runningIds[1])
          FlowDiagramNode(
            id: n.id,
            kind: n.kind,
            title: '同步状态栏',
            stage: n.stage,
            state: n.state,
            ownerId: n.ownerId,
            startedAt: n.startedAt,
            model: n.model,
          )
        else
          n,
    ];
    final snapDAsym = FlowDiagramSnapshot(
      schema: 1,
      teamId: baseD.teamId,
      revision: baseD.revision,
      asOf: baseD.asOf,
      pendingCount: baseD.pendingCount,
      members: baseD.members,
      requirements: baseD.requirements,
      ended: baseD.ended,
      selected: FlowDiagramSelected(
        id: baseD.selected!.id,
        original: baseD.selected!.original,
        next: baseD.selected!.next,
        nodes: asymDNodes,
        rows: baseD.selected!.rows,
        edges: baseD.selected!.edges,
        details: baseD.selected!.details,
      ),
    );

    await tester.binding.setSurfaceSize(const Size(1032, 860));
    final ctrlDeskD = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: snapDAsym);
    addTearDown(ctrlDeskD.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlDeskD, visible: false, utcOffsetMinutes: 480),
        size: const Size(1032, 860),
      ),
    );
    await tester.pump();

    final dLeft = find.byKey(ValueKey('flow-node:${runningIds[0]}'));
    final dRight = find.byKey(ValueKey('flow-node:${runningIds[1]}'));
    final dLeftTitle = tester.widget<Text>(find.descendant(of: dLeft, matching: find.text('全文检索分词索引与跨设备增量书签冲突合并策略实现')));
    expect(dLeftTitle.maxLines, 2);
    expect(tester.getRect(dLeft).height, closeTo(tester.getRect(dRight).height, 0.5));
    final dLeftStatus = tester.getRect(find.descendant(of: dLeft, matching: find.textContaining('● 进行中')));
    final dRightStatus = tester.getRect(find.descendant(of: dRight, matching: find.textContaining('● 进行中')));
    expect(dLeftStatus.bottom, closeTo(dRightStatus.bottom, 0.5));
  });

  testWidgets('場景 c：起點與方案預設收成單行可展開、決定卡第一眼完整露出、矮視窗自動捲至決定卡、額度說明與左欄「等你决定」', (tester) async {
    // 1. 桌面（1032×700，模擬扣除頂欄與輸入卡後的主畫布高度）：第一眼不捲動即可完整看見三個返工決定按鈕。
    await tester.binding.setSurfaceSize(const Size(1032, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final ctrlC = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'c'));
    addTearDown(ctrlC.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlC, visible: false, utcOffsetMinutes: 480),
        size: const Size(1032, 700),
      ),
    );
    await tester.pump();

    // 「起點與方案」已收合為一行，三個決定按鈕均在 700 高度內完整可見，且各自擁有獨立啟用的讀屏按鈕節點與點按動作。
    final semHandle = tester.ensureSemantics();
    try {
      expect(find.byKey(const ValueKey('flow-collapsed-pregate-bar')), findsOneWidget);
      expect(find.text('起点 · 你的需求原话'), findsNothing);
      for (final (key, semLabel) in [
        ('rework-gate-retry-btn', '再试一次'),
        ('rework-gate-reassign-toggle', '换人做'),
        ('rework-gate-pause-btn', '先停下'),
      ]) {
        final rect = tester.getRect(find.byKey(ValueKey(key)));
        expect(rect.bottom, lessThanOrEqualTo(700.0), reason: '$key 第一眼必须在视口内完整露出');
        final semNode = tester.getSemantics(find.bySemanticsLabel(semLabel));
        expect(semNode.flagsCollection.isButton, isTrue, reason: '$semLabel 必须为独立读屏按钮');
        expect(semNode.flagsCollection.isEnabled, Tristate.isTrue, reason: '$semLabel 必须处于可操作状态');
        expect(semNode.getSemanticsData().hasAction(SemanticsAction.tap), isTrue, reason: '$semLabel 必须具备读屏点按动作');
      }
    } finally {
      semHandle.dispose();
    }

    // 左欄返工關卡 R16 顯示「等你决定」，方案確認 R15 維持「去处理 ›」；額度耗盡卡下方顯示「无需你操作，等待额度恢复」。
    expect(
      find.descendant(of: find.byKey(const ValueKey('req-rail-card:R16')), matching: find.text('等你决定')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: find.byKey(const ValueKey('req-rail-card:R15')), matching: find.text('去处理 ›')),
      findsOneWidget,
    );
    expect(find.text('无需你操作，等待额度恢复'), findsOneWidget);

    // 「开发 · 第 3 轮」標題支援最多兩行，「前 2 轮 ▾」完整存在。
    final t11Card = find.byKey(const ValueKey('flow-node:task:T11'));
    final t11Title = tester.widget<Text>(find.descendant(of: t11Card, matching: find.text('跨时区时长聚合接口')));
    expect(t11Title.maxLines, 2);
    expect(find.descendant(of: t11Card, matching: find.text('前 2 轮 ▾')), findsOneWidget);

    // 點擊收合條可展開原本的起點與方案卡。
    await tester.tap(find.byKey(const ValueKey('flow-collapsed-pregate-bar')));
    await tester.pump();
    expect(find.text('起点 · 你的需求原话'), findsOneWidget);
    expect(find.byKey(const ValueKey('flow-pregate-collapse-btn')), findsOneWidget);

    // 2. 手機（390×610，模擬扣除頂部導覽與底部輸入卡後的可視高度）：三個決定按鈕同樣第一眼全部在視口內。
    await tester.binding.setSurfaceSize(const Size(390, 610));
    final ctrlPhoneC = TeamFlowDiagramController(
      api: FakeApi(),
      teamId: 'demo',
      initialSnapshot: _sample(samples, 'c'),
    );
    addTearDown(ctrlPhoneC.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlPhoneC, visible: false, utcOffsetMinutes: 480),
        mobile: true,
        size: const Size(390, 610),
      ),
    );
    await tester.pump();
    for (final key in ['rework-gate-retry-btn', 'rework-gate-reassign-toggle', 'rework-gate-pause-btn']) {
      final rect = tester.getRect(find.byKey(ValueKey(key)));
      expect(rect.bottom, lessThanOrEqualTo(610.0), reason: '手机端 $key 第一眼必须在视口内完整露出');
    }

    // 3. 極矮視窗（1032×380）：首次開啟需求時自動捲動畫布使決定卡底部露出於視口內。
    await tester.binding.setSurfaceSize(const Size(1032, 380));
    final shortScroll = ScrollController();
    final ctrlShortC = TeamFlowDiagramController(
      api: FakeApi(),
      teamId: 'demo',
      initialSnapshot: _sample(samples, 'c'),
    );
    addTearDown(() {
      shortScroll.dispose();
      ctrlShortC.dispose();
    });

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlShortC, visible: false, scroll: shortScroll, utcOffsetMinutes: 480),
        size: const Size(1032, 380),
      ),
    );
    await tester.pump();
    expect(shortScroll.offset, greaterThan(50.0), reason: '矮视窗下自动卷至决定卡');
    expect(tester.getRect(find.byKey(const ValueKey('rework-gate-pause-btn'))).bottom, lessThanOrEqualTo(380.0));
  });

  testWidgets('不到 1 分鐘等待顯示「刚刚」（不出現「已等 不到 1 分钟」），真後端原始模型代號顯示為 Opus 5.5', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final baseB = _sample(samples, 'b');
    final nowAsOf = baseB.asOf;
    final freshReqs = [
      for (final r in baseB.requirements)
        if (r.id == 'R15')
          FlowDiagramRequirementRow(
            id: r.id,
            title: r.title,
            status: r.status,
            createdAt: nowAsOf - 20000,
            updatedAt: nowAsOf - 15000,
            pendingWaitIds: r.pendingWaitIds,
            quotaCount: r.quotaCount,
            activeCount: r.activeCount,
            doneCount: r.doneCount,
            taskCount: r.taskCount,
            summary: '退回第 1 次',
          )
        else
          r,
    ];
    final freshMembers = [
      for (final m in baseB.members)
        FlowDiagramMember(
          id: m.id,
          name: m.name,
          agent: m.agent,
          colorIndex: m.colorIndex,
          left: m.left,
          isLeader: m.isLeader,
          model: 'claude-opus-5-5',
        ),
    ];
    final freshNodes = [
      for (final n in baseB.selected!.nodes)
        if (n.isOpenWait)
          FlowDiagramNode(
            id: n.id,
            kind: n.kind,
            title: n.title,
            stage: n.stage,
            state: n.state,
            startedAt: nowAsOf - 15000,
            waitId: n.waitId,
            revision: n.revision,
            gateType: n.gateType,
            options: n.options,
            document: n.document,
          )
        else if (n.kind == 'task')
          FlowDiagramNode(
            id: n.id,
            kind: n.kind,
            title: n.title,
            stage: n.stage,
            state: n.state,
            ownerId: n.ownerId,
            startedAt: n.startedAt,
            endedAt: n.endedAt,
            result: n.result,
            model: 'claude-opus-5-5',
          )
        else
          n,
    ];
    final freshSnap = FlowDiagramSnapshot(
      schema: 1,
      teamId: baseB.teamId,
      revision: baseB.revision,
      asOf: nowAsOf,
      pendingCount: baseB.pendingCount,
      members: freshMembers,
      requirements: freshReqs,
      ended: baseB.ended,
      selected: FlowDiagramSelected(
        id: baseB.selected!.id,
        original: baseB.selected!.original,
        next: baseB.selected!.next,
        nodes: freshNodes,
        rows: baseB.selected!.rows,
        edges: baseB.selected!.edges,
        details: baseB.selected!.details,
      ),
    );

    final ctrl = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: freshSnap);
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrl, visible: false, utcOffsetMinutes: 480),
        size: const Size(1280, 860),
      ),
    );
    await tester.pump();

    expect(find.text('刚刚'), findsWidgets);
    expect(find.textContaining('已等 不到'), findsNothing);
    expect(find.textContaining('已等待 不到'), findsNothing);
    expect(find.text('R15 · 退回第 1 次'), findsOneWidget);
    expect(find.textContaining('claude-opus-5-5'), findsNothing);
    expect(find.textContaining('Opus 5.5'), findsWidgets);
  });

  testWidgets('場景 d 與左欄預設寬度：任務口徑一致、左欄「同时进行 10 项／等待额度恢复」零截斷、起點收進收合列且 10 項一屏完整露出', (tester) async {
    // 模擬 1280×860 桌面扣除頂欄與底部輸入卡後的主區（寬 1048、高 648，左欄維持預設 kDefaultFlowRailWidth = 214 CSS px）。
    await tester.binding.setSurfaceSize(const Size(1048, 648));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final ctrlD = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'd'));
    addTearDown(ctrlD.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlD, visible: false, utcOffsetMinutes: 480),
        size: const Size(1048, 648),
      ),
    );
    await tester.pump();

    // 1. 標題膠囊、收合列與左欄統一只算任務數：14/24、4 個階段 · 14 項任務，按鈕只寫「展开」不帶數字。
    expect(find.text('已完成 14/24 项 · 同时进行 10 项'), findsOneWidget);
    expect(find.text('✓ 已完成 4 个阶段 · 14 项任务'), findsOneWidget);
    expect(find.text('起点 → 方案 → 开发 13 项 → 整合验证 → 第 1 批合入'), findsOneWidget);
    expect(
      find.descendant(of: find.byKey(const ValueKey('flow-folded-prefix-toggle')), matching: find.text('展开')),
      findsOneWidget,
    );
    expect(find.textContaining('共 29 项'), findsNothing);
    expect(find.textContaining('已完成连续阶段'), findsNothing);

    // 2. 左欄預設寬度下：「R19 · 同时进行 10 项」與「R20 · 等待额度恢复」視覺上均不得被截斷（didExceedMaxLines == false），且滿小時只寫「1 小时」「2 小时」。
    final r19Card = find.byKey(const ValueKey('req-rail-card:R19'));
    final r20Card = find.byKey(const ValueKey('req-rail-card:R20'));
    final r19HeadFinder = find.descendant(of: r19Card, matching: find.text('R19 · 同时进行 10 项'));
    final r20HeadFinder = find.descendant(of: r20Card, matching: find.text('R20 · 等待额度恢复'));
    expect(r19HeadFinder, findsOneWidget);
    expect(r20HeadFinder, findsOneWidget);
    expect(tester.renderObject<RenderParagraph>(r19HeadFinder).didExceedMaxLines, isFalse, reason: '同时进行 10 项不得被截断');
    expect(tester.renderObject<RenderParagraph>(r20HeadFinder).didExceedMaxLines, isFalse, reason: '等待额度恢复不得被截断');
    expect(find.descendant(of: r19Card, matching: find.text('1 小时')), findsOneWidget);
    expect(find.descendant(of: r20Card, matching: find.text('2 小时')), findsOneWidget);
    expect(find.descendant(of: r19Card, matching: find.textContaining('1 小时 48 分')), findsNothing);

    // 3. 「起點」預設已收進收合列，且全部 10 項同時進行卡片（5 列）無需捲動即可在 648 高視口內完整露出。
    expect(find.text('起点 · 你的需求原话'), findsNothing);
    for (var idx = 50; idx <= 59; idx++) {
      final rect = tester.getRect(find.byKey(ValueKey('flow-node:task:T$idx')));
      expect(rect.bottom, lessThanOrEqualTo(648.0), reason: 'task:T$idx 必须在 1280×860 第一眼视口内完整露出');
    }

    // 點擊「展开」才露出「起点 · 你的需求原话」，按鈕變為「收起」（不帶數字）。
    await tester.tap(find.byKey(const ValueKey('flow-folded-prefix-toggle')));
    await tester.pump();
    expect(find.text('起点 · 你的需求原话'), findsOneWidget);
    expect(
      find.descendant(of: find.byKey(const ValueKey('flow-folded-prefix-toggle')), matching: find.text('收起')),
      findsOneWidget,
    );
  });

  testWidgets('場景 e：電腦端右側畫虛線退回回路（標「退回 1 次」「已修复」），窄屏與手機改在連接線上標「退回 1 次 · 已修复」且用次要字色', (tester) async {
    // 1. 桌面寬視窗：右側虛線回路 + 次要文字色（非危險紅）
    await tester.binding.setSurfaceSize(const Size(1048, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final ctrlE = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'e'));
    addTearDown(ctrlE.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlE, visible: false, utcOffsetMinutes: 480),
        size: const Size(1048, 720),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('flow-side-return-loop')), findsOneWidget);
    expect(find.byKey(const ValueKey('flow-inline-return-pill')), findsNothing);
    final sideLoop = find.byKey(const ValueKey('flow-side-return-loop'));
    final retText = tester.widget<Text>(find.descendant(of: sideLoop, matching: find.text('退回 1 次')));
    final fixedText = tester.widget<Text>(find.descendant(of: sideLoop, matching: find.text('已修复')));
    final colors = TapTheme.colorsOf(tester.element(sideLoop));
    expect(retText.style?.color, colors.mutedFg);
    expect(fixedText.style?.color, colors.mutedFg);
    expect(retText.style?.color, isNot(colors.destructive));

    // 2. 手機端（390×844 與 360×800）：與電腦端一致在右側畫虛線退回回路並標「退回 1 次」「已修复」（次要字色）；大字號退回單欄時保留連接線標註。
    for (final mobileSize in [const Size(390, 844), const Size(360, 800)]) {
      await tester.binding.setSurfaceSize(mobileSize);
      await tester.pumpWidget(
        _wrapApp(
          TeamFlowDiagramView(controller: ctrlE, visible: false, utcOffsetMinutes: 480),
          mobile: true,
          size: mobileSize,
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('flow-side-return-loop')), findsOneWidget);
      expect(find.byKey(const ValueKey('flow-inline-return-pill')), findsNothing);
      final mobileSideLoop = find.byKey(const ValueKey('flow-side-return-loop'));
      final mRetText = tester.widget<Text>(find.descendant(of: mobileSideLoop, matching: find.text('退回 1 次')));
      expect(mRetText.style?.color, TapTheme.colorsOf(tester.element(mobileSideLoop)).mutedFg);
    }

    await tester.binding.setSurfaceSize(const Size(360, 800));
    await tester.pumpWidget(
      _wrapApp(
        MediaQuery(
          data: const MediaQueryData(size: Size(360, 800), textScaler: TextScaler.linear(1.6)),
          child: TeamFlowDiagramView(controller: ctrlE, visible: false, utcOffsetMinutes: 480),
        ),
        mobile: true,
        size: const Size(360, 800),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('flow-inline-return-pill')), findsOneWidget);
  });

  testWidgets('手機端：進度行顯示「已完成 x/y 项 · 同时进行 N 项 · 已进行 …」且窄屏先省時間，頂部寫「另有 2 项待处理」並右推全部需求清單', (tester) async {
    // 1. 場景 d 手機（390×844）完整顯示進度與用時；極窄寬度（235×844）先省略「已进行 …」，保留任務進度。
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final ctrlPhoneD = TeamFlowDiagramController(
      api: FakeApi(),
      teamId: 'demo',
      initialSnapshot: _sample(samples, 'd'),
    );
    addTearDown(ctrlPhoneD.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlPhoneD, visible: false, utcOffsetMinutes: 480),
        mobile: true,
        size: const Size(390, 844),
      ),
    );
    await tester.pump();
    expect(find.text('已完成 14/24 项 · 同时进行 10 项 · 已进行 1 小时 48 分'), findsOneWidget);

    await tester.binding.setSurfaceSize(const Size(235, 844));
    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlPhoneD, visible: false, utcOffsetMinutes: 480),
        mobile: true,
        size: const Size(235, 844),
      ),
    );
    await tester.pump();
    expect(find.text('已完成 14/24 项 · 同时进行 10 项'), findsOneWidget);
    expect(find.textContaining('已进行 1 小时 48 分'), findsNothing);

    // 2. 場景 e 手機（390×844）：頂部寫「另有 2 项待处理 ›」，點擊 R17 切換條右推整頁需求清單（含等你处理、进行中、已完成与已关闭、+ 新建需求）。
    await tester.binding.setSurfaceSize(const Size(390, 844));
    final ctrlPhoneE = TeamFlowDiagramController(
      api: FakeApi(),
      teamId: 'demo',
      initialSnapshot: _sample(samples, 'e'),
    );
    addTearDown(ctrlPhoneE.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(
          controller: ctrlPhoneE,
          visible: false,
          utcOffsetMinutes: 480,
          onPrefillNewRequirement: () {},
        ),
        mobile: true,
        size: const Size(390, 844),
      ),
    );
    await tester.pump();
    expect(find.text('另有 2 项待处理 ›'), findsOneWidget);
    expect(find.textContaining('项待确认'), findsNothing);
    expect(find.text('已完成 3/4 项 · 退回过 1 次 · 已进行 52 分钟'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('team-flow-mobile-req-picker')));
    await tester.pumpAndSettle();
    expect(find.text('等你处理 (2)'), findsOneWidget);
    expect(find.text('进行中 (6)'), findsOneWidget);
    expect(find.textContaining('已完成与已关闭'), findsOneWidget);
    expect(find.text('+ 新建需求'), findsOneWidget);
  });

  testWidgets('沒有控制權（leaderControlAvailable=false）時三個返工決定按鈕均停用，且決定卡顯示「切换到这台」', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final api = FakeApi();
    final ctrlC = TeamFlowDiagramController(api: api, teamId: 'demo', initialSnapshot: _sample(samples, 'c'));
    addTearDown(ctrlC.dispose);

    var takeControlCalls = 0;
    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(
          controller: ctrlC,
          visible: false,
          leaderControlAvailable: false,
          onTakeLeaderControl: () => takeControlCalls++,
          utcOffsetMinutes: 480,
        ),
        size: const Size(1280, 860),
      ),
    );
    await tester.pump();

    final gateCard = find.byKey(const ValueKey('flow-rework-gate-card'));
    expect(gateCard, findsOneWidget);
    final switchBtn = find.descendant(of: gateCard, matching: find.text('切换到这台'));
    expect(switchBtn, findsOneWidget);

    final semHandle = tester.ensureSemantics();
    try {
      for (final (key, semLabel) in [
        ('rework-gate-retry-btn', '再试一次'),
        ('rework-gate-reassign-toggle', '换人做'),
        ('rework-gate-pause-btn', '先停下'),
      ]) {
        final semNode = tester.getSemantics(find.bySemanticsLabel(semLabel));
        expect(semNode.flagsCollection.isButton, isTrue);
        expect(semNode.flagsCollection.isEnabled, Tristate.isFalse, reason: '无控制权时「$semLabel」必须停用');
        await tester.tap(find.byKey(ValueKey(key)));
        await tester.pump();
      }
      expect(api.postBodies, isEmpty);
      expect(find.byKey(const ValueKey('rework-gate-candidate-picker')), findsNothing);
    } finally {
      semHandle.dispose();
    }

    await tester.tap(switchBtn);
    await tester.pump();
    expect(takeControlCalls, 1);
  });

  testWidgets('「需求」右上角三項切換（按需求｜按时间｜动态）：390 寬不縮字、直接 @成员 與回覆在动态可見、點通知跳动态不跳回对话', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final api = FakeApi()
      ..answer = (method, path) {
        if (path.contains('/flow')) return samples['a'];
        if (path.startsWith('/teams/demo')) {
          return {
            'id': 'demo',
            'name': '读书笔记开发组',
            'projectId': 'p1',
            'revision': 10,
            'lastSeq': 2,
            'flowPendingCount': 2,
            'members': [
              {'sessionId': 's0', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'running'},
              {'sessionId': 'm1', 'displayName': '前端开发', 'role': 'member', 'agent': 'claude', 'liveState': 'running'},
            ],
            'events': [
              {
                'seq': 1,
                'kind': 'user_msg',
                'sessionId': 's0',
                'taskId': null,
                'createdAt': 1800001000000,
                'payload': {'text': '@前端开发 请顺手核对夜间模式书签浮层的边框对比度。', 'targetSessionId': 'm1', 'targetName': '前端开发'},
              },
              {
                'seq': 2,
                'kind': 'reply',
                'sessionId': 'm1',
                'taskId': null,
                'createdAt': 1800001060000,
                'payload': {'text': '已核对书签浮层边框对比度，浅深色均达 4.8:1，无需额外改码。', 'replyKey': 'rk-direct-1'},
              },
            ],
            'tasks': [],
          };
        }
        return {'ok': true};
      };

    final space = _makeSpace(
      api,
      capabilities: {'teamFlowDiagram': 1, 'teamFlowGates': 1, 'teamTimeline': 1, 'teamDashboard': true},
    );
    final draft = TextEditingController();
    final focus = FocusNode();
    final revealedKeys = <String>[];
    late BuildContext capturedCtx;

    final lead = TeamLead(
      space: space,
      setup: TeamLeadSetup(teamId: 'demo', onOpenSession: (_) {}, onArchived: () {}),
      draft: draft,
      focus: focus,
      contextOf: () => capturedCtx,
      onMissing: (_) {},
      reveal: revealedKeys.add,
      openInspector: (_, {verifyJob}) {},
    );
    addTearDown(() {
      lead.dispose();
      space.dispose();
      draft.dispose();
      focus.dispose();
    });

    lead.showTab(LeaderTab.flow);

    Widget buildHarness({required int unread}) => _wrapApp(
      Builder(
        builder: (ctx) {
          capturedCtx = ctx;
          return ListenableBuilder(
            listenable: Listenable.merge([lead, lead.controller]),
            builder: (ctx, _) => lead.scope(
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TeamLeadTabs(tab: lead.tab, unread: unread, dashboard: true, onSelect: lead.showTab),
                  if (lead.tab == LeaderTab.chat)
                    TeamNoticeLine(
                      key: const ValueKey('test-notice-line'),
                      label: '1 条成员进展',
                      onTap: () => lead.showNotice('insert:msg:1'),
                    ),
                  if (lead.tab == LeaderTab.team)
                    Expanded(
                      child: ListView(children: [for (final ins in lead.inserts()) Builder(builder: ins.builder)]),
                    ),
                ],
              ),
            ),
          );
        },
      ),
      mobile: true,
      size: const Size(390, 844),
    );

    await tester.pumpWidget(buildHarness(unread: 3));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 1. 手機 390 寬兩條切換條同時容納、零水平溢出，且所有標籤字號保持 12.0714 不縮小。
    for (final (cellKey, label) in [
      ('leader-tab:chat', '对话'),
      ('leader-tab:flow', '需求'),
      ('leader-tab:dashboard', '统计'),
      ('flow-mode:byRequirement', '按需求'),
      ('flow-mode:byTime', '按时间'),
      ('flow-mode:activity', '动态'),
    ]) {
      final cellFinder = find.byKey(ValueKey(cellKey));
      expect(cellFinder, findsOneWidget, reason: '缺少分页项「$label」');
      final cellRect = tester.getRect(cellFinder);
      expect(cellRect.left, greaterThanOrEqualTo(0));
      expect(cellRect.right, lessThanOrEqualTo(390));
      final texts = tester.widgetList<Text>(find.descendant(of: cellFinder, matching: find.text(label))).toList();
      expect(texts, isNotEmpty, reason: '缺少分页标签文字「$label」');
      for (final textWidget in texts) {
        expect(textWidget.style?.fontSize, closeTo(12.0714, 0.001), reason: '「$label」字号不得缩小');
      }
    }

    // 2. 「动态」未讀角標使用常規暖灰（c.mutedFg），不使用琥珀色（c.warning）。
    final colors = TapTheme.colorsOf(capturedCtx);
    final activityBadgeText = tester
        .widgetList<Text>(
          find.descendant(of: find.byKey(const ValueKey('flow-mode:activity')), matching: find.text('3')),
        )
        .first;
    expect(activityBadgeText.style?.color, colors.mutedFg);
    expect(activityBadgeText.style?.color, isNot(colors.warning));

    // 3. 點擊「动态」切到 LeaderTab.team，左邊「需求」與右邊「动态」同時高亮，直接 @成员 的訊息與回覆在动态可見。
    await tester.tap(find.byKey(const ValueKey('flow-mode:activity')));
    await tester.pumpAndSettle();
    expect(lead.tab, LeaderTab.team);
    expect(find.textContaining('请顺手核对夜间模式书签浮层的边框对比度'), findsWidgets);
    expect(find.textContaining('已核对书签浮层边框对比度，浅深色均达 4.8:1'), findsWidgets);

    final semHandle = tester.ensureSemantics();
    try {
      expect(tester.getSemantics(find.bySemanticsLabel('需求，2 项待处理')).flagsCollection.isSelected, Tristate.isTrue);
      expect(tester.getSemantics(find.bySemanticsLabel('动态，3 条未读')).flagsCollection.isSelected, Tristate.isTrue);
    } finally {
      semHandle.dispose();
    }

    // 點「按时间」與「按需求」切回 LeaderTab.flow 並更新 flowMode。
    await tester.tap(find.byKey(const ValueKey('flow-mode:byTime')));
    await tester.pump();
    expect(lead.tab, LeaderTab.flow);
    expect(lead.flowMode, TeamFlowMode.byTime);

    await tester.tap(find.byKey(const ValueKey('flow-mode:byRequirement')));
    await tester.pump();
    expect(lead.tab, LeaderTab.flow);
    expect(lead.flowMode, TeamFlowMode.byRequirement);

    // 4. 從「对话」點擊「收到团队通知」切到「动态」並定位目標訊息，後續收到更新不會跳回「对话」。
    lead.showTab(LeaderTab.chat);
    await tester.pump();
    expect(lead.tab, LeaderTab.chat);
    expect(find.text('收到团队通知：1 条成员进展'), findsOneWidget);

    revealedKeys.clear();
    await tester.tap(find.text('收到团队通知：1 条成员进展'));
    await tester.pump();
    await tester.pump();
    expect(lead.tab, LeaderTab.team);
    expect(revealedKeys, isNotEmpty);
    expect(revealedKeys.last, startsWith('insert:'));

    // 模擬後續 space 與 controller 收到新進度通知，tab 必須穩定留在 LeaderTab.team。
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    space.notifyListeners();
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    lead.controller.notifyListeners();
    await tester.pump();
    expect(lead.tab, LeaderTab.team);
  });

  testWidgets('零需求空白頁顯示「查看动态／查看任务」雙按鈕；有未歸入需求進行中任務時在桌面左欄與手機全部需求列表顯示計數並跳轉', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 1. 團隊完全沒有需求：顯示引導文案與「查看动态」「查看任务」兩個按鈕。
    final emptySnap = FlowDiagramSnapshot.fromJson(const {
      'schema': 1,
      'teamId': 'demo',
      'revision': 1,
      'asOf': 1800000000000,
      'pendingCount': 0,
      'members': <Object?>[],
      'requirements': <Object?>[],
      'ended': {'total': 0, 'items': <Object?>[]},
      'selected': null,
    });
    final emptyCtrl = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: emptySnap);
    addTearDown(emptyCtrl.dispose);

    var openActivityCalls = 0;
    var openTasksCalls = 0;
    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(
          controller: emptyCtrl,
          visible: false,
          onOpenActivity: () => openActivityCalls++,
          onOpenTasksInspector: () => openTasksCalls++,
        ),
        size: const Size(1280, 860),
      ),
    );
    await tester.pump();

    expect(find.text('暂无需求。未归入需求的任务可在「动态」或任务清单中查看。'), findsOneWidget);
    expect(find.text('暂无需求记录'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('flow-empty-open-activity')));
    await tester.pump();
    expect(openActivityCalls, 1);
    await tester.tap(find.byKey(const ValueKey('flow-empty-open-tasks')));
    await tester.pump();
    expect(openTasksCalls, 1);

    // 2. 有需求且 N == 0 時不顯示「未归入需求」列；N > 0 時桌面左欄「进行中」末尾顯示「未归入需求（3 项进行中）」並可點擊打開任務清單。
    final ctrlA = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'a'));
    addTearDown(ctrlA.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(
          controller: ctrlA,
          visible: false,
          unassignedActiveTaskCount: 0,
          onOpenTasksInspector: () => openTasksCalls++,
          utcOffsetMinutes: 480,
        ),
        size: const Size(1280, 860),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('req-rail-unassigned-tasks')), findsNothing);
    expect(find.textContaining('未归入需求'), findsNothing);

    openTasksCalls = 0;
    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(
          controller: ctrlA,
          visible: false,
          unassignedActiveTaskCount: 3,
          onOpenTasksInspector: () => openTasksCalls++,
          utcOffsetMinutes: 480,
        ),
        size: const Size(1280, 860),
      ),
    );
    await tester.pump();
    expect(find.text('未归入需求（3 项进行中）'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('req-rail-unassigned-tasks')));
    await tester.pump();
    expect(openTasksCalls, 1);

    // 3. 手機端（390×844）「全部需求」推入列表同樣在「进行中」末尾顯示「未归入需求（2 项进行中）」，點擊關閉列表並打開任務清單。
    await tester.binding.setSurfaceSize(const Size(390, 844));
    final ctrlPhoneE = TeamFlowDiagramController(
      api: FakeApi(),
      teamId: 'demo',
      initialSnapshot: _sample(samples, 'e'),
    );
    addTearDown(ctrlPhoneE.dispose);

    openTasksCalls = 0;
    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(
          controller: ctrlPhoneE,
          visible: false,
          unassignedActiveTaskCount: 2,
          onOpenTasksInspector: () => openTasksCalls++,
          utcOffsetMinutes: 480,
        ),
        mobile: true,
        size: const Size(390, 844),
      ),
    );
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('team-flow-mobile-req-picker')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('未归入需求（2 项进行中）'), 120, scrollable: find.byType(Scrollable).last);
    expect(find.text('未归入需求（2 项进行中）'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('req-rail-unassigned-tasks')));
    await tester.pumpAndSettle();
    expect(openTasksCalls, 1);
  });

  testWidgets('手機完整流程圖：小節點起點、雙欄分支（場景 c 左右分支＋審查獨立節點＋退回虛線＋三按鈕首屏完整）、場景 d 十項與下一步首屏全露、360 寬與大字體相容', (tester) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 1. 場景 a（390×844）：起點為緊湊小節點，雙欄並排，節點高度 >= 44 且不含模型文字，點按節點推入步驟詳情後才顯示模型與說明。
    await tester.binding.setSurfaceSize(const Size(390, 844));
    final ctrlA = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'a'));
    addTearDown(ctrlA.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlA, visible: false, utcOffsetMinutes: 480),
        mobile: true,
        size: const Size(390, 844),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    final originRect = tester.getRect(find.byKey(const ValueKey('flow-mobile-origin-small-node')));
    expect(originRect.width, lessThan(320.0), reason: '手机起点缩成紧凑小节点，不占整宽大卡');
    expect(find.text('同时进行 2 项'), findsOneWidget);
    final aLeft = tester.getRect(find.byKey(const ValueKey('flow-node:task:T2')));
    final aRight = tester.getRect(find.byKey(const ValueKey('flow-node:task:T3')));
    expect(aLeft.right, lessThan(aRight.left), reason: '同时进行的任务并排为左右两栏');
    expect(aLeft.height, greaterThanOrEqualTo(44.0));
    expect(aRight.height, greaterThanOrEqualTo(44.0));
    expect(find.textContaining('Opus 5.5'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('flow-node:task:T3')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Opus 5.5'), findsWidgets, reason: '点按节点推入步骤详情后显示模型');

    // 2. 場景 c：
    // (a) 390×844 加上真實 iPhone 安全區（上 59、下 34）：左右兩條分支靠上對齊、左卡自然收束不留空，
    //     右側「开发 · 第 3 轮 → 审查」上下獨立節點帶退回虛線；打開需求後（含自動捲動）三個決定按鈕完整可見、三段說明自然換行零截斷。
    const expectedDescriptions = ['继续交由后端开发按最新审查意见执行第 4 轮修改', '保留当前代码分支与审查记录，改派其他成员接手', '暂停此项任务不再继续返工，保留代码现场'];
    const safe390 = EdgeInsets.only(top: 59, bottom: 34);
    final ctrlC = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'c'));
    addTearDown(ctrlC.dispose);

    await tester.binding.setSurfaceSize(const Size(390, 844));
    await tester.pumpWidget(
      _wrapApp(
        SafeArea(
          child: Column(
            children: [
              const SizedBox(height: 96),
              Expanded(child: TeamFlowDiagramView(controller: ctrlC, visible: false, utcOffsetMinutes: 480)),
              const SizedBox(height: 114),
            ],
          ),
        ),
        mobile: true,
        size: const Size(390, 844),
        padding: safe390,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final cLeftQuota = tester.getRect(find.byKey(const ValueKey('flow-node:task:T6')));
    final cRightDev = tester.getRect(find.byKey(const ValueKey('flow-node:task:T11')));
    final cRightRev = tester.getRect(find.byKey(const ValueKey('flow-node:review:22')));
    final cMergeArrow = tester.getRect(find.byKey(const ValueKey('flow-parallel-merge-arrow')));
    final cGateCard = tester.getRect(find.byKey(const ValueKey('flow-rework-gate-card')));
    expect(cLeftQuota.right, lessThan(cRightDev.left), reason: '场景 c 左右两条分支并排');
    expect(cLeftQuota.top, closeTo(cRightDev.top, 0.5), reason: '场景 c 左右首卡靠上对齐');
    expect(cLeftQuota.height, lessThan(cRightDev.height - 6.0), reason: '左边月度分布与分享长图依自身单行标题自然收束、不留空块');
    expect(cRightDev.bottom, lessThan(cRightRev.top), reason: '右边开发第 3 轮与审查是上下两个独立节点');
    expect(cMergeArrow.top, greaterThanOrEqualTo(cRightRev.bottom - 0.1), reason: '汇合虚线必须自审查卡片底边开始，不可伸入卡片内');
    expect(cGateCard.top - cRightRev.bottom, greaterThanOrEqualTo(14.0), reason: '审查卡片与决定卡之间保持不少于 14 像素的汇合线空隙');
    expect(cLeftQuota.height, greaterThanOrEqualTo(44.0));
    expect(cRightDev.height, greaterThanOrEqualTo(44.0));
    expect(cRightRev.height, greaterThanOrEqualTo(44.0));
    expect(find.byKey(const ValueKey('flow-branch-return-loop')), findsOneWidget);

    for (final desc in expectedDescriptions) {
      final descFinder = find.text(desc);
      expect(descFinder, findsOneWidget, reason: '场景 c 的决策说明必须存在：$desc');
      final descTextWidget = tester.widget<Text>(descFinder);
      expect(descTextWidget.maxLines, isNull, reason: '说明一律自然换行完整显示、不限制行数');
      final descPara = tester.renderObject<RenderParagraph>(descFinder);
      expect(descPara.didExceedMaxLines, isFalse, reason: '390×844（含安全区）三段说明不可被省略截断：$desc');
      final descRect = tester.getRect(descFinder);
      expect(descRect.top, greaterThanOrEqualTo(59.0 + 96.0));
      expect(descRect.bottom, lessThanOrEqualTo(844.0 - 34.0 - 114.0));
    }
    for (final btnKey in ['rework-gate-retry-btn', 'rework-gate-reassign-toggle', 'rework-gate-pause-btn']) {
      final btnRect = tester.getRect(find.byKey(ValueKey(btnKey)));
      expect(btnRect.top, greaterThanOrEqualTo(59.0 + 96.0));
      expect(btnRect.bottom, lessThanOrEqualTo(844.0 - 34.0 - 114.0), reason: '390×844（含安全区）三个按钮必须完整可见：$btnKey');
    }

    // (b) 375×667 小屏同樣驗證：打開場景 c 後自動捲到決定卡，三個按鈕完整可見且三段說明均完整無截斷。
    const safe375 = EdgeInsets.only(top: 20);
    final ctrlC375 = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'c'));
    addTearDown(ctrlC375.dispose);
    await tester.binding.setSurfaceSize(const Size(375, 667));
    await tester.pumpWidget(
      _wrapApp(
        SafeArea(
          child: Column(
            children: [
              const SizedBox(height: 96),
              Expanded(
                child: TeamFlowDiagramView(
                  key: const ValueKey('flow-c-375x667'),
                  controller: ctrlC375,
                  visible: false,
                  utcOffsetMinutes: 480,
                ),
              ),
              const SizedBox(height: 114),
            ],
          ),
        ),
        mobile: true,
        size: const Size(375, 667),
        padding: safe375,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    for (final desc in expectedDescriptions) {
      final descFinder = find.text(desc);
      expect(descFinder, findsOneWidget);
      expect(tester.widget<Text>(descFinder).maxLines, isNull);
      expect(tester.renderObject<RenderParagraph>(descFinder).didExceedMaxLines, isFalse);
      final descRect = tester.getRect(descFinder);
      expect(descRect.top, greaterThanOrEqualTo(20.0 + 96.0));
      expect(descRect.bottom, lessThanOrEqualTo(667.0 - 114.0), reason: '375×667 三段说明完整可见且无截断：$desc');
    }
    for (final btnKey in ['rework-gate-retry-btn', 'rework-gate-reassign-toggle', 'rework-gate-pause-btn']) {
      final btnRect = tester.getRect(find.byKey(ValueKey(btnKey)));
      expect(btnRect.top, greaterThanOrEqualTo(20.0 + 96.0));
      expect(btnRect.bottom, lessThanOrEqualTo(667.0 - 114.0), reason: '375×667 打开后自动卷至决定卡，三个按钮完整可见：$btnKey');
    }

    // 3. 場景 d（390×844，同樣扣除頂部與底部輸入卡高度）：第一眼完整看到全部 10 項同時進行任務與「下一步」，且「下一步」改用整寬單行不拆字。
    await tester.binding.setSurfaceSize(const Size(390, 844));
    final ctrlD = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'd'));
    addTearDown(ctrlD.dispose);

    await tester.pumpWidget(
      _wrapApp(
        Column(
          children: [
            const SizedBox(height: 96),
            Expanded(child: TeamFlowDiagramView(controller: ctrlD, visible: false, utcOffsetMinutes: 480)),
            const SizedBox(height: 114),
          ],
        ),
        mobile: true,
        size: const Size(390, 844),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    for (final n in ctrlD.snapshot!.selected!.nodes.where((n) => n.isRunning)) {
      final r = tester.getRect(find.byKey(ValueKey('flow-node:${n.id}')));
      expect(r.height, greaterThanOrEqualTo(44.0));
      expect(r.bottom, lessThanOrEqualTo(844.0 - 114.0), reason: '场景 d 手机第一眼必须完整看到 ${n.title}');
    }
    const nextStepText = '第 2 批审查 → 全量整合验证 → 合入';
    final nextStepFinder = find.text(nextStepText);
    expect(nextStepFinder, findsOneWidget);
    final nextStepPara = tester.renderObject<RenderParagraph>(nextStepFinder);
    final nextStepBoxes = nextStepPara.getBoxesForSelection(
      const TextSelection(baseOffset: 0, extentOffset: nextStepText.length),
    );
    expect(nextStepBoxes.map((b) => (b.top / 10).round()).toSet().length, 1, reason: '场景 d 下一步改用整宽单行显示，不把「合入」拆成两行');
    final nextStepRect = tester.getRect(nextStepFinder);
    expect(nextStepRect.height, lessThan(24.0));
    expect(nextStepRect.bottom, lessThanOrEqualTo(844.0 - 114.0), reason: '场景 d 手机第一眼同时看到下一步');

    // 4. 360×800 窄屏雙欄零溢出，且 360×800 + 系統字體放大（1.5x）自動退回單欄、不縮字並保留退回虛線與連接箭頭。
    await tester.binding.setSurfaceSize(const Size(360, 800));
    for (final key in ['a', 'c', 'd', 'e']) {
      final ctrl360 = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, key));
      await tester.pumpWidget(
        _wrapApp(
          TeamFlowDiagramView(controller: ctrl360, visible: false, utcOffsetMinutes: 480),
          mobile: true,
          size: const Size(360, 800),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: '360 宽场景 $key 零溢出');
      ctrl360.dispose();
    }

    final ctrlCBigFont = TeamFlowDiagramController(
      api: FakeApi(),
      teamId: 'demo',
      initialSnapshot: _sample(samples, 'c'),
    );
    addTearDown(ctrlCBigFont.dispose);
    await tester.pumpWidget(
      _wrapApp(
        MediaQuery(
          data: const MediaQueryData(size: Size(360, 800), textScaler: TextScaler.linear(1.5)),
          child: TeamFlowDiagramView(controller: ctrlCBigFont, visible: false, utcOffsetMinutes: 480),
        ),
        mobile: true,
        size: const Size(360, 800),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    final bigLeft = tester.getRect(find.byKey(const ValueKey('flow-node:task:T6')));
    final bigRight = tester.getRect(find.byKey(const ValueKey('flow-node:task:T11')));
    expect(bigLeft.bottom, lessThan(bigRight.top), reason: '大字号下自动退回单栏堆叠避免拥挤重叠');
    expect(find.byKey(const ValueKey('flow-branch-return-loop')), findsOneWidget, reason: '退回单栏时仍保留退回虚线');
  });

  testWidgets('三頁制待處理不漏算需求外審批：側欄「待处理 N」與自動展開、需求角標、狀態列差額與點擊直達（涵蓋 7 種情境）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // A. 側欄（手機多團隊預設折起無告警團隊）：無開放需求但成員等批准時顯示「待处理 1」並自動展開該團隊；舊內核無 attentionCount 亦不漏算。
    final sbApi = FakeApi();
    final sbSpace = _makeSpace(sbApi, capabilities: {'teamFlowDiagram': 1, 'teamFlowGates': 1, 'teamWatchdog': true})
      ..loaded = true
      ..projectsLoaded = true
      ..projects = const [Project(id: 'p1', name: 'notes-app', path: '/srv/notes-app')]
      ..sessions = [
        Session.fromJson(const {
          'id': 's-idle-lead',
          'projectId': 'p1',
          'agent': 'claude',
          'status': 'running',
          'teamId': 't-idle',
          'teamName': '平静组',
          'memberName': '统筹',
        }),
        Session.fromJson(const {
          'id': 's-wait-lead',
          'projectId': 'p1',
          'agent': 'claude',
          'status': 'running',
          'teamId': 't-wait',
          'teamName': '无需求组',
          'memberName': '统筹',
        }),
        Session.fromJson(const {
          'id': 'm-wait',
          'projectId': 'p1',
          'agent': 'codex',
          'status': 'running',
          'teamId': 't-wait',
          'teamName': '无需求组',
          'memberName': '后端成员',
        }),
      ]
      ..teams = [
        TeamSummary.fromJson(const {
          'id': 't-idle',
          'name': '平静组',
          'projectId': 'p1',
          'stats': {'pendingItems': 0, 'flowPendingCount': 0, 'attentionCount': 0},
          'members': [
            {'sessionId': 's-idle-lead', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'idle'},
            {'sessionId': 'm-idle', 'displayName': '平静成员', 'role': 'member', 'agent': 'claude', 'liveState': 'idle'},
          ],
        }),
        TeamSummary.fromJson(const {
          'id': 't-wait',
          'name': '无需求组',
          'projectId': 'p1',
          'stats': {'pendingItems': 1, 'flowPendingCount': 0, 'attentionCount': 1, 'waitingApprovals': 1},
          'members': [
            {'sessionId': 's-wait-lead', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'idle'},
            {
              'sessionId': 'm-wait',
              'displayName': '后端成员',
              'role': 'member',
              'agent': 'codex',
              'liveState': 'waiting_approval',
              'pendingApprovals': 1,
            },
          ],
        }),
      ];
    final sbWorkspace = _SidebarTestWorkspace(sbSpace);
    addTearDown(() {
      sbWorkspace.dispose();
      sbSpace.dispose();
    });

    await tester.pumpWidget(
      _wrapApp(
        SizedBox(
          width: 320,
          height: 844,
          child: Sidebar(
            workspace: sbWorkspace,
            activeId: 's-idle-lead',
            openIds: const {'s-idle-lead'},
            activeTeamId: 't-idle',
            mobile: true,
            onSelect: (_) {},
            onSelectTeam: (_) {},
            onNew: (_) {},
            onClose: () {},
            onMissing: (_) {},
          ),
        ),
        mobile: true,
        size: const Size(390, 844),
      ),
    );
    await tester.pump();
    expect(find.text('待处理 1'), findsOneWidget, reason: '无开放需求但成员等批准时侧栏顶部须显示「待处理 1」');
    expect(find.text('后端成员'), findsOneWidget, reason: '手机多团队时有需求外待处理的非当前团队须自动展开');

    // 舊執行內核沒有 attentionCount 欄位（flowPendingCount: 0, pendingItems: 1）時，側欄仍顯示「待处理 1」並保持展開。
    sbSpace.teams = [
      sbSpace.teams.first,
      TeamSummary.fromJson(const {
        'id': 't-wait',
        'name': '无需求组',
        'projectId': 'p1',
        'stats': {'pendingItems': 1, 'flowPendingCount': 0, 'waitingApprovals': 1},
        'members': [
          {'sessionId': 's-wait-lead', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'idle'},
          {
            'sessionId': 'm-wait',
            'displayName': '后端成员',
            'role': 'member',
            'agent': 'codex',
            'liveState': 'waiting_approval',
            'pendingApprovals': 1,
          },
        ],
      }),
    ];
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    sbSpace.notifyListeners();
    await tester.pump();
    expect(find.text('待处理 1'), findsOneWidget, reason: '旧内核无 attentionCount 时不可因 flowPendingCount=0 漏算');
    expect(find.text('后端成员'), findsOneWidget);

    // B. 狀態列、需求頁籤角標與點擊直達（逐一驗證 7 種情境）。
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    Future<void> verifyScenario({
      required String label,
      required Map<String, Object?> teamDetail,
      required Map<String, Object?> flowSnapshot,
      List<Session> sessions = const [],
      required int expectedFlowBadge,
      required int expectedStatusPending,
      LeaderTab? expectedClickTab,
      String? expectedRevealedPrefix,
    }) async {
      final api = FakeApi()
        ..answer = (method, path) {
          if (path.contains('/flow')) return flowSnapshot;
          if (path.startsWith('/teams/demo')) return teamDetail;
          return {'ok': true};
        };
      final space =
          _makeSpace(
              api,
              capabilities: {'teamFlowDiagram': 1, 'teamFlowGates': 1, 'teamTimeline': 1, 'teamWatchdog': true},
            )
            ..sessions = sessions
            ..teams = [TeamSummary.fromJson(teamDetail)];
      final draft = TextEditingController();
      final focus = FocusNode();
      final revealed = <String>[];
      late BuildContext capturedCtx;
      final lead = TeamLead(
        space: space,
        setup: TeamLeadSetup(teamId: 'demo', onOpenSession: (_) {}, onArchived: () {}),
        draft: draft,
        focus: focus,
        contextOf: () => capturedCtx,
        onMissing: (_) {},
        reveal: revealed.add,
        openInspector: (_, {verifyJob}) {},
        screenSessionId: 's0',
      );
      lead.showTab(LeaderTab.flow);

      await tester.pumpWidget(
        _wrapApp(
          Builder(
            builder: (ctx) {
              capturedCtx = ctx;
              return ListenableBuilder(
                listenable: Listenable.merge([lead, lead.controller]),
                builder: (ctx, _) => lead.scope(
                  Column(
                    children: [
                      TeamLeadTabs(tab: lead.tab, unread: 0, dashboard: false, onSelect: lead.showTab),
                      TeamStatusItems(
                        lead: lead,
                        open: false,
                        onToggle: () {},
                        onClose: () {},
                        onPending: lead.showPending,
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(lead.flowPendingCount, expectedFlowBadge, reason: '$label：需求分页角标');
      if (expectedStatusPending == 0) {
        expect(find.textContaining('待处理'), findsNothing, reason: '$label：状态栏不应重复显示需求内待处理');
      } else {
        expect(find.text('$expectedStatusPending 待处理'), findsOneWidget, reason: '$label：状态栏应显示需求外待处理数');
        if (expectedClickTab != null) {
          revealed.clear();
          await tester.tap(find.text('$expectedStatusPending 待处理'));
          await tester.pump();
          await tester.pump();
          expect(lead.tab, expectedClickTab, reason: '$label：点击状态栏待处理跳转分页');
          if (expectedRevealedPrefix != null) {
            expect(revealed, isNotEmpty, reason: '$label：点击状态栏待处理应定位目标项');
            expect(revealed.last, startsWith(expectedRevealedPrefix), reason: '$label：定位键');
          }
        }
      }

      await tester.pumpWidget(const SizedBox());
      lead.dispose();
      space.dispose();
      draft.dispose();
      focus.dispose();
    }

    const emptyFlow = {
      'schema': 1,
      'teamId': 'demo',
      'revision': 1,
      'asOf': 1800000000000,
      'pendingCount': 0,
      'members': <Object?>[],
      'requirements': <Object?>[],
      'ended': {'total': 0, 'items': <Object?>[]},
      'selected': null,
    };
    const baseMembers = [
      {'sessionId': 's0', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'running'},
      {'sessionId': 'm1', 'displayName': '前端成员', 'role': 'member', 'agent': 'claude', 'liveState': 'waiting_approval'},
      {'sessionId': 'm2', 'displayName': '后端成员', 'role': 'member', 'agent': 'codex', 'liveState': 'waiting_approval'},
    ];

    // 1. 沒有開放需求但成員等批准 → 需求角標 0、狀態列「1 待处理」、點了到「动态」定位成員審批。
    await verifyScenario(
      label: '无开放需求但成员等批准',
      flowSnapshot: emptyFlow,
      teamDetail: {
        'id': 'demo',
        'name': '无需求团队',
        'projectId': 'p1',
        'revision': 2,
        'lastSeq': 1,
        'requirements': const <Object?>[],
        'stats': {'pendingItems': 1, 'flowPendingCount': 0, 'attentionCount': 1, 'waitingApprovals': 1},
        'members': baseMembers,
        'tasks': [
          {
            'id': 't-unassigned',
            'teamId': 'demo',
            'code': 'T01',
            'assigneeSessionId': 'm1',
            'title': '临时修复',
            'status': 'waiting_approval',
            'createdAt': 1000,
            'updatedAt': 1000,
          },
        ],
        'events': [
          {
            'seq': 1,
            'teamId': 'demo',
            'kind': 'approval',
            'sessionId': 'm1',
            'taskId': 't-unassigned',
            'createdAt': 1500,
            'payload': {'approvalId': 'ap-no-req', 'tool': 'Bash', 'summary': 'echo hi', 'resolved': false},
          },
        ],
      },
      expectedFlowBadge: 0,
      expectedStatusPending: 1,
      expectedClickTab: LeaderTab.team,
      expectedRevealedPrefix: 'insert:',
    );

    // 2. 直接 @成员 的審批（有開放需求 R1 但無待決，審批無任務歸屬）→ 需求角標 0、狀態列「1 待处理」、點了到「动态」。
    await verifyScenario(
      label: '直接 @成员 的审批',
      flowSnapshot: {
        ...emptyFlow,
        'requirements': [
          {'id': 'R1', 'title': '需求一', 'status': 'open', 'pendingWaitIds': <String>[], 'updatedAt': 2000},
        ],
      },
      teamDetail: {
        'id': 'demo',
        'name': '团队',
        'projectId': 'p1',
        'revision': 3,
        'lastSeq': 1,
        'requirements': [
          {'id': 'R1', 'title': '需求一', 'status': 'open', 'createdAt': 1000, 'updatedAt': 2000},
        ],
        'stats': {'pendingItems': 1, 'flowPendingCount': 0, 'attentionCount': 1, 'waitingApprovals': 1},
        'members': baseMembers,
        'tasks': const <Object?>[],
        'events': [
          {
            'seq': 1,
            'teamId': 'demo',
            'kind': 'approval',
            'sessionId': 'm2',
            'taskId': null,
            'createdAt': 2100,
            'payload': {'approvalId': 'ap-dm', 'tool': 'Bash', 'summary': 'pwd', 'resolved': false},
          },
        ],
      },
      expectedFlowBadge: 0,
      expectedStatusPending: 1,
      expectedClickTab: LeaderTab.team,
      expectedRevealedPrefix: 'insert:',
    );

    // 3. 統籌自己在等使用者 → 需求角標 0、狀態列「1 待处理」、點了到「对话」底部（chatLatest）。
    await verifyScenario(
      label: '统筹自己在等',
      flowSnapshot: emptyFlow,
      sessions: [
        Session.fromJson(const {
          'id': 's0',
          'projectId': 'p1',
          'agent': 'claude',
          'status': 'running',
          'cli': {'state': 'waiting', 'since': 3000},
        }),
      ],
      teamDetail: {
        'id': 'demo',
        'name': '团队',
        'projectId': 'p1',
        'revision': 4,
        'lastSeq': 1,
        'requirements': const <Object?>[],
        'stats': {'pendingItems': 1, 'flowPendingCount': 0, 'attentionCount': 1, 'waitingApprovals': 1},
        'members': const [
          {
            'sessionId': 's0',
            'displayName': '统筹',
            'role': 'leader',
            'agent': 'claude',
            'liveState': 'waiting_approval',
          },
          {'sessionId': 'm1', 'displayName': '前端成员', 'role': 'member', 'agent': 'claude', 'liveState': 'idle'},
        ],
        'tasks': const <Object?>[],
        'events': [
          {
            'seq': 1,
            'teamId': 'demo',
            'kind': 'approval',
            'sessionId': 's0',
            'taskId': null,
            'createdAt': 3000,
            'payload': {'approvalId': 'ap-leader', 'tool': 'Bash', 'summary': 'git status', 'resolved': false},
          },
        ],
      },
      expectedFlowBadge: 0,
      expectedStatusPending: 1,
      expectedClickTab: LeaderTab.chat,
      expectedRevealedPrefix: chatLatest,
    );

    // 4. 統籌無法接收通知 → 需求角標 0、狀態列「1 待处理」、點了到「动态」異常列。
    await verifyScenario(
      label: '统筹无法接收通知',
      flowSnapshot: emptyFlow,
      teamDetail: {
        'id': 'demo',
        'name': '团队',
        'projectId': 'p1',
        'revision': 5,
        'lastSeq': 0,
        'requirements': const <Object?>[],
        'watchdog': {'pendingLeaderNotices': 1, 'oldestPendingAt': 1000, 'leaderBlockReason': 'offline'},
        'stats': {'pendingItems': 1, 'flowPendingCount': 0, 'attentionCount': 1},
        'members': const [
          {'sessionId': 's0', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'ended'},
          {'sessionId': 'm1', 'displayName': '前端成员', 'role': 'member', 'agent': 'claude', 'liveState': 'idle'},
        ],
        'tasks': const <Object?>[],
        'events': const <Object?>[],
      },
      expectedFlowBadge: 0,
      expectedStatusPending: 1,
      expectedClickTab: LeaderTab.team,
      expectedRevealedPrefix: 'insert:issue:leader-unavailable',
    );

    // 5. 只有返工決定關卡（全在開放需求 R1 內）→ 需求角標 1、狀態列不重複顯示待處理。
    await verifyScenario(
      label: '只有返工决定关卡',
      flowSnapshot: {
        ...emptyFlow,
        'pendingCount': 1,
        'requirements': [
          {
            'id': 'R1',
            'title': '需求一',
            'status': 'open',
            'pendingWaitIds': ['D1'],
            'updatedAt': 4000,
          },
        ],
      },
      teamDetail: {
        'id': 'demo',
        'name': '团队',
        'projectId': 'p1',
        'revision': 6,
        'lastSeq': 0,
        'requirements': [
          {'id': 'R1', 'title': '需求一', 'status': 'open', 'createdAt': 1000, 'updatedAt': 4000},
        ],
        'stats': {'pendingItems': 0, 'flowPendingCount': 1, 'attentionCount': 1},
        'members': const [
          {'sessionId': 's0', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'running'},
          {'sessionId': 'm1', 'displayName': '前端成员', 'role': 'member', 'agent': 'claude', 'liveState': 'idle'},
        ],
        'tasks': const <Object?>[],
        'events': const <Object?>[],
      },
      expectedFlowBadge: 1,
      expectedStatusPending: 0,
    );

    // 6. 需求內與需求外同時有待處理（R1 任務 T01 的較早審批 ap-in ＋ 需求外 @成员 的較晚審批 ap-out）：
    // 需求角標 1、狀態列只顯示差額「1 待处理」，點擊狀態列必須定位需求外的 ap-out（到「动态」，不留在「需求」也不定位 ap-in）。
    await verifyScenario(
      label: '需求内与需求外同时有待处理',
      flowSnapshot: {
        ...emptyFlow,
        'pendingCount': 1,
        'requirements': [
          {
            'id': 'R1',
            'title': '需求一',
            'status': 'open',
            'pendingWaitIds': ['approval:ap-in'],
            'updatedAt': 5000,
          },
        ],
      },
      teamDetail: {
        'id': 'demo',
        'name': '团队',
        'projectId': 'p1',
        'revision': 7,
        'lastSeq': 2,
        'requirements': [
          {'id': 'R1', 'title': '需求一', 'status': 'open', 'createdAt': 1000, 'updatedAt': 5000},
        ],
        'stats': {'pendingItems': 2, 'flowPendingCount': 1, 'attentionCount': 2, 'waitingApprovals': 2},
        'members': baseMembers,
        'tasks': [
          {
            'id': 't-r1',
            'teamId': 'demo',
            'code': 'T01',
            'requirementId': 'R1',
            'assigneeSessionId': 'm1',
            'title': '需求内任务',
            'status': 'waiting_approval',
            'createdAt': 1000,
            'updatedAt': 4500,
          },
        ],
        'events': [
          {
            'seq': 1,
            'teamId': 'demo',
            'kind': 'approval',
            'sessionId': 'm1',
            'taskId': 't-r1',
            'createdAt': 4500,
            'payload': {'approvalId': 'ap-in', 'tool': 'Bash', 'summary': 'cargo test', 'resolved': false},
          },
          {
            'seq': 2,
            'teamId': 'demo',
            'kind': 'approval',
            'sessionId': 'm2',
            'taskId': null,
            'createdAt': 5000,
            'payload': {'approvalId': 'ap-out', 'tool': 'Bash', 'summary': 'ls -la', 'resolved': false},
          },
        ],
      },
      expectedFlowBadge: 1,
      expectedStatusPending: 1,
      expectedClickTab: LeaderTab.team,
      expectedRevealedPrefix: 'insert:wait:approval:ap-out',
    );

    // 7. 舊執行內核沒有 attentionCount 新欄位（flowPendingCount: 0, pendingItems: 1）→ 狀態列仍顯示「1 待处理」並直達「动态」。
    await verifyScenario(
      label: '旧内核无 attentionCount 新栏位',
      flowSnapshot: emptyFlow,
      teamDetail: {
        'id': 'demo',
        'name': '旧核团队',
        'projectId': 'p1',
        'revision': 8,
        'lastSeq': 1,
        'requirements': const <Object?>[],
        'stats': {'pendingItems': 1, 'flowPendingCount': 0, 'waitingApprovals': 1},
        'members': baseMembers,
        'tasks': const <Object?>[],
        'events': [
          {
            'seq': 1,
            'teamId': 'demo',
            'kind': 'approval',
            'sessionId': 'm2',
            'taskId': null,
            'createdAt': 6000,
            'payload': {'approvalId': 'ap-legacy', 'tool': 'Bash', 'summary': 'whoami', 'resolved': false},
          },
        ],
      },
      expectedFlowBadge: 0,
      expectedStatusPending: 1,
      expectedClickTab: LeaderTab.team,
      expectedRevealedPrefix: 'insert:wait:approval:ap-legacy',
    );
  });
}
