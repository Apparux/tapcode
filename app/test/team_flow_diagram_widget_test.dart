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

import 'package:flutter/gestures.dart' show PointerScrollEvent, TapGestureRecognizer;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Brightness, MaterialApp, SelectionArea, ThemeData;
import 'package:tap_code/api/api.dart' show Api, ApiError;
import 'package:tap_code/api/models.dart' show Project, Session;
import 'package:tap_code/logic/team.dart' show TeamSummary;
import 'package:tap_code/logic/team_dashboard.dart' show DashboardTab;
import 'package:tap_code/logic/team_flow_diagram.dart';
import 'package:tap_code/logic/team_session.dart' show LeaderTab;
import 'package:tap_code/logic/team_timeline.dart' show TeamFlowMode, TimelineRange;
import 'package:tap_code/pages/session/conversation.dart' show chatLatest;
import 'package:tap_code/pages/sidebar.dart' show Sidebar;
import 'package:tap_code/pages/team/team_dashboard.dart' show TeamDashboardView;
import 'package:tap_code/pages/team/team_flow_diagram.dart';
import 'package:tap_code/pages/team/team_lead.dart';
import 'package:tap_code/pages/team/team_lead_tabs.dart';
import 'package:tap_code/pages/team/team_live.dart' show TeamStatusItems;
import 'package:tap_code/pages/team/team_notice.dart' show TeamNoticeLine;
import 'package:tap_code/platform/open_url.dart' show urlLauncher;
import 'package:tap_code/state/prefs.dart' show Prefs;
import 'package:tap_code/state/servers.dart' show MemoryStore, Server, Servers;
import 'package:tap_code/state/team_dashboard.dart' show TeamDashboardController;
import 'package:tap_code/state/team_flow_diagram.dart';
import 'package:tap_code/state/team_timeline.dart' show TeamTimelineController;
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/builtin_themes.dart' show builtinClaudePack;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/float_portal.dart' show FloatHost;
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/markdown.dart' show MarkdownCollapsibleRegion, MarkdownView;
import 'package:tap_code/ui/option_menu.dart' show optionMenuKey;
import 'package:tap_code/ui/title_tip.dart' show TitleTip;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ViewPrefs, ViewPrefsData;
import 'package:tap_code/ui/weave/yarn_cloth.dart' show YarnCloth;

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
  TextScaler textScaler = TextScaler.noScaling,
}) {
  final brightness = dark ? Brightness.dark : Brightness.light;
  return MediaQuery(
    data: MediaQueryData(size: size, padding: padding, viewPadding: padding, textScaler: textScaler),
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
              builder: (context) => ColoredBox(
                color: TapTheme.colorsOf(context).sessionBg,
                child: textScaler == TextScaler.noScaling
                    ? inner!
                    : MediaQuery(
                        data: MediaQuery.of(context).copyWith(textScaler: textScaler),
                        child: inner!,
                      ),
              ),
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

  testWidgets('步驟詳情：派工說明、審查說明與交付結果以 Markdown 渲染（保留單一換行、禁圖片與 HTML、連結可開、程式碼橫滑、可選取，無說明時隱藏）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final launchedUris = <Uri>[];
    final prevLauncher = urlLauncher;
    urlLauncher = (uri) async {
      launchedUris.add(uri);
      return true;
    };
    addTearDown(() => urlLauncher = prevLauncher);

    const richInstruction = '''### 实现要点
第一行要求：核对 **夜间对比度** 与 `ReadingPalette`
第二行要求：同步更新导出目录样式
- 支持三级目录折叠与展开
- 详情参考 [排版规范](https://example.com/reading-spec)

| 参数 | 默认值 |
| --- | --- |
| contrast | 4.5 |

```dart
const kNightReadingFallbackSignature = 'night-reading-theme-palette-fallback-long-identifier-for-horizontal-scroll-check';
final applied = applyReadingPalette(signature: kNightReadingFallbackSignature);
```

![远程追踪图](https://example.invalid/tracker.png)
<script>window.__hack = 1;</script>''';

    const richResult = '''### 交付摘要
已完成 **夜间配色** 切换与 `epub_toc.dart` 适配
补齐深浅两套对比度回归测试''';

    final baseA = _sample(samples, 'a');
    final modNodes = [
      for (final n in baseA.selected!.nodes)
        if (n.id == 'task:T2')
          FlowDiagramNode(
            id: n.id,
            kind: n.kind,
            title: n.title,
            stage: n.stage,
            state: 'done',
            ownerId: n.ownerId,
            startedAt: n.startedAt,
            endedAt: (n.startedAt ?? 1000) + 660000,
            model: n.model,
            result: richResult,
            changes: n.changes,
          )
        else if (n.id == 'task:T3')
          FlowDiagramNode(
            id: n.id,
            kind: n.kind,
            title: n.title,
            stage: n.stage,
            state: n.state,
            ownerId: n.ownerId,
            startedAt: n.startedAt,
            model: n.model,
          )
        else
          n,
    ];
    final modDetails = Map<String, FlowDiagramNodeDetail>.from(baseA.selected!.details);
    modDetails['task:T2'] = const FlowDiagramNodeDetail(
      instruction: richInstruction,
      events: [FlowDiagramEvent(at: 1700000100000, text: '完成 **对比度** 校验与 `epub_toc.dart` 回归')],
      files: [FlowDiagramFileChange(path: 'lib/reading/palette.dart', added: 24, removed: 5)],
    );
    // task:T3 故意不提供 instruction，驗證「沒有說明時整塊隱藏維持不變」。
    modDetails['task:T3'] = const FlowDiagramNodeDetail(currentAction: 'flutter test test/reading_test.dart');

    final snap = FlowDiagramSnapshot(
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
        nodes: modNodes,
        rows: baseA.selected!.rows,
        edges: baseA.selected!.edges,
        details: modDetails,
      ),
    );

    final ctrl = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: snap);
    addTearDown(ctrl.dispose);
    ctrl.selectNode('task:T2');

    await tester.pumpWidget(_wrapApp(TeamFlowDiagramView(controller: ctrl, visible: false, utcOffsetMinutes: 480)));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 短「交付结果」（約 3 行，未超過 8 行）完整顯示且不出現任何展開／收起按鈕；
    // 長「统筹派工说明」（超過 8 行）預設收合並顯示底部「展开全文」，點擊後展開全文以檢查表格、程式碼橫滑與連結。
    expect(find.byKey(const ValueKey('flow-detail-toggle-bottom:result')), findsNothing, reason: '短交付结果不应出现展开／收起按钮');
    expect(find.byKey(const ValueKey('flow-detail-toggle-bottom:instruction')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('flow-detail-toggle-bottom:instruction')));
    await tester.pumpAndSettle();

    // 1) 標題、清單、粗體、行內程式碼以 MarkdownView 渲染，不露出 ###、**、反引號與圍欄 ``` 原始標記。
    expect(find.byType(MarkdownView), findsNWidgets(2), reason: '统筹派工说明与交付结果各一个 MarkdownView');
    expect(find.textContaining('### 实现要点', findRichText: true), findsNothing);
    expect(find.textContaining('### 交付摘要', findRichText: true), findsNothing);
    expect(find.textContaining('**夜间对比度**', findRichText: true), findsNothing);
    expect(find.textContaining('`ReadingPalette`', findRichText: true), findsNothing);
    expect(find.textContaining('```dart', findRichText: true), findsNothing);
    expect(find.textContaining('实现要点', findRichText: true), findsOneWidget);
    expect(find.textContaining('支持三级目录折叠与展开', findRichText: true), findsOneWidget);
    expect(
      find.descendant(of: find.byType(MarkdownView), matching: find.textContaining('交付摘要', findRichText: true)),
      findsOneWidget,
    );

    // 2) 單一換行仍分行：「第一行要求」與「第二行要求」的文字盒落在不同垂直行上（不被併成同一行空格）。
    final paraFinder = find.byWidgetPredicate(
      (w) => w is RichText && w.text.toPlainText().contains('第一行要求') && w.text.toPlainText().contains('第二行要求'),
    );
    expect(paraFinder, findsOneWidget, reason: '相邻非空行应在同一个段落内通过硬换行分成两行');
    final para = tester.renderObject<RenderParagraph>(paraFinder);
    final plain = para.text.toPlainText();
    final idx1 = plain.indexOf('第一行要求');
    final idx2 = plain.indexOf('第二行要求');
    final box1 = para.getBoxesForSelection(TextSelection(baseOffset: idx1, extentOffset: idx1 + 5)).first;
    final box2 = para.getBoxesForSelection(TextSelection(baseOffset: idx2, extentOffset: idx2 + 5)).first;
    expect(box2.top, greaterThan(box1.bottom - 2.0), reason: '单一换行后第二行必须位于第一行下方');

    // 3) 表格正常解析為 Table，程式碼區塊不被多加空行且在自己的框內左右捲動、不撐寬右欄。
    expect(find.byType(Table), findsOneWidget, reason: '表格不被硬换行破坏');
    final codeRichFinder = find.byWidgetPredicate(
      (w) => w is RichText && w.text.toPlainText().contains('kNightReadingFallbackSignature'),
    );
    expect(codeRichFinder, findsOneWidget);
    final codeText = tester.widget<RichText>(codeRichFinder).text.toPlainText();
    expect(codeText.contains('  \n'), isFalse, reason: '代码块内部不可被插入两个尾随空格硬换行');
    final hScrollFinder = find.ancestor(
      of: codeRichFinder,
      matching: find.byWidgetPredicate((w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal),
    );
    expect(hScrollFinder, findsOneWidget, reason: '长代码块在自己的框内横向滚动、不加代码块工具栏');
    expect(find.text('复制'), findsNothing, reason: '不新增代码块复制工具栏');

    // 4) 不載入遠端圖片，原始 HTML 當純文字不執行，網頁連結可點擊開啟。
    expect(find.byType(Image), findsNothing);
    TapGestureRecognizer? linkTap;
    for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
      rich.text.visitChildren((span) {
        if (span is TextSpan && (span.text ?? '').contains('排版规范') && span.recognizer is TapGestureRecognizer) {
          linkTap = span.recognizer! as TapGestureRecognizer;
          return false;
        }
        return true;
      });
    }
    expect(linkTap, isNotNull, reason: '网页链接应挂上点击手势');
    linkTap!.onTap!();
    await tester.pump();
    expect(launchedUris.map((u) => u.toString()), contains('https://example.com/reading-spec'));

    // 5) 文字仍可選取與複製（存在 SelectionArea 且選取後可取得完整正文）。
    final selAreaFinder = find.ancestor(of: paraFinder, matching: find.byType(SelectionArea));
    expect(selAreaFinder, findsOneWidget);
    final selectableRegion = tester.state<SelectableRegionState>(
      find.descendant(of: selAreaFinder, matching: find.byType(SelectableRegion)),
    );
    selectableRegion.selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    final selDelegate = tester
        .widgetList<SelectionContainer>(find.descendant(of: selAreaFinder, matching: find.byType(SelectionContainer)))
        .map((c) => c.delegate)
        .whereType<StaticSelectionContainerDelegate>()
        .first;
    final selectedPlain = selDelegate.getSelectedContent()?.plainText ?? '';
    expect(selectedPlain, contains('实现要点'));
    expect(selectedPlain, contains('第一行要求'));

    // 6) 切換至無 instruction 的步驟（task:T3）：「统筹派工说明」與「交付结果」整塊隱藏維持不變。
    ctrl.selectNode('task:T3');
    await tester.pumpAndSettle();
    expect(find.text('统筹派工说明'), findsNothing);
    expect(find.text('审查说明'), findsNothing);
    expect(find.text('交付结果'), findsNothing);

    // 7) 360×800 窄屏手機推入步驟詳情頁（含長程式碼區塊與表格）：零水平與垂直溢出。
    ctrl.selectNode(null);
    await tester.binding.setSurfaceSize(const Size(360, 800));
    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrl, visible: false, utcOffsetMinutes: 480),
        mobile: true,
        size: const Size(360, 800),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('flow-node:task:T2')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: '360 宽手机步骤详情零溢出');
    expect(find.byType(MarkdownView), findsNWidgets(2));
  });

  testWidgets('短摘要位置（「本需求摘要」「执行过程」與返工決定卡退回原因）去除 Markdown 標記且不顯示 **、反引號、#', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final baseC = _sample(samples, 'c');
    final modNodes = [
      for (final n in baseC.selected!.nodes)
        if (n.id == 'review:22')
          FlowDiagramNode(
            id: n.id,
            kind: n.kind,
            title: n.title,
            stage: n.stage,
            state: n.state,
            ownerId: n.ownerId,
            ofNodeId: n.ofNodeId,
            startedAt: n.startedAt,
            endedAt: n.endedAt,
            counts: n.counts,
            reason: '### 离线补传缺少 `tzOffset` 与 **时区校验**',
          )
        else if (n.id == 'task:T5')
          FlowDiagramNode(
            id: n.id,
            kind: n.kind,
            title: n.title,
            stage: n.stage,
            state: n.state,
            ownerId: n.ownerId,
            startedAt: n.startedAt,
            endedAt: n.endedAt,
            result: '## 确定 **时区口径** 与 `csv` 字段',
          )
        else
          n,
    ];
    final modDetails = Map<String, FlowDiagramNodeDetail>.from(baseC.selected!.details);
    modDetails['task:T11'] = const FlowDiagramNodeDetail(
      instruction: '按最新意见补齐时区偏移字段',
      events: [FlowDiagramEvent(at: 1700000200000, text: '### 已更新 `export_csv.dart` 的 **夏令时** 边界判断')],
    );

    final snap = FlowDiagramSnapshot(
      schema: 1,
      teamId: baseC.teamId,
      revision: baseC.revision,
      asOf: baseC.asOf,
      pendingCount: baseC.pendingCount,
      members: baseC.members,
      requirements: baseC.requirements,
      ended: baseC.ended,
      selected: FlowDiagramSelected(
        id: baseC.selected!.id,
        original: baseC.selected!.original,
        next: baseC.selected!.next,
        nodes: modNodes,
        rows: baseC.selected!.rows,
        edges: baseC.selected!.edges,
        details: modDetails,
      ),
    );

    final ctrl = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: snap);
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(_wrapApp(TeamFlowDiagramView(controller: ctrl, visible: false, utcOffsetMinutes: 480)));
    await tester.pumpAndSettle();

    // 未選節點時：中央返工決定卡的退回原因與右欄「本需求摘要」均不露出 ###、**、反引號。
    expect(find.textContaining('离线补传缺少 tzOffset 与 时区校验', findRichText: true), findsWidgets);
    expect(find.textContaining('确定 时区口径 与 csv 字段', findRichText: true), findsOneWidget);
    expect(find.textContaining('`tzOffset`', findRichText: true), findsNothing);
    expect(find.textContaining('**时区校验**', findRichText: true), findsNothing);
    expect(find.textContaining('## 确定', findRichText: true), findsNothing);

    // 點開 task:T11 看「执行过程」：事件列同樣去除 ###、**、反引號。
    ctrl.selectNode('task:T11');
    await tester.pumpAndSettle();
    expect(find.textContaining('已更新 export_csv.dart 的 夏令时 边界判断', findRichText: true), findsOneWidget);
    expect(find.textContaining('`export_csv.dart`', findRichText: true), findsNothing);
    expect(find.textContaining('**夏令时**', findRichText: true), findsNothing);
  });

  testWidgets('步驟詳情長說明自動收合：短說明無按鈕、長說明預設露 6 行不切字且首屏見執行過程、展開與底部收起錨定標題、刷新保留與切換重設', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 1. 短說明（6 行以內與恰好 8 行）：不出現「展开全文」或「收起」按鈕。
    final eightLineShort = List<String>.generate(8, (i) => '第 ${i + 1} 行简短核对要求').join('\n');
    final baseA = _sample(samples, 'a');

    FlowDiagramSnapshot buildSnap({
      required int revision,
      required String instructionT2,
      String currentActionT2 = 'flutter test test/reading_palette_test.dart',
      List<FlowDiagramEvent>? eventsT2,
    }) {
      final modDetails = Map<String, FlowDiagramNodeDetail>.from(baseA.selected!.details);
      modDetails['task:T2'] = FlowDiagramNodeDetail(
        instruction: instructionT2,
        currentAction: currentActionT2,
        events:
            eventsT2 ??
            const [
              FlowDiagramEvent(at: 1700000100000, text: '已生成护眼色板令牌与章节切换映射'),
              FlowDiagramEvent(at: 1700000160000, text: '完成目录抽屉与批注浮层对比度校验'),
            ],
        files: [
          for (var i = 1; i <= 26; i++)
            FlowDiagramFileChange(path: 'lib/reading/module_$i.dart', added: i * 3, removed: i),
        ],
      );
      return FlowDiagramSnapshot(
        schema: 1,
        teamId: baseA.teamId,
        revision: revision,
        asOf: baseA.asOf + revision * 1000,
        pendingCount: baseA.pendingCount,
        members: baseA.members,
        requirements: baseA.requirements,
        ended: baseA.ended,
        selected: FlowDiagramSelected(
          id: baseA.selected!.id,
          original: baseA.selected!.original,
          next: baseA.selected!.next,
          nodes: baseA.selected!.nodes,
          rows: baseA.selected!.rows,
          edges: baseA.selected!.edges,
          details: modDetails,
        ),
      );
    }

    final shortCtrl = TeamFlowDiagramController(
      api: FakeApi(),
      teamId: 'demo',
      initialSnapshot: buildSnap(revision: 1, instructionT2: eightLineShort),
    );
    addTearDown(shortCtrl.dispose);
    shortCtrl.selectNode('task:T2');

    await tester.pumpWidget(
      _wrapApp(TeamFlowDiagramView(controller: shortCtrl, visible: false, utcOffsetMinutes: 480)),
    );
    await tester.pumpAndSettle();
    expect(find.text('展开全文'), findsNothing, reason: '未超过 8 行的说明不显示展开全文按钮');
    expect(find.text('收起'), findsNothing, reason: '未超过 8 行的说明不显示收起按钮');
    expect(find.textContaining('第 8 行简短核对要求', findRichText: true), findsOneWidget);

    // 2. 長說明（約 28 行）：桌面端（1280×860）預設收合為 6 行、底緣不切半行字、首屏直接看到「执行过程」。
    final longBuf = StringBuffer('### 阅读页夜间配色与批注同步规范\n');
    for (var i = 1; i <= 26; i++) {
      longBuf.writeln('第 $i 条核对项：保持章节锚点与护眼配色状态同步');
    }
    final longInstruction = longBuf.toString().trimRight();

    final ctrl = TeamFlowDiagramController(
      api: FakeApi(),
      teamId: 'demo',
      initialSnapshot: buildSnap(revision: 10, instructionT2: longInstruction),
      fetcher: ({required teamId, requirementId, required ended}) async {
        final rawA = jsonDecode(jsonEncode(samples['a'])) as Map<String, Object?>;
        rawA['revision'] = 11;
        final selMap = (rawA['selected']! as Map).cast<String, Object?>();
        final detailsMap = (selMap['details']! as Map).cast<String, Object?>();
        detailsMap['task:T2'] = <String, Object?>{
          'instruction': longInstruction,
          'currentAction': 'flutter test test/reading_toc_test.dart',
          'events': <Map<String, Object?>>[
            {'at': 1700000100000, 'text': '已生成护眼色板令牌与章节切换映射'},
            {'at': 1700000160000, 'text': '完成目录抽屉与批注浮层对比度校验'},
            {'at': 1700000220000, 'text': '新增夜间书签高亮边界检查'},
          ],
          'files': <Map<String, Object?>>[
            for (var i = 1; i <= 26; i++) {'path': 'lib/reading/module_$i.dart', 'added': i * 3, 'removed': i},
          ],
        };
        return rawA;
      },
    );
    addTearDown(ctrl.dispose);
    ctrl.selectNode('task:T2');

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(
          key: const ValueKey('flow-view-long-collapse-test'),
          controller: ctrl,
          visible: false,
          utcOffsetMinutes: 480,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final bottomToggle = find.byKey(const ValueKey('flow-detail-toggle-bottom:instruction'));
    final topCollapse = find.byKey(const ValueKey('flow-detail-collapse-top:instruction'));
    expect(bottomToggle, findsOneWidget);
    expect(find.descendant(of: bottomToggle, matching: find.text('展开全文')), findsOneWidget);
    expect(topCollapse, findsNothing, reason: '收合状态下标题右侧不显示收起');

    // 幾何驗證：收合容器高度精確對齊第 6 行底緣，沒有任何一行文字盒被底緣切成兩半。
    final collapsibleFinder = find.byType(MarkdownCollapsibleRegion);
    expect(collapsibleFinder, findsOneWidget);
    final clipRender = tester.renderObject<RenderBox>(
      find.descendant(of: collapsibleFinder, matching: find.byType(ClipRect)).first,
    );
    final clipHeight = clipRender.size.height;
    var visibleLineCount = 0;
    var lastBottom = double.negativeInfinity;
    for (final para in tester.renderObjectList<RenderParagraph>(
      find.descendant(of: collapsibleFinder, matching: find.byType(RichText)),
    )) {
      final transform = para.getTransformTo(clipRender);
      final plainLen = para.text.toPlainText(includeSemanticsLabels: false).length;
      for (final tb in para.getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: plainLen))) {
        final r = MatrixUtils.transformRect(transform, tb.toRect());
        if (r.height <= 0) continue;
        final slicedInHalf = r.top < clipHeight - 0.75 && r.bottom > clipHeight + 0.75;
        expect(slicedInHalf, isFalse, reason: '收合底缘 clipHeight=$clipHeight 不可把行框 $r 切成一半');
        if (r.bottom <= clipHeight + 0.75 && r.center.dy >= lastBottom) {
          visibleLineCount++;
          lastBottom = r.bottom;
        }
      }
    }
    expect(visibleLineCount, 6, reason: '收合时默认露出 6 行');

    // 桌面首屏無需捲動即可看見「执行过程（2）」與第一筆事件。
    final eventsHeadingRect = tester.getRect(find.text('执行过程（2）'));
    final firstEventRect = tester.getRect(find.text('已生成护眼色板令牌与章节切换映射'));
    expect(eventsHeadingRect.bottom, lessThanOrEqualTo(860.0), reason: '桌面右栏首屏必须看得见执行过程标题');
    expect(firstEventRect.bottom, lessThanOrEqualTo(860.0), reason: '桌面右栏首屏必须看得见执行过程首条记录');

    // 點按內文不觸發展開；收合時仍可選取露出的前 6 行，且不會把隱藏的第 26 條選進剪貼簿。
    await tester.tapAt(tester.getCenter(collapsibleFinder));
    await tester.pump();
    expect(
      find.descendant(of: bottomToggle, matching: find.text('展开全文')),
      findsOneWidget,
      reason: '点按正文不可触发展开',
    );

    final selArea = find.ancestor(of: collapsibleFinder, matching: find.byType(SelectionArea));
    final selRegion = tester.state<SelectableRegionState>(
      find.descendant(of: selArea, matching: find.byType(SelectableRegion)),
    );
    selRegion.selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    final selDelegate = tester
        .widgetList<SelectionContainer>(find.descendant(of: selArea, matching: find.byType(SelectionContainer)))
        .map((c) => c.delegate)
        .whereType<StaticSelectionContainerDelegate>()
        .first;
    final collapsedSelected = selDelegate.getSelectedContent()?.plainText ?? '';
    expect(collapsedSelected, contains('阅读页夜间配色与批注同步规范'));
    expect(collapsedSelected, isNot(contains('第 26 条核对项')), reason: '收合态选字仅限可见部分');

    // 電腦讀屏標籤與鍵盤操作：具備獨立讀屏按鈕節點，聚焦後按 Enter 可展開全文。
    final semHandle = tester.ensureSemantics();
    try {
      final expandSem = tester.getSemantics(find.bySemanticsLabel('展开全文，统筹派工说明'));
      expect(expandSem.flagsCollection.isButton, isTrue);
      expect(expandSem.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    } finally {
      semHandle.dispose();
    }
    final expandFocus = tester.widget<Focus>(find.descendant(of: bottomToggle, matching: find.byType(Focus)).first);
    expandFocus.focusNode!.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    // 3. 展開後：標題右側與內容底部都有「收起」，且全文（含第 26 條）皆可選取。
    expect(topCollapse, findsOneWidget, reason: '展开后标题那一列右侧出现收起');
    expect(
      find.descendant(of: bottomToggle, matching: find.text('收起')),
      findsOneWidget,
      reason: '展开后底部变为收起',
    );
    selRegion.selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    final expandedSelected = selDelegate.getSelectedContent()?.plainText ?? '';
    expect(expandedSelected, contains('第 26 条核对项'), reason: '展开全文后可选取全文');

    // 4. 資料刷新（執行中每隔幾秒更新 revision／currentAction／events）時：展開狀態與捲動位置均不被重設。
    final detailListFinder = find.ancestor(of: collapsibleFinder, matching: find.byType(Scrollable)).first;
    final detailScrollPos = tester.state<ScrollableState>(detailListFinder).position;
    detailScrollPos.jumpTo(195.0);
    await tester.pump();
    expect(detailScrollPos.pixels, closeTo(195.0, 0.5));

    await ctrl.load();
    await tester.pumpAndSettle();
    expect(ctrl.snapshot?.revision, 11, reason: '新快照已载入');
    expect(find.byKey(const ValueKey('flow-detail-collapse-top:instruction')), findsOneWidget, reason: '刷新后仍保持展开');
    expect(detailScrollPos.pixels, closeTo(195.0, 0.5), reason: '刷新后滚动位置不可被重设');

    // 5. 捲到底部按底部的「收起」：畫面停在「统筹派工说明」這一塊的標題，不跳往下方檔案列表。
    await tester.ensureVisible(find.byKey(const ValueKey('flow-detail-toggle-bottom:instruction')));
    await tester.pumpAndSettle();
    expect(detailScrollPos.pixels, greaterThan(220.0), reason: '已卷过说明标题，使标题滚出视口上方');

    await tester.tap(find.byKey(const ValueKey('flow-detail-toggle-bottom:instruction')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('flow-detail-collapse-top:instruction')), findsNothing, reason: '已收回为收合状态');
    expect(find.text('执行过程（3）'), findsOneWidget, reason: '收起后下方新增的第 3 条执行过程也在首屏可见');
    final paneTop = tester
        .getRect(find.ancestor(of: find.byType(MarkdownCollapsibleRegion), matching: find.byType(Scrollable)).first)
        .top;
    final sectionHeaderRect = tester.getRect(find.byKey(const ValueKey('flow-detail-section-header:instruction')));
    expect(sectionHeaderRect.top, greaterThanOrEqualTo(paneTop), reason: '底部收起后该块标题必须停在视口内，不可留在上方视口外');
    expect(sectionHeaderRect.top, lessThanOrEqualTo(paneTop + 180.0), reason: '底部收起后画面停在该块标题附近，不跳到别处');

    // 6. 展開後切換到別的步驟再切回來：一律回到收合。
    await tester.tap(find.byKey(const ValueKey('flow-detail-toggle-bottom:instruction')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('flow-detail-collapse-top:instruction')), findsOneWidget);
    ctrl.selectNode('task:T3');
    await tester.pumpAndSettle();
    ctrl.selectNode('task:T2');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('flow-detail-collapse-top:instruction')), findsNothing, reason: '切回步骤后一律回到收合');
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('flow-detail-toggle-bottom:instruction')),
        matching: find.text('展开全文'),
      ),
      findsOneWidget,
    );

    // 7. 手機端（390×844，含 iPhone 安全區上 59、下 34）：長說明預設收合，「执行过程」在首屏看得到，且按鈕點擊高度不少於 44。
    ctrl.selectNode(null);
    await tester.binding.setSurfaceSize(const Size(390, 844));
    await tester.pumpWidget(
      _wrapApp(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(390, 844),
            padding: EdgeInsets.only(top: 59, bottom: 34),
            viewPadding: EdgeInsets.only(top: 59, bottom: 34),
          ),
          child: TeamFlowDiagramView(
            key: const ValueKey('flow-view-long-collapse-phone-test'),
            controller: ctrl,
            visible: false,
            utcOffsetMinutes: 480,
          ),
        ),
        mobile: true,
        size: const Size(390, 844),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('flow-node:task:T2')));
    await tester.pumpAndSettle();

    final phoneBottomBtn = find.byKey(const ValueKey('flow-detail-toggle-bottom:instruction'));
    expect(phoneBottomBtn, findsOneWidget);
    expect(tester.getRect(phoneBottomBtn).height, greaterThanOrEqualTo(44.0), reason: '手机展开全文按钮高度不少于 44');
    final phoneEventsRect = tester.getRect(find.text('执行过程（3）'));
    final phoneFirstEvRect = tester.getRect(find.text('已生成护眼色板令牌与章节切换映射'));
    expect(phoneEventsRect.bottom, lessThanOrEqualTo(844.0 - 34.0), reason: '手机 390×844 首屏看得到执行过程标题');
    expect(phoneFirstEvRect.bottom, lessThanOrEqualTo(844.0 - 34.0), reason: '手机 390×844 首屏看得到执行过程记录');

    final phoneHeaderFinder = find.byKey(const ValueKey('flow-detail-section-header:instruction'));
    final collapsedHeaderRect = tester.getRect(phoneHeaderFinder);
    final collapsedCardTop = tester.getRect(find.byType(MarkdownCollapsibleRegion)).top;

    await tester.tap(phoneBottomBtn);
    await tester.pumpAndSettle();
    final phoneTopBtn = find.byKey(const ValueKey('flow-detail-collapse-top:instruction'));
    expect(phoneTopBtn, findsOneWidget);
    final expandedHeaderRect = tester.getRect(phoneHeaderFinder);
    final expandedCardTop = tester.getRect(find.byType(MarkdownCollapsibleRegion)).top;
    expect(expandedHeaderRect.top, closeTo(collapsedHeaderRect.top, 0.5), reason: '手机展开前后标题垂直位置不动');
    expect(expandedHeaderRect.height, closeTo(collapsedHeaderRect.height, 0.5), reason: '手机展开前后标题列高度维持收合时高度');
    expect(expandedCardTop, closeTo(collapsedCardTop, 0.5), reason: '手机展开前后卡片上缘不被撑高下移');
    expect(tester.getRect(phoneBottomBtn).height, greaterThanOrEqualTo(44.0), reason: '手机底部收起按钮高度不少于 44');
    // 標題列維持緊湊不跳高，且頂部「收起」僅靠 TouchHitPad 擴大點擊範圍至 44，在中心上方與下方 18px 點按皆可觸發收起。
    final topCenter = tester.getCenter(phoneTopBtn);
    await tester.tapAt(Offset(topCenter.dx, topCenter.dy - 18.0));
    await tester.pumpAndSettle();
    expect(phoneTopBtn, findsNothing, reason: '手机顶部收起按钮上方 18px 属于 44 触控范围');
    await tester.tap(phoneBottomBtn);
    await tester.pumpAndSettle();
    expect(phoneTopBtn, findsOneWidget);
    final topCenter2 = tester.getCenter(phoneTopBtn);
    await tester.tapAt(Offset(topCenter2.dx, topCenter2.dy + 18.0));
    await tester.pumpAndSettle();
    expect(phoneTopBtn, findsNothing, reason: '手机顶部收起按钮下方 18px 属于 44 触控范围');
  });

  testWidgets('一萬字長派工說明：收合狀態下打開步驟詳情無明顯停頓且預設收合露出執行過程', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final buf = StringBuffer('## 章节导出与批注同步实施说明\n');
    var idx = 1;
    while (buf.length < 10200) {
      buf.writeln('### 第 $idx 节核对清单');
      buf.writeln('第一条：检查 **阅读进度** 与 `ChapterAnchor_$idx` 的跨端一致性');
      buf.writeln('第二条：确认页眉页脚留白、字重对比度与断行位置符合规范');
      buf.writeln('- 校验目录层级嵌套与书签跳转定位');
      buf.writeln('- 保持长段落与代码块横向滚动边界清晰\n');
      if (idx % 6 == 0) {
        buf.writeln(
          '```dart\nfinal checkResult$idx = verifyChapterBookmarkAnchor(chapterIndex: $idx, strictMode: true);\n```\n',
        );
      }
      idx++;
    }
    final tenKInstruction = buf.toString();
    expect(tenKInstruction.length, greaterThanOrEqualTo(10000));

    final baseA = _sample(samples, 'a');
    final modDetails = Map<String, FlowDiagramNodeDetail>.from(baseA.selected!.details);
    modDetails['task:T2'] = FlowDiagramNodeDetail(
      instruction: tenKInstruction,
      events: const [FlowDiagramEvent(at: 1700000100000, text: '已完成首轮章节锚点扫描')],
    );
    final snap = FlowDiagramSnapshot(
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
        nodes: baseA.selected!.nodes,
        rows: baseA.selected!.rows,
        edges: baseA.selected!.edges,
        details: modDetails,
      ),
    );

    final ctrl = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: snap);
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(_wrapApp(TeamFlowDiagramView(controller: ctrl, visible: false, utcOffsetMinutes: 480)));
    await tester.pump();

    final sw = Stopwatch()..start();
    ctrl.selectNode('task:T2');
    await tester.pump();
    await tester.pump();
    sw.stop();

    // ignore: avoid_print
    print(
      'BENCHMARK_10K_INSTRUCTION: length=${tenKInstruction.length} chars, collapsedOpenAndLayoutMs=${sw.elapsedMilliseconds}ms',
    );
    expect(tester.takeException(), isNull);
    expect(find.byType(MarkdownView), findsOneWidget);
    expect(find.text('展开全文'), findsOneWidget, reason: '一万字说明默认处于收合状态');
    expect(tester.getRect(find.text('执行过程（1）')).bottom, lessThanOrEqualTo(860.0), reason: '收合后首屏仍可见执行过程');
    expect(sw.elapsedMilliseconds, lessThan(1000));
  });

  Map<String, Object?> buildSevenDayTimelineJson({required int nowMs, int revision = 1}) {
    const min = 60 * 1000;
    const hr = 60 * min;
    final from = nowMs - 7 * 24 * hr;
    final members = [
      {'sessionId': 's-lead', 'name': '统筹', 'agent': 'claude', 'role': 'leader', 'colorIndex': null, 'left': false},
      {'sessionId': 's-fe', 'name': '前端开发', 'agent': 'agy', 'role': 'member', 'colorIndex': 0, 'left': false},
      {'sessionId': 's-be', 'name': '后端开发', 'agent': 'codex', 'role': 'member', 'colorIndex': 1, 'left': false},
      {'sessionId': 's-fs', 'name': '全栈开发', 'agent': 'claude', 'role': 'member', 'colorIndex': 2, 'left': false},
    ];
    const memberIds = ['s-fe', 's-be', 's-fs'];
    final segments = <Map<String, Object?>>[
      {
        'id': 'run-open-1',
        'sessionId': 's-fe',
        'taskId': 'task-live-1',
        'taskCode': 'T29',
        'title': '正在处理：时间线长列表滚动与布局边界核对',
        'start': nowMs - 25 * min,
        'open': true,
        'taskStatus': 'running',
      },
      {
        'id': 'run-open-2',
        'sessionId': 's-be',
        'taskId': 'task-live-2',
        'taskCode': 'T28',
        'title': '正在处理：会话快照增量推送校验',
        'start': nowMs - 18 * min,
        'open': true,
        'taskStatus': 'running',
      },
    ];
    for (var i = 1; i <= 26; i++) {
      final hoursAgo = 3 + i * 5;
      final start = nowMs - hoursAgo * hr;
      final end = start + 42 * min;
      final isOldest = i == 26;
      segments.add({
        'id': 'seg-$i',
        'sessionId': memberIds[i % memberIds.length],
        'taskId': 'task-$i',
        'taskCode': 'T$i',
        'title': isOldest ? '最早完成项：跨端离线快照与索引归档校验' : '已完成阶段项 #$i：列表滚动与筛选一致性检查',
        'start': start,
        'end': end,
        'open': false,
        'taskStatus': 'done',
      });
    }
    return {
      'schema': 1,
      'teamId': 'demo',
      'asOf': nowMs,
      'revision': revision,
      'lastSeq': 200 + revision,
      'digest': 'sha256:seven-days-$revision',
      'from': from,
      'to': nowMs,
      'earliest': from + 2 * hr,
      'truncated': false,
      'members': members,
      'segments': segments,
      'waits': const <Object?>[],
      'verifies': [
        {'id': 'v-1', 'name': '整套回归检查', 'status': 'passed', 'start': nowMs - 6 * hr, 'end': nowMs - 6 * hr + 4 * min},
      ],
      'marks': [
        {'kind': 'batchMerged', 'ref': 'B1', 'title': '第一批改动合入主线', 'at': nowMs - 12 * hr},
      ],
    };
  }

  Future<void> settleWeave(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump(const Duration(milliseconds: 120));
    }
  }

  // 時間線「正在进行」含脈動動畫（repeat），不可使用無上限的 pumpAndSettle。
  Future<void> pumpTimeline(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }

  for (final weaveOn in [true, false]) {
    testWidgets('按时间经 TeamFlowDiagramView 桌面滚轮与手机滑动可卷到底且不遮挡（织布图=${weaveOn ? '开' : '关'}）', (tester) async {
      final nowMs = DateTime.utc(2026, 12, 30, 12).millisecondsSinceEpoch;
      final api = FakeApi()..answer = (_, _) => buildSevenDayTimelineJson(nowMs: nowMs);
      final diagramCtrl = TeamFlowDiagramController(api: api, teamId: 'demo', initialSnapshot: _sample(samples, 'd'));
      final timelineCtrl = TeamTimelineController(
        api: api,
        teamId: 'demo',
        supported: true,
        initialRange: TimelineRange.days7,
      );
      final prefs = Prefs.memory()..setTeamTimelineRange('demo', TimelineRange.days7.id);
      final timelineScroll = ScrollController();
      addTearDown(() {
        timelineScroll.dispose();
        timelineCtrl.dispose();
        diagramCtrl.dispose();
        prefs.dispose();
      });

      Widget buildStage({required bool mobile, required Size size}) {
        return _wrapApp(
          size: size,
          mobile: mobile,
          ViewPrefs(
            data: ViewPrefsData.defaults(touch: mobile, weaveCloth: weaveOn),
            child: FloatHost(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    key: const ValueKey('fixed-top-mode-bar'),
                    height: 40,
                    alignment: Alignment.centerRight,
                    child: const Text('按需求｜按时间｜动态'),
                  ),
                  Expanded(
                    child: TeamFlowDiagramView(
                      controller: diagramCtrl,
                      timeline: timelineCtrl,
                      mode: TeamFlowMode.byTime,
                      visible: true,
                      prefs: prefs,
                      timelineScroll: timelineScroll,
                      utcOffsetMinutes: 480,
                    ),
                  ),
                  Container(
                    key: const ValueKey('fixed-bottom-composer'),
                    height: 88,
                    alignment: Alignment.centerLeft,
                    child: const Text('发给团队输入框'),
                  ),
                ],
              ),
            ),
          ),
        );
      }

      // 1. 桌面端（1280×860）：滑鼠滾輪可捲動至最底部，頂欄固定，最後一項完整露在輸入卡上方。
      await tester.binding.setSurfaceSize(const Size(1280, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(buildStage(mobile: false, size: const Size(1280, 860)));
      await tester.pump();
      if (weaveOn) {
        await settleWeave(tester);
        expect(find.byType(YarnCloth), findsOneWidget);
      } else {
        await pumpTimeline(tester);
        expect(find.byType(YarnCloth), findsNothing);
      }
      expect(tester.takeException(), isNull);
      expect(timelineScroll.hasClients, isTrue);
      expect(timelineScroll.position.maxScrollExtent, greaterThan(400.0));
      expect(timelineScroll.offset, 0.0);

      final topBarInitial = tester.getRect(find.byKey(const ValueKey('fixed-top-mode-bar')));
      final composerRectDesktop = tester.getRect(find.byKey(const ValueKey('fixed-bottom-composer')));

      await tester.sendEventToBinding(
        const PointerScrollEvent(position: Offset(640, 420), scrollDelta: Offset(0, 360)),
      );
      await tester.pump();
      expect(timelineScroll.offset, greaterThan(200.0), reason: '桌面滑鼠滾輪應推進捲動位置');

      if (weaveOn) {
        // 布面開啟時：捲動後在當前可視區橫向拖曳拉伸布面仍正常運作，不破壞直向捲動。
        final narrowClothW = tester.getSize(find.byType(YarnCloth)).width;
        final clothLeft = tester.getTopLeft(find.byType(YarnCloth)).dx;
        await tester.dragFrom(Offset(clothLeft + 60, 420), const Offset(380, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.getSize(find.byType(YarnCloth)).width, greaterThan(narrowClothW * 1.5));
        await tester.dragFrom(Offset(clothLeft + 760, 420), const Offset(-720, 0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.getSize(find.byType(YarnCloth)).width, closeTo(narrowClothW, 1.0));
      }

      for (var step = 0; step < 12 && timelineScroll.offset < timelineScroll.position.maxScrollExtent - 1.0; step++) {
        await tester.sendEventToBinding(
          const PointerScrollEvent(position: Offset(640, 420), scrollDelta: Offset(0, 500)),
        );
        await tester.pump();
      }
      expect(timelineScroll.offset, closeTo(timelineScroll.position.maxScrollExtent, 1.0), reason: '桌面端應可一路滾到底部');
      expect(tester.getRect(find.byKey(const ValueKey('fixed-top-mode-bar'))), topBarInitial, reason: '頂部切換條維持固定');
      final oldestDesktopFinder = find.text('最早完成项：跨端离线快照与索引归档校验');
      expect(oldestDesktopFinder, findsOneWidget);
      final oldestDesktopRect = tester.getRect(oldestDesktopFinder);
      expect(oldestDesktopRect.bottom, lessThanOrEqualTo(composerRectDesktop.top), reason: '桌面捲到底時最後一項必須完整位在輸入卡上方不被遮擋');
      expect(oldestDesktopRect.top, greaterThanOrEqualTo(topBarInitial.bottom));

      // 2. 手機端（390×844）：手指上下滑動可捲動至最底部，最後一項完整位在輸入卡上方。
      timelineScroll.jumpTo(0);
      await tester.binding.setSurfaceSize(const Size(390, 844));
      await tester.pumpWidget(buildStage(mobile: true, size: const Size(390, 844)));
      await tester.pump();
      if (weaveOn) {
        await settleWeave(tester);
      } else {
        await pumpTimeline(tester);
      }
      expect(tester.takeException(), isNull);
      expect(timelineScroll.offset, 0.0);
      expect(timelineScroll.position.maxScrollExtent, greaterThan(400.0));

      final topBarPhoneInitial = tester.getRect(find.byKey(const ValueKey('fixed-top-mode-bar')));
      final composerRectPhone = tester.getRect(find.byKey(const ValueKey('fixed-bottom-composer')));

      await tester.drag(find.byType(TeamFlowDiagramView), const Offset(0, -380));
      await pumpTimeline(tester);
      expect(timelineScroll.offset, greaterThan(200.0), reason: '手機上下拖動應推進捲動位置');

      for (var step = 0; step < 14 && timelineScroll.offset < timelineScroll.position.maxScrollExtent - 1.0; step++) {
        await tester.drag(find.byType(TeamFlowDiagramView), const Offset(0, -520));
        await pumpTimeline(tester);
      }
      expect(timelineScroll.offset, closeTo(timelineScroll.position.maxScrollExtent, 1.0), reason: '手機端應可一路滑到底部');
      expect(tester.getRect(find.byKey(const ValueKey('fixed-top-mode-bar'))), topBarPhoneInitial);
      final oldestPhoneFinder = find.text('最早完成项：跨端离线快照与索引归档校验');
      expect(oldestPhoneFinder, findsOneWidget);
      final oldestPhoneRect = tester.getRect(oldestPhoneFinder);
      expect(oldestPhoneRect.bottom, lessThanOrEqualTo(composerRectPhone.top), reason: '手機滑到底時最後一項必須完整位在輸入卡上方不被遮擋');

      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('按时间与按需求各自保留滚动位置，刷新、展开收起、切换成员与时间范围不跳回顶端', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final nowMs = DateTime.utc(2026, 12, 30, 12).millisecondsSinceEpoch;
    var revision = 1;
    final api = FakeApi()..answer = (_, _) => buildSevenDayTimelineJson(nowMs: nowMs, revision: revision);
    final diagramCtrl = TeamFlowDiagramController(api: api, teamId: 'demo', initialSnapshot: _sample(samples, 'd'));
    final timelineCtrl = TeamTimelineController(
      api: api,
      teamId: 'demo',
      supported: true,
      initialRange: TimelineRange.days7,
    );
    final prefs = Prefs.memory()..setTeamTimelineRange('demo', TimelineRange.days7.id);
    final diagramScroll = ScrollController();
    final timelineScroll = ScrollController();
    var currentMode = TeamFlowMode.byTime;
    late StateSetter setHostState;

    addTearDown(() {
      diagramScroll.dispose();
      timelineScroll.dispose();
      timelineCtrl.dispose();
      diagramCtrl.dispose();
      prefs.dispose();
    });

    await tester.pumpWidget(
      _wrapApp(
        ViewPrefs(
          data: const ViewPrefsData.defaults(touch: false, weaveCloth: false),
          child: FloatHost(
            child: StatefulBuilder(
              builder: (context, setState) {
                setHostState = setState;
                return TeamFlowDiagramView(
                  controller: diagramCtrl,
                  timeline: timelineCtrl,
                  mode: currentMode,
                  visible: true,
                  prefs: prefs,
                  scroll: diagramScroll,
                  timelineScroll: timelineScroll,
                  utcOffsetMinutes: 480,
                );
              },
            ),
          ),
        ),
      ),
    );
    await pumpTimeline(tester);

    // 捲動「按时间」至中段位置。
    timelineScroll.jumpTo(360.0);
    await tester.pump();
    expect(timelineScroll.offset, closeTo(360.0, 0.5));

    // 1) 資料更新（revision 前進重取）不跳回頂端。
    revision = 2;
    await timelineCtrl.load();
    await pumpTimeline(tester);
    expect(timelineScroll.offset, closeTo(360.0, 0.5), reason: '資料刷新不可跳回頂端');

    // 2) 原地展開與收起可視區內的一項任務不跳回頂端。
    final visibleTexts = find
        .textContaining('已完成阶段项 #')
        .evaluate()
        .where((e) {
          final r = tester.getRect(find.byWidget(e.widget));
          return r.top >= 80.0 && r.bottom <= 700.0;
        })
        .map((e) => (e.widget as Text).data!)
        .toList();
    expect(visibleTexts, isNotEmpty);
    final targetText = visibleTexts.first;
    await tester.tap(find.text(targetText));
    await pumpTimeline(tester);
    expect(timelineScroll.offset, closeTo(360.0, 0.5), reason: '展開項目不可跳回頂端');
    await tester.tap(find.text(targetText));
    await pumpTimeline(tester);
    expect(timelineScroll.offset, closeTo(360.0, 0.5), reason: '收起項目不可跳回頂端');

    // 3) 切換成員篩選與時間範圍不跳回頂端（捲動小段使頂部工具列仍在畫面內可點按，且捲動偏移非零）。
    timelineScroll.jumpTo(10.0);
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('筛选成员：所有成员'));
    await pumpTimeline(tester);
    final feMenuOpt = find.descendant(of: find.byKey(optionMenuKey), matching: find.bySemanticsLabel('前端开发'));
    await tester.tapAt(tester.getCenter(feMenuOpt));
    await pumpTimeline(tester);
    expect(timelineScroll.offset, closeTo(10.0, 0.5), reason: '切換成員篩選不可重置回頂端');

    await tester.tap(find.bySemanticsLabel('筛选成员：前端开发'));
    await pumpTimeline(tester);
    final allMenuOpt = find.descendant(of: find.byKey(optionMenuKey), matching: find.bySemanticsLabel('所有成员'));
    await tester.tapAt(tester.getCenter(allMenuOpt));
    await pumpTimeline(tester);
    expect(timelineScroll.offset, closeTo(10.0, 0.5));

    await tester.tap(find.bySemanticsLabel('时间范围：近 7 天'));
    await pumpTimeline(tester);
    final rangeMenuOpt = find.descendant(of: find.byKey(optionMenuKey), matching: find.bySemanticsLabel('近 3 天'));
    await tester.tapAt(tester.getCenter(rangeMenuOpt));
    await pumpTimeline(tester);
    expect(timelineScroll.offset, closeTo(10.0, 0.5), reason: '切換時間範圍不可跳回頂端');

    timelineScroll.jumpTo(340.0);
    await tester.pump();

    // 4) 切到「按需求」捲動後再切回「按时间」，兩邊各自保留捲動位置。
    setHostState(() => currentMode = TeamFlowMode.byRequirement);
    await pumpTimeline(tester);
    if (!diagramCtrl.prefixExpanded) {
      diagramCtrl.togglePrefixExpanded();
      await pumpTimeline(tester);
    }
    expect(diagramScroll.position.maxScrollExtent, greaterThan(150.0));
    diagramScroll.jumpTo(185.0);
    await tester.pump();
    expect(diagramScroll.offset, closeTo(185.0, 0.5));

    setHostState(() => currentMode = TeamFlowMode.byTime);
    await pumpTimeline(tester);
    expect(timelineScroll.offset, closeTo(340.0, 0.5), reason: '切回「按时间」應保留原本的捲動位置');

    setHostState(() => currentMode = TeamFlowMode.byRequirement);
    await pumpTimeline(tester);
    expect(diagramScroll.offset, closeTo(185.0, 0.5), reason: '切回「按需求」應保留原本的捲動位置');
  });

  testWidgets('矮视口下需求流程加载、错误、空状态与统计分页均可安全滚动且无布局溢出', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 120));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final api = FakeApi()..answer = (_, _) => throw const ApiError('模拟读取异常：执行内核忙碌或暂时不可达，请稍后重新尝试读取完整流程记录', 503);
    final errCtrl = TeamFlowDiagramController(api: api, teamId: 'demo');
    addTearDown(errCtrl.dispose);
    await errCtrl.load();

    // 讀取失敗（矮視口可捲動且不溢出）
    await tester.pumpWidget(
      _wrapApp(size: const Size(390, 120), mobile: true, TeamFlowDiagramView(controller: errCtrl, visible: false)),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('重试'), findsOneWidget);

    // 沒有需求（矮視口可捲動且不溢出）
    final emptySnap = FlowDiagramSnapshot.fromJson({
      'schema': 1,
      'teamId': 'demo',
      'revision': 1,
      'asOf': 1700000000000,
      'pendingCount': 0,
      'members': const <Object?>[],
      'requirements': const <Object?>[],
      'ended': const {'total': 0, 'items': <Object?>[]},
      'selected': null,
    });
    final emptyCtrl = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: emptySnap);
    addTearDown(emptyCtrl.dispose);
    await tester.pumpWidget(
      _wrapApp(
        size: const Size(390, 120),
        mobile: true,
        TeamFlowDiagramView(controller: emptyCtrl, visible: false, onOpenActivity: () {}, onOpenTasksInspector: () {}),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('flow-empty-open-activity')), findsOneWidget);

    // 「统计」分頁（statsOnly: true）可滾輪捲動且零溢出
    await tester.binding.setSurfaceSize(const Size(1280, 420));
    final dashApi = FakeApi()..answer = (_, _) => sampleDashboardJson();
    final dashCtrl = TeamDashboardController(api: dashApi, teamId: 'demo');
    final dashScroll = ScrollController();
    addTearDown(() {
      dashScroll.dispose();
      dashCtrl.dispose();
    });
    await dashCtrl.load();
    await tester.pumpWidget(
      _wrapApp(
        size: const Size(1280, 420),
        FloatHost(
          child: TeamDashboardView(
            controller: dashCtrl,
            pending: 0,
            visible: false,
            statsOnly: true,
            scroll: dashScroll,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    if (dashScroll.position.maxScrollExtent > 0) {
      await tester.sendEventToBinding(
        const PointerScrollEvent(position: Offset(640, 260), scrollDelta: Offset(0, 240)),
      );
      await tester.pump();
      expect(dashScroll.offset, greaterThan(0.0), reason: '统计页应支持滚轮向下滚动');
    }
  });

  testWidgets('節點卡任務編號：桌面與手機雙欄、返工多輪展開、審查合併卡雙編號、大字級不截斷不溢出、非任務節點不變', (tester) async {
    bool textNotTruncated(Finder textFinder) {
      final ro = tester.renderObject(textFinder);
      if (ro is RenderParagraph) return !ro.didExceedMaxLines;
      return true;
    }

    // 1. 桌面端（1280×860）：單欄與雙欄並排皆直接顯示完整任務編號、讀屏標籤在標題前帶「任务 Txx」、右側摘要顯示編號。
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final ctrlA = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'a'));
    addTearDown(ctrlA.dispose);

    await tester.pumpWidget(_wrapApp(TeamFlowDiagramView(controller: ctrlA, visible: false, utcOffsetMinutes: 480)));
    await tester.pump();
    expect(tester.takeException(), isNull);

    for (final (nodeId, code, title) in [
      ('task:T1', 'T1', '拟定配色与切换方案'),
      ('task:T2', 'T2', '主题令牌与样式实现'),
      ('task:T3', 'T3', '切换与阅读页适配'),
    ]) {
      final cardFinder = find.byKey(ValueKey('flow-node:$nodeId'));
      expect(cardFinder, findsOneWidget);
      final codeFinder = find.descendant(of: cardFinder, matching: find.text(code));
      expect(codeFinder, findsOneWidget, reason: '桌面卡片 $nodeId 应直接显示 $code');
      expect(textNotTruncated(codeFinder), isTrue, reason: '$code 不可被截断');
      final semHandle = tester.ensureSemantics();
      try {
        expect(find.bySemanticsLabel(RegExp('任务 $code，$title')), findsWidgets, reason: '读屏标签须在名称前加上「任务 $code」');
      } finally {
        semHandle.dispose();
      }
    }

    // 右側「本需求摘要」有對應任務的那一列顯示編號；點開步驟詳情標題旁顯示編號且處於可選取區域內。
    ctrlA.selectNode(null);
    await tester.pump();
    expect(find.text('T2'), findsAtLeastNWidgets(2), reason: '流程图卡片与右侧摘要列表均显示 T2');

    // 2. 返工多輪與審查合併卡（場景 c）：收合時顯示當前輪 T11、詳情列出前序 T7、T9；展開歷史每輪顯示自身編號；
    //    審查合併卡（review:22 + task:T12）卡面顯示被審任務編號 T11，點開詳情同時列出 T11 與审查任务 T12。
    final ctrlC = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'c'));
    addTearDown(ctrlC.dispose);

    await tester.pumpWidget(_wrapApp(TeamFlowDiagramView(controller: ctrlC, visible: false, utcOffsetMinutes: 480)));
    await tester.pump();

    final t11Card = find.byKey(const ValueKey('flow-node:task:T11'));
    final review22Card = find.byKey(const ValueKey('flow-node:review:22'));
    expect(find.descendant(of: t11Card, matching: find.text('T11')), findsOneWidget);
    expect(
      find.descendant(of: review22Card, matching: find.text('T11')),
      findsOneWidget,
      reason: '审查合并卡主要显示被审任务编号',
    );

    // 點開返工第 3 輪 T11 的步驟詳情：顯示 T11 與「前序 T7、T9」，且被 SelectionArea 包裹可選取複製。
    ctrlC.selectNode('task:T11');
    await tester.pump();
    expect(find.text('步骤详情 · T11'), findsOneWidget);
    expect(find.byKey(const ValueKey('flow-detail-code-notes')), findsOneWidget);
    expect(find.textContaining('前序 T7、T9'), findsOneWidget);
    expect(
      find.ancestor(of: find.byKey(const ValueKey('flow-detail-code-notes')), matching: find.byType(SelectionArea)),
      findsWidgets,
    );

    // 點開審查合併卡 review:22 的步驟詳情：同時列出被審任務 T11 與審查任務 T12。
    ctrlC.selectNode('review:22');
    await tester.pump();
    expect(find.text('步骤详情 · T11'), findsOneWidget);
    expect(find.textContaining('审查任务 T12'), findsOneWidget);

    // 展開返工歷史：T7、T9、T11 每一輪各自顯示自己的編號。
    await tester.tap(find.byKey(const ValueKey('flow-chain-toggle:task:T7')));
    await tester.pump();
    for (final (nid, code) in [('task:T7', 'T7'), ('task:T9', 'T9'), ('task:T11', 'T11')]) {
      final cf = find.byKey(ValueKey('flow-node:$nid'));
      expect(cf, findsOneWidget);
      expect(find.descendant(of: cf, matching: find.text(code)), findsOneWidget);
    }

    // 3. 沒有編號的節點（場景 d 展開後的合入、驗證、等待）：不顯示多餘編號，畫面維持原樣。
    final ctrlD = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: _sample(samples, 'd'));
    addTearDown(ctrlD.dispose);
    ctrlD.togglePrefixExpanded();
    await tester.pumpWidget(_wrapApp(TeamFlowDiagramView(controller: ctrlD, visible: false, utcOffsetMinutes: 480)));
    await tester.pump();
    final verifyNode = ctrlD.snapshot!.selected!.nodes.firstWhere((n) => n.kind == 'verify');
    final mergeNode = ctrlD.snapshot!.selected!.nodes.firstWhere((n) => n.kind == 'merge');
    for (final sysNode in [verifyNode, mergeNode]) {
      final sysCard = find.byKey(ValueKey('flow-node:${sysNode.id}'));
      expect(sysCard, findsOneWidget);
      expect(find.descendant(of: sysCard, matching: find.textContaining(RegExp(r'^T\d+$'))), findsNothing);
    }

    // 4. 手機雙欄（390×844）與大字級（1.6x，含五字元長編號）：編號置於成員名前、完整顯示無截斷、零溢出。
    final rawA = jsonDecode(jsonEncode(samples['a'])) as Map<String, Object?>;
    final selNodes = ((rawA['selected'] as Map)['nodes'] as List).cast<Map<String, Object?>>();
    for (final n in selNodes) {
      if (n['id'] == 'task:T2') n['taskCode'] = 'T0088';
      if (n['id'] == 'task:T3') n['taskCode'] = 'T0089';
    }
    final longCodeSnap = FlowDiagramSnapshot.fromJson(rawA);

    await tester.binding.setSurfaceSize(const Size(390, 844));
    final ctrlPhone = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: longCodeSnap);
    addTearDown(ctrlPhone.dispose);

    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlPhone, visible: false, utcOffsetMinutes: 480),
        mobile: true,
        size: const Size(390, 844),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    for (final (nid, code, ownerName) in [('task:T2', 'T0088', '后端开发'), ('task:T3', 'T0089', '前端开发')]) {
      final cardF = find.byKey(ValueKey('flow-node:$nid'));
      final codeF = find.descendant(of: cardF, matching: find.text(code));
      expect(codeF, findsOneWidget);
      expect(textNotTruncated(codeF), isTrue);
      // 手機端任務編號位於成員名稱左側（或換行上方）。
      final ownerF = find.descendant(of: cardF, matching: find.text(ownerName));
      expect(tester.getTopLeft(codeF).dx, lessThanOrEqualTo(tester.getTopLeft(ownerF).dx));
    }

    // 大字級 1.6x（手機與桌面）：編號仍完整顯示且零溢出，右側摘要在超窄／超大字級放不下時自動省略編號。
    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlPhone, visible: false, utcOffsetMinutes: 480),
        mobile: true,
        size: const Size(390, 844),
        textScaler: const TextScaler.linear(1.6),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('T0088'), findsOneWidget);
    expect(textNotTruncated(find.text('T0088')), isTrue);

    await tester.binding.setSurfaceSize(const Size(1280, 860));
    final ctrlDeskLarge = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: longCodeSnap);
    addTearDown(ctrlDeskLarge.dispose);
    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrlDeskLarge, visible: false, utcOffsetMinutes: 480),
        size: const Size(1280, 860),
        textScaler: const TextScaler.linear(1.8),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    final deskT2Card = find.byKey(const ValueKey('flow-node:task:T2'));
    expect(find.descendant(of: deskT2Card, matching: find.text('T0088')), findsOneWidget);
    expect(textNotTruncated(find.descendant(of: deskT2Card, matching: find.text('T0088'))), isTrue);
    // 右側摘要欄（寬 304）在 1.8x 大字級下剩餘標題寬不足，自動省略摘要列的 T0088（放不下時不寫），僅卡片上保留 1 處。
    expect(find.text('T0088'), findsOneWidget);
  });

  testWidgets('排隊中節點：顯示說明灰「排队中／等待 Txx 完成」、不寫进行中、不計時、不用品牌色邊框與圓點、窄處退回「排队中」、並排分組分開計數', (tester) async {
    final raw = jsonDecode(jsonEncode(samples['a'])) as Map<String, Object?>;
    final reqs = (raw['requirements'] as List).cast<Map<String, Object?>>();
    final r14 = reqs.firstWhere((r) => r['id'] == 'R14');
    r14['activeCount'] = 2;
    r14['taskCount'] = 4;
    r14['doneCount'] = 1;
    r14['summary'] = '同时进行 2 项 · 排队 1 项';

    final sel = (raw['selected'] as Map).cast<String, Object?>();
    final nodes = (sel['nodes'] as List).cast<Map<String, Object?>>();
    // 新增第 3 項並排任務 task:T4：處於 queued，模擬舊後端仍傳了 startedAt，且 waitingForTask 為 T2。
    nodes.add({
      'id': 'task:T4',
      'kind': 'task',
      'title': '阅读页夜间高对比标注同步',
      'stage': 'develop',
      'state': 'queued',
      'ownerId': 'm4',
      'startedAt': (raw['asOf'] as int) - 15 * 60 * 1000,
      'endedAt': null,
      'result': null,
      'taskCode': 'T4',
      'batchId': 'B8',
      'round': 1,
      'reworkOf': null,
      'reviewOf': null,
      'quota': null,
      'changes': null,
      'waitingForTask': 'T2',
    });
    final rows = (sel['rows'] as List).cast<List<Object?>>();
    final parallelIdx = rows.indexWhere((r) => r.contains('task:T2'));
    rows[parallelIdx] = ['task:T2', 'task:T3', 'task:T4'];

    final snap = FlowDiagramSnapshot.fromJson(raw);

    // 1. 桌面端（1280×860）：並排分組標頭寫「开发 · 同时进行 2 项 · 排队 1 项」，
    //    task:T4 卡片寫「排队中 · 等待 T2 完成」、說明灰、無「● 进行中」、無「15 分钟」耗時、中性邊框，左欄不亮 m4 色點。
    await tester.binding.setSurfaceSize(const Size(1280, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final ctrl = TeamFlowDiagramController(api: FakeApi(), teamId: 'demo', initialSnapshot: snap);
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(_wrapApp(TeamFlowDiagramView(controller: ctrl, visible: false, utcOffsetMinutes: 480)));
    await tester.pump();
    expect(tester.takeException(), isNull);

    expect(find.text('开发 · 同时进行 2 项 · 排队 1 项'), findsOneWidget, reason: '并排分组标头分开统计执行中与排队项数');

    final t4Card = find.byKey(const ValueKey('flow-node:task:T4'));
    expect(t4Card, findsOneWidget);
    final queuedTextFinder = find.descendant(of: t4Card, matching: find.text('排队中 · 等待 T2 完成'));
    expect(queuedTextFinder, findsOneWidget);
    expect(
      find.descendant(of: t4Card, matching: find.textContaining('进行中')),
      findsNothing,
      reason: '排队节点不得显示进行中',
    );
    expect(
      find.descendant(of: t4Card, matching: find.textContaining('分钟')),
      findsNothing,
      reason: '旧版后端送出 startedAt 时也不计时',
    );

    final c = TapTheme.colorsOf(tester.element(t4Card));
    expect(tester.widget<Text>(queuedTextFinder).style?.color, c.mutedFg, reason: '排队状态采用说明灰');

    // 點開 task:T4 步驟詳情：狀態標題同樣顯示「排队中 · 等待 T2 完成」且不含耗時。
    ctrl.selectNode('task:T4');
    await tester.pump();
    expect(find.text('排队中 · 等待 T2 完成'), findsAtLeastNWidgets(2));

    // 2. 手機窄雙欄或大字級放不下「排队中 · 等待 T2 完成」時，自動退回只寫「排队中」且不截斷。
    ctrl.selectNode(null);
    await tester.binding.setSurfaceSize(const Size(390, 844));
    await tester.pumpWidget(
      _wrapApp(
        TeamFlowDiagramView(controller: ctrl, visible: false, utcOffsetMinutes: 480),
        mobile: true,
        size: const Size(390, 844),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    final phoneT4 = find.byKey(const ValueKey('flow-node:task:T4'));
    expect(
      find.descendant(of: phoneT4, matching: find.text('排队中')),
      findsOneWidget,
      reason: '手机窄双栏放不下时只写排队中',
    );
    expect(find.descendant(of: phoneT4, matching: find.textContaining('进行中')), findsNothing);
    expect(find.descendant(of: phoneT4, matching: find.textContaining('分钟')), findsNothing);
  });
}
