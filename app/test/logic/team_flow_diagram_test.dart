// 團隊需求流程圖（方案一）純函式與資料模型單元測試：
// 涵蓋能力旗標判定、flow-samples.json a–e 完整解碼、審查任務與驗收定案合成單卡並保留雙 ID、
// 多輪返工鏈折疊與累計耗時（並行額度卡並排保留）、前序連續完成節點折疊（耗時取末端減起點，另測 29 筆真任務）、
// 右欄「本需求摘要」由新到舊排列且刪除「统筹关键结论」及空欄位略過、歷史模型缺值不推測、
// 手機「另有 K 项待确认」去重扣除、耗時中文寫法與輸入卡「【关联需求 Rxx】」前綴規則。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/status_overview.dart'
    show TeamAttentionTarget, nextAttentionTarget, teamWaitingCount, waitingTeams;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_flow_diagram.dart';
import 'package:tap_code/logic/team_notice_markdown.dart' show preserveMarkdownSingleNewlines;

Map<String, Object?> _loadSamples() =>
    (jsonDecode(File('test/fixtures/team_flow_samples.json').readAsStringSync()) as Map).cast<String, Object?>();

FlowDiagramSnapshot _sample(Map<String, Object?> all, String key) =>
    FlowDiagramSnapshot.fromJson((all[key] as Map).cast<String, Object?>());

void main() {
  late Map<String, Object?> samples;

  setUpAll(() {
    samples = _loadSamples();
  });

  test('teamFlowDiagramSupported 與 teamFlowGatesSupported 僅在 >= 1 或 true 時啟用', () {
    expect(teamFlowDiagramSupported(null), isFalse);
    expect(teamFlowDiagramSupported(const {}), isFalse);
    expect(teamFlowDiagramSupported(const {'teamFlowDiagram': 0}), isFalse);
    expect(teamFlowDiagramSupported(const {'teamFlowDiagram': false}), isFalse);
    expect(teamFlowDiagramSupported(const {'teamFlowDiagram': 1}), isTrue);
    expect(teamFlowDiagramSupported(const {'teamFlowDiagram': true}), isTrue);

    expect(teamFlowGatesSupported(null), isFalse);
    expect(teamFlowGatesSupported(const {'teamFlowDiagram': 1}), isFalse);
    expect(teamFlowGatesSupported(const {'teamFlowGates': 0}), isFalse);
    expect(teamFlowGatesSupported(const {'teamFlowGates': 1}), isTrue);
    expect(teamFlowGatesSupported(const {'teamFlowGates': true}), isTrue);
  });

  test('完整解碼 flow-samples.json a–e 五組場景快照', () {
    for (final key in ['a', 'b', 'c', 'd', 'e']) {
      final snap = _sample(samples, key);
      expect(snap.schema, 1, reason: 'scene $key schema');
      expect(snap.teamId, isNotEmpty, reason: 'scene $key teamId');
      expect(snap.members, isNotEmpty, reason: 'scene $key members');
      expect(snap.requirements, isNotEmpty, reason: 'scene $key requirements');
      expect(snap.selected, isNotNull, reason: 'scene $key selected');
    }

    final a = _sample(samples, 'a');
    expect(a.selected!.id, 'R14');
    expect(a.ended.total, 12);
    expect(a.selected!.rows.last, ['task:T2', 'task:T3']);
    expect(a.selected!.details['task:T3']?.currentAction, '运行 npm test -- reader-anchor');

    final b = _sample(samples, 'b');
    expect(b.selected!.id, 'R15');
    final planGate = b.selected!.openPlanGate;
    expect(planGate, isNotNull);
    expect(planGate!.waitId, 'D15');
    expect(planGate.document?.name, 'design/pdf-export.md');
    expect(planGate.document?.markdown, contains('按章节导出标注和摘录'));
    expect(planGate.options.map((o) => o.id), ['o1', 'o2']);
  });

  test('場景 c：審查任務與驗收定案合成一張卡並保留雙 ID，三輪返工折疊前兩輪並與額度等待並排', () {
    final c = _sample(samples, 'c');
    final selected = c.selected!;
    expect(selected.id, 'R16');
    expect(selected.openReworkGate?.waitId, 'D16');
    expect(selected.openReworkGate?.returns, ['review:20', 'review:21', 'review:22']);

    final blocks = projectFlowDiagramBlocks(selected, asOf: c.asOf);
    // 應包含：前序 T4、已批准 D12、雙列並行（左 T6 額度耗盡 + 右 T11 第 3 輪與合成審查退回卡）、底部 D18 返工決定卡。
    final parallelRow = blocks.whereType<FlowRowBlock>().firstWhere((b) => b.cards.length == 2);
    final leftQuota = parallelRow.cards[0];
    final rightChain = parallelRow.cards[1];

    expect(leftQuota.primary.id, 'task:T6');
    expect(leftQuota.primary.isQuota, isTrue);

    expect(rightChain.primary.id, 'task:T11');
    expect(rightChain.reworkRoundCount, 3);
    expect(rightChain.reworkReturnCount, 3);
    expect(rightChain.collapsedPriorCards, isNotEmpty);
    expect(rightChain.cumulativeDurationMs, greaterThan(0));

    // 第 3 輪下方緊接的審查退回卡由 task:T12 + review:22 合成，兩個節點 ID 都能命中選取。
    expect(rightChain.trailingChainCards, hasLength(1));
    final reviewCard = rightChain.trailingChainCards.single;
    expect(reviewCard.primary.id, 'review:22');
    expect(reviewCard.pairedTask?.id, 'task:T12');
    expect(reviewCard.matchesSelection('review:22'), isTrue);
    expect(reviewCard.matchesSelection('task:T12'), isTrue);
    expect(reviewCard.returnIndex, 3);

    // 展開返工歷史鏈後，前兩輪節點完整列出。
    final expandedBlocks = projectFlowDiagramBlocks(
      selected,
      asOf: c.asOf,
      expandedChainRoots: {rightChain.chainRootId!},
    );
    final expandedParallel = expandedBlocks.whereType<FlowRowBlock>().firstWhere((b) => b.cards.length == 2);
    expect(expandedParallel.cards[1].trailingChainCards.length, greaterThan(1));
  });

  test('場景 d 與 29 筆真任務：前序連續完成節點折疊為一行且耗時取末端減起點，進行中 10 項全部展開', () {
    final d = _sample(samples, 'd');
    final selected = d.selected!;
    expect(selected.nodes, hasLength(29));

    final blocks = projectFlowDiagramBlocks(selected, asOf: d.asOf);
    final folded = blocks.first;
    expect(folded, isA<FlowFoldedPrefixBlock>());
    final prefix = folded as FlowFoldedPrefixBlock;
    expect(prefix.count, 16);
    expect(prefix.stageCount, 4);
    expect(prefix.taskCount, 14);
    expect(prefix.stageSummary, '起点 → 方案 → 开发 13 项 → 整合验证 → 第 1 批合入');

    // 核對折疊區耗時嚴格等於最後結束時刻減最早開始時刻（非各任務相加）。
    final first16 = selected.nodes.take(16).toList();
    final minStart = first16.map((n) => n.startedAt!).reduce((a, b) => a < b ? a : b);
    final maxEnd = first16.map((n) => n.endedAt!).reduce((a, b) => a > b ? a : b);
    expect(prefix.spanDurationMs, maxEnd - minStart);

    // 10 項同時進行的任務不可被折疊，保持在同一個 10 卡並行區塊中。
    final activeTen = blocks.whereType<FlowRowBlock>().firstWhere((b) => b.cards.length == 10);
    expect(activeTen.cards.every((card) => card.primary.isRunning), isTrue);

    // 另測 29 筆純 task 節點（前 19 筆連續 done，後 10 筆同時 running）。
    const t0 = 1800000000000;
    final pureTasks = <FlowDiagramNode>[
      for (var i = 0; i < 19; i++)
        FlowDiagramNode(
          id: 'task:P${i + 1}',
          kind: 'task',
          title: '前序已完成任务 ${i + 1}',
          stage: 'develop',
          state: 'done',
          ownerId: 'm1',
          startedAt: t0 + i * 60000,
          endedAt: t0 + (i + 1) * 60000,
        ),
      for (var j = 0; j < 10; j++)
        FlowDiagramNode(
          id: 'task:R${j + 1}',
          kind: 'task',
          title: '并行进行中任务 ${j + 1}',
          stage: 'develop',
          state: 'running',
          ownerId: 'm2',
          startedAt: t0 + 20 * 60000,
        ),
    ];
    final pureSelected = FlowDiagramSelected(
      id: 'R99',
      original: '29 笔真任务压力测试',
      nodes: pureTasks,
      rows: [
        for (var i = 0; i < 19; i++) ['task:P${i + 1}'],
        [for (var j = 0; j < 10; j++) 'task:R${j + 1}'],
      ],
      edges: const [],
      details: const {},
    );
    final pureBlocks = projectFlowDiagramBlocks(pureSelected, asOf: t0 + 30 * 60000);
    expect(pureBlocks.first, isA<FlowFoldedPrefixBlock>());
    final pureFolded = pureBlocks.first as FlowFoldedPrefixBlock;
    expect(pureFolded.count, 19);
    expect(pureFolded.spanDurationMs, 19 * 60000);
    expect((pureBlocks[1] as FlowRowBlock).cards, hasLength(10));
  });

  test('本需求摘要由新到舊排列，不含「统筹关键结论」，original 為 null 時不顯示原話塊', () {
    final d = _sample(samples, 'd');
    final items = buildRequirementSummaryItems(d);
    expect(items, isNotEmpty);
    for (var i = 1; i < items.length; i++) {
      expect(items[i - 1].at, greaterThanOrEqualTo(items[i].at));
    }
    for (final item in items) {
      expect(item.title, isNot(contains('统筹关键结论')));
      expect(item.detail ?? '', isNot(contains('统筹关键结论')));
    }

    final noOriginal = FlowDiagramSelected(
      id: 'R-NO-ORIG',
      original: null,
      nodes: const [
        FlowDiagramNode(
          id: 'task:T1',
          kind: 'task',
          title: '单步开发',
          stage: 'develop',
          state: 'done',
          startedAt: 1000,
          endedAt: 61000,
          result: '已完成接口',
        ),
      ],
      rows: const [
        ['task:T1'],
      ],
      edges: const [],
      details: const {},
    );
    expect(noOriginal.original, isNull);
    final singleItems = buildRequirementSummaryItems(d, selectedOverride: noOriginal);
    expect(singleItems, hasLength(1));
    expect(singleItems.single.title, '开发：已完成接口');
  });

  test('歷史模型無快照時不把成員現任模型當歷史，執行中才退回成員現任模型', () {
    const member = FlowDiagramMember(id: 'm1', name: '后端开发', agent: 'codex', model: 'GPT-5.4');
    const historicalDoneNoModel = FlowDiagramNode(
      id: 'task:T1',
      kind: 'task',
      title: '旧已完成任务',
      stage: 'develop',
      state: 'done',
      ownerId: 'm1',
      model: null,
    );
    const historicalDoneWithModel = FlowDiagramNode(
      id: 'task:T2',
      kind: 'task',
      title: '新已完成任务',
      stage: 'develop',
      state: 'done',
      ownerId: 'm1',
      model: 'GPT-5.2',
    );
    const activeRunningNoModel = FlowDiagramNode(
      id: 'task:T3',
      kind: 'task',
      title: '执行中任务',
      stage: 'develop',
      state: 'running',
      ownerId: 'm1',
      model: null,
    );

    expect(resolveFlowNodeModel(historicalDoneNoModel, member), isNull);
    expect(resolveFlowNodeModel(historicalDoneWithModel, member), 'GPT-5.2');
    expect(resolveFlowNodeModel(activeRunningNoModel, member), 'GPT-5.4');

    // 後端傳來原始模型代號（如 claude-opus-5-5、opus、gpt-5.4、gemini-3-pro）時自動轉為專案顯示名稱。
    const claudeOwner = FlowDiagramMember(id: 'm2', name: '前端开发', agent: 'claude', model: 'claude-opus-5-5');
    const runningClaude = FlowDiagramNode(
      id: 'task:T4',
      kind: 'task',
      title: '真后端原始模型代号',
      stage: 'develop',
      state: 'running',
      ownerId: 'm2',
      model: 'default',
    );
    expect(resolveFlowNodeModel(runningClaude, claudeOwner), 'Opus 5.5');
    expect(formatFlowModelDisplayName('claude-opus-5-5', agent: 'claude'), 'Opus 5.5');
    expect(formatFlowModelDisplayName('claude-sonnet-4-5-20260101', agent: 'claude'), 'Sonnet 4.5');
    expect(formatFlowModelDisplayName('opus', agent: 'claude'), 'Opus');
    expect(formatFlowModelDisplayName('gpt-5.4', agent: 'codex'), 'GPT-5.4');
    expect(formatFlowModelDisplayName('gemini-3-pro', agent: 'agy'), 'Gemini 3 Pro');
    expect(formatFlowModelDisplayName('default', agent: 'claude'), isNull);
  });

  test('手機頂部「另有 K 项待处理」扣除當前選中需求所含 pendingWaitIds，跨需求共享同一 waitId 不重複計數', () {
    final e = _sample(samples, 'e');
    // e 選中 R17（本身無待決），R15(D15) 與 R16(D18) 待決 → 另有 2 項，首筆為 R15。
    final onR17 = e.otherPendingInfo;
    expect(onR17.count, 2);
    expect(onR17.targetRequirementId, 'R15');

    // 若當前正檢視 R15（含 D15），扣除 D15 後只剩 D18 → 另有 1 項，首筆跳轉 R16。
    final bOnE = FlowDiagramSnapshot(
      schema: 1,
      teamId: e.teamId,
      revision: e.revision,
      asOf: e.asOf,
      pendingCount: e.pendingCount,
      members: e.members,
      requirements: e.requirements,
      ended: e.ended,
      selected: _sample(samples, 'b').selected,
    );
    final onR15 = bOnE.otherPendingInfo;
    expect(onR15.count, 1);
    expect(onR15.targetRequirementId, 'R16');
  });

  test('耗時統一為中文全稱，關聯需求訊息前綴與側欄中性摘要正確', () {
    expect(formatFlowDuration(540000), '9 分钟');
    expect(formatFlowDuration(84 * 60000), '1 小时 24 分');
    expect(formatFlowDuration(120 * 60000), '2 小时');
    expect(formatFlowRailElapsed(540000), '9 分钟');
    expect(formatFlowRailElapsed(108 * 60000), '1 小时');
    expect(formatFlowRailElapsed(168 * 60000), '2 小时');
    expect(formatFlowWaitElapsed(0, short: true), '刚刚');
    expect(formatFlowWaitElapsed(15000, short: true), '刚刚');
    expect(formatFlowWaitElapsed(59999), '刚刚');
    expect(formatFlowWaitElapsed(300000, short: true), '已等 5 分钟');
    expect(formatFlowWaitElapsed(90 * 60000, short: true), '已等 1 小时');
    expect(formatFlowWaitElapsed(300000), '已等待 5 分钟');

    // 場景 e 的 `edges`（`kind == 'return'`）在「开发 · 第 2 轮」與「审查」之間識別出 1 次已修復退回回路。
    final e = _sample(samples, 'e');
    final eBlocks = projectFlowDiagramBlocks(e.selected!, asOf: e.asOf);
    FlowReturnLoopAnnotation? matchedLoop;
    for (var i = 0; i + 1 < eBlocks.length; i++) {
      final b0 = eBlocks[i];
      final b1 = eBlocks[i + 1];
      if (b0 is FlowRowBlock && b0.cards.length == 1 && b1 is FlowRowBlock && b1.cards.length == 1) {
        matchedLoop = matchSingleColumnReturnLoop(e.selected!, b0.cards.single, b1.cards.single);
        if (matchedLoop != null) break;
      }
    }
    expect(matchedLoop, isNotNull);
    expect(matchedLoop!.returnCount, 1);
    expect(matchedLoop.resolved, isTrue);

    expect(formatFlowNextSubtitle('审查：合并前核对与视觉校对'), '下一步 · 合并前核对与视觉校对');
    expect(formatFlowNextSubtitle('开发：批注导出 PDF 功能'), '下一步 · 批注导出 PDF 功能');
    expect(formatFlowNextSubtitle('下一步：样本书集回归验证'), '下一步 · 样本书集回归验证');
    expect(formatFlowNextSubtitle('合并前核对'), '下一步 · 合并前核对');
    expect(formatFlowNextSubtitle('  '), isNull);

    expect(formatRequirementScopedMessage('请补上边界测试', requirementId: 'R14'), '【关联需求 R14】请补上边界测试');
    expect(formatRequirementScopedMessage('【关联需求 R14】请补上边界测试', requirementId: 'R14'), '【关联需求 R14】请补上边界测试');
    expect(formatRequirementScopedMessage('全局询问进度', requirementId: null), '全局询问进度');

    final summary = TeamSummary.fromJson(const {
      'id': 'demo',
      'name': '读书笔记开发组',
      'projectId': 'p1',
      'flowPendingCount': 2,
      'stats': {'waitingApprovals': 5, 'blockedTasks': 1, 'totalTasks': 6, 'doneTasks': 3},
      'members': [
        {'sessionId': 's0', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'running'},
        {'sessionId': 's1', 'displayName': '后端', 'role': 'member', 'agent': 'codex', 'liveState': 'waiting_approval'},
      ],
    });
    expect(summary.flowPendingCount, 2);
    expect(summary.alertCountFor(watchdogEnabled: true, preferFlowPending: true), 6);
    expect(summary.alertCountFor(watchdogEnabled: true, preferFlowPending: false), greaterThanOrEqualTo(5));
    final neutral = teamNeutralSummaryText(summary);
    expect(neutral, isNot(contains('待批')));
    expect(neutral, isNot(contains('受阻')));
    expect(neutral, contains('活跃'));
  });

  test('待處理總數 attentionCount 與舊內核回退：涵蓋無開放需求、@成员審批、統籌自身等待、統籌阻擋、僅返工決定、兩者並存與無新欄位', () {
    TeamSummary mkTeam({
      String id = 't1',
      int? attentionCount,
      int? flowPendingCount,
      int? pendingItems,
      int waitingApprovals = 0,
      int blockedTasks = 0,
      int attentionTasks = 0,
      Map<String, Object?>? watchdog,
      List<Map<String, Object?>>? members,
    }) => TeamSummary.fromJson({
      'id': id,
      'name': '团队 $id',
      'projectId': 'p1',
      'watchdog': ?watchdog,
      'stats': {
        'totalTasks': 3,
        'doneTasks': 1,
        'waitingApprovals': waitingApprovals,
        'blockedTasks': blockedTasks,
        'attentionTasks': attentionTasks,
        'pendingItems': ?pendingItems,
        'flowPendingCount': ?flowPendingCount,
        'attentionCount': ?attentionCount,
      },
      'members':
          members ??
          const [
            {'sessionId': 's0', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'running'},
            {'sessionId': 'm1', 'displayName': '成员甲', 'role': 'member', 'agent': 'codex', 'liveState': 'running'},
          ],
    });

    // 1. 沒有開放需求但成員等批准：flowPendingCount = 0，pendingItems = 1，attentionCount = 1。
    final noReqMemberApproval = mkTeam(
      id: 'no-req',
      flowPendingCount: 0,
      pendingItems: 1,
      attentionCount: 1,
      waitingApprovals: 1,
    );
    expect(noReqMemberApproval.alertCountFor(watchdogEnabled: true, preferFlowPending: true), 1);

    // 2. 直接 @成员 的審批：flowPendingCount = 0，pendingItems = 1，attentionCount = 1。
    final directMentionApproval = mkTeam(
      id: 'dm',
      flowPendingCount: 0,
      pendingItems: 1,
      attentionCount: 1,
      waitingApprovals: 1,
    );
    expect(directMentionApproval.alertCountFor(watchdogEnabled: true, preferFlowPending: true), 1);

    // 3. 統籌自己在等使用者：flowPendingCount = 0，pendingItems = 1，attentionCount = 1。
    final leaderOwnWait = mkTeam(
      id: 'lead-wait',
      flowPendingCount: 0,
      pendingItems: 1,
      attentionCount: 1,
      waitingApprovals: 1,
      members: const [
        {'sessionId': 's0', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'waiting_approval'},
      ],
    );
    expect(leaderOwnWait.alertCountFor(watchdogEnabled: true, preferFlowPending: true), 1);

    // 4. 統籌無法接收通知：flowPendingCount = 0，pendingItems = 1，attentionCount = 1。
    final leaderUnavailable = mkTeam(
      id: 'lead-off',
      flowPendingCount: 0,
      pendingItems: 1,
      attentionCount: 1,
      watchdog: const {'pendingLeaderNotices': 2, 'oldestPendingAt': 1000, 'leaderBlockReason': 'offline'},
    );
    expect(leaderUnavailable.alertCountFor(watchdogEnabled: true, preferFlowPending: true), 1);

    // 5. 只有返工決定關卡：flowPendingCount = 1，pendingItems = 0，attentionCount = 1；巡檢 nextAttentionTarget 亦能命中。
    final onlyReworkGate = mkTeam(id: 'rework-only', flowPendingCount: 1, pendingItems: 0, attentionCount: 1);
    expect(onlyReworkGate.alertCountFor(watchdogEnabled: true, preferFlowPending: true), 1);
    final nextTarget = nextAttentionTarget(
      orderedSessions: const [],
      teams: [onlyReworkGate],
      fallbackTeams: const [],
      delta: 1,
      watchdogEnabled: (_) => true,
      preferFlowPending: (_) => true,
    );
    expect(nextTarget, isA<TeamAttentionTarget>());
    expect((nextTarget! as TeamAttentionTarget).team.id, 'rework-only');

    // 6. 需求內與需求外同時有待處理（後端已去重 attentionCount = 2，flowPendingCount = 1，pendingItems = 2）：不重複計算。
    final bothInAndOut = mkTeam(
      id: 'both',
      flowPendingCount: 1,
      pendingItems: 2,
      attentionCount: 2,
      waitingApprovals: 2,
    );
    expect(bothInAndOut.alertCountFor(watchdogEnabled: true, preferFlowPending: true), 2);
    expect(
      teamWaitingCount(
        [noReqMemberApproval, onlyReworkGate, bothInAndOut],
        const [],
        watchdogEnabled: (_) => true,
        preferFlowPending: (_) => true,
      ),
      4,
    );
    expect(
      waitingTeams(
        [noReqMemberApproval, onlyReworkGate, bothInAndOut],
        watchdogEnabled: (_) => true,
        preferFlowPending: (_) => true,
      ).map((t) => t.id),
      ['no-req', 'rework-only', 'both'],
    );

    // 7. 舊執行內核沒有 attentionCount 新欄位：取 flowPendingCount 與原有算法的較大值，不可因前者是 0 就當作沒有。
    final legacyKernelZeroFlow = mkTeam(id: 'old-0', flowPendingCount: 0, pendingItems: 1, waitingApprovals: 1);
    expect(legacyKernelZeroFlow.alertCountFor(watchdogEnabled: true, preferFlowPending: true), 1);
    final legacyKernelGateOnly = mkTeam(id: 'old-gate', flowPendingCount: 2, pendingItems: 0);
    expect(legacyKernelGateOnly.alertCountFor(watchdogEnabled: true, preferFlowPending: true), 2);
  });

  test('countUnassignedActiveTasks 僅統計無 requirementId 且未完成／未取消的活躍與等待任務', () {
    TeamTask mkTask(String id, {String? reqId, required String status}) => TeamTask(
      id: id,
      teamId: 'demo',
      code: id.toUpperCase(),
      title: '任务 $id',
      status: status,
      requirementId: reqId,
      createdAt: 1000,
      updatedAt: 2000,
    );

    expect(countUnassignedActiveTasks(const []), 0);
    expect(
      countUnassignedActiveTasks([
        mkTask('t1', reqId: 'R14', status: 'running'),
        mkTask('t2', reqId: null, status: 'done'),
        mkTask('t3', reqId: '  ', status: 'cancelled'),
      ]),
      0,
    );
    expect(
      countUnassignedActiveTasks([
        mkTask('t1', reqId: 'R14', status: 'running'),
        mkTask('t2', reqId: null, status: 'running'),
        mkTask('t3', reqId: '', status: 'blocked'),
        mkTask('t4', reqId: '   ', status: 'paused'),
        mkTask('t5', reqId: null, status: 'queued'),
        mkTask('t6', reqId: null, status: 'done'),
        mkTask('t7', reqId: null, status: 'cancelled'),
      ]),
      4,
    );
  });

  test('preserveMarkdownSingleNewlines 為段落單一換行補硬換行，但表格、清單、標題與程式碼區塊不加', () {
    const src = '''### 派工目标
第一件事：更新 `ReadingPalette`
第二件事：核对 **对比度**
- 清单项甲
- 清单项乙
1. 步骤一
2. 步骤二

| 列名 | 值 |
| --- | --- |
| 模式 | 夜间 |

```dart
final a = 1;
final b = 2;
```
收尾第一行
收尾第二行''';

    final out = preserveMarkdownSingleNewlines(src);
    expect(out, contains('### 派工目标\n第一件事'));
    expect(out, isNot(contains('### 派工目标  \n')));
    expect(out, contains('第一件事：更新 `ReadingPalette`  \n第二件事：核对 **对比度**\n- 清单项甲'));
    expect(out, contains('- 清单项甲\n- 清单项乙'));
    expect(out, contains('1. 步骤一\n2. 步骤二'));
    expect(out, contains('| 列名 | 值 |\n| --- | --- |\n| 模式 | 夜间 |'));
    expect(out, contains('```dart\nfinal a = 1;\nfinal b = 2;\n```'));
    expect(out, isNot(contains('final a = 1;  \n')));
    expect(out, contains('收尾第一行  \n收尾第二行'));
  });

  test('cleanFlowInlineText 沿用 stripMarkdownInline 去除短摘要中的 **、反引號與 #', () {
    expect(cleanFlowInlineText('### 完成 **夜间护眼** 与 `palette.dart` 适配'), '完成 夜间护眼 与 palette.dart 适配');
    expect(cleanFlowInlineText('## 结论\n- 修复 `toc` 锚点\n- 补齐 **回归测试**'), '结论 修复 toc 锚点 补齐 回归测试');
  });

  test('FlowProjectedCard 與需求摘要：任務卡編號、返工前序編號、合成審查卡雙編號與非任務節點無編號', () {
    final snapC = _sample(samples, 'c');
    final selC = snapC.selected!;
    final collapsedBlocks = projectFlowDiagramBlocks(selC, asOf: snapC.asOf);
    final parallelRow = collapsedBlocks.whereType<FlowRowBlock>().firstWhere((b) => b.cards.length == 2);
    final quotaCard = parallelRow.cards[0];
    final reworkHead = parallelRow.cards[1];
    expect(quotaCard.displayTaskCode, 'T6');
    expect(reworkHead.displayTaskCode, 'T11');
    expect(reworkHead.priorTaskCodes, ['T7', 'T9']);

    // 合成審查卡（review:22 + task:T12）卡面主要顯示被審任務編號 T11，並保留審查任務自身編號 T12 供詳情一併呈現。
    final synthReview = reworkHead.trailingChainCards.single;
    expect(synthReview.isSynthesizedReview, isTrue);
    expect(synthReview.displayTaskCode, 'T11');
    expect(synthReview.pairedReviewTaskCode, 'T12');

    // 展開返工歷史後，每一輪顯示自己的編號，且各自記錄其前序編號。
    final expandedBlocks = projectFlowDiagramBlocks(selC, asOf: snapC.asOf, expandedChainRoots: const {'task:T7'});
    final expParallel = expandedBlocks.whereType<FlowRowBlock>().firstWhere((b) => b.cards.length == 2);
    final round1 = expParallel.cards[1];
    expect(round1.displayTaskCode, 'T7');
    expect(round1.priorTaskCodes, isEmpty);
    final chainTasks = [
      for (final c in round1.trailingChainCards)
        if (c.primary.kind == 'task') c,
    ];
    expect([for (final c in chainTasks) c.displayTaskCode], ['T9', 'T11']);
    expect(chainTasks[0].priorTaskCodes, ['T7']);
    expect(chainTasks[1].priorTaskCodes, ['T7', 'T9']);

    // 非任務節點（wait、verify、merge）不產生任務編號。
    final snapD = _sample(samples, 'd');
    final expD = projectFlowDiagramBlocks(snapD.selected!, asOf: snapD.asOf, prefixExpanded: true);
    final foldedCards = expD.whereType<FlowFoldedPrefixBlock>().single.cards;
    for (final c in foldedCards) {
      if (c.primary.kind == 'task') {
        expect(c.displayTaskCode, isNotNull);
      } else {
        expect(c.displayTaskCode, isNull, reason: '${c.primary.kind} 节点无任务编号');
      }
    }

    // 本需求摘要：單筆任務與審查帶對應任務編號，關卡與批次聚合列為 null。
    final summaryA = buildRequirementSummaryItems(_sample(samples, 'a'));
    expect(summaryA.where((it) => it.nodeId == 'task:T2').single.taskCode, 'T2');
    expect(summaryA.where((it) => it.nodeId == 'wait:D14').single.taskCode, isNull);
  });

  test('排隊中節點：不計入 isRunning、忽略舊版 startedAt 不計時、保留成員現任模型、並排分組分開計數、不被自動收合', () {
    final legacyQueued = FlowDiagramNode.fromJson({
      'id': 'task:T8',
      'kind': 'task',
      'title': '等待前序接口完成后联调',
      'stage': 'develop',
      'state': 'queued',
      'ownerId': 'm1',
      'startedAt': 1700000000000,
      'taskCode': 'T8',
      'waitingForTask': 'T5',
    });
    expect(legacyQueued.isQueued, isTrue);
    expect(legacyQueued.isRunning, isFalse);
    expect(legacyQueued.startedAt, isNull, reason: '旧版执行内核送出 startedAt 时也必须忽略');
    expect(legacyQueued.waitingForTask, 'T5');
    expect(flowNodeElapsedMs(legacyQueued, asOf: 1700000600000), isNull);

    // 即使直接以建構子帶入 startedAt，flowNodeElapsedMs 對 queued 仍回傳 null。
    const directQueued = FlowDiagramNode(
      id: 'task:T9',
      kind: 'task',
      title: '直接构造排队节点',
      stage: 'develop',
      state: 'queued',
      startedAt: 1700000000000,
      taskCode: 'T9',
    );
    expect(flowNodeElapsedMs(directQueued, asOf: 1700000900000), isNull);

    const owner = FlowDiagramMember(id: 'm1', name: '后端开发', agent: 'codex', model: 'gpt-5.4');
    expect(resolveFlowNodeModel(legacyQueued, owner), 'GPT-5.4', reason: '未结束的排队节点仍回退成员现任模型');

    // 並排分組標頭分開統計實際執行與排隊項數。
    const runNode = FlowDiagramNode(id: 'task:T1', kind: 'task', title: '执行一', stage: 'develop', state: 'running');
    expect(formatFlowParallelGroupLabel([runNode, runNode, legacyQueued], stagePrefix: '开发'), '开发 · 同时进行 2 项 · 排队 1 项');
    expect(formatFlowParallelGroupLabel([legacyQueued, directQueued], stagePrefix: '开发'), '开发 · 排队 2 项');
    expect(formatFlowParallelGroupLabel([runNode, legacyQueued]), '同时进行 1 项 · 排队 1 项');

    // 自動收合判斷：前序若含 queued 節點，queued 及其後節點保持展開，不被當成已完成收起。
    final nodes = <FlowDiagramNode>[
      for (var i = 1; i <= 5; i++)
        FlowDiagramNode(id: 'task:T$i', kind: 'task', title: '完成 $i', stage: 'develop', state: 'done'),
      legacyQueued,
      const FlowDiagramNode(id: 'task:T10', kind: 'task', title: '完成 6', stage: 'develop', state: 'done'),
    ];
    final sel = FlowDiagramSelected(
      id: 'R1',
      nodes: nodes,
      rows: [
        for (final n in nodes) [n.id],
      ],
      edges: const [],
      details: const {},
    );
    final blocks = projectFlowDiagramBlocks(sel, asOf: 1700000600000);
    expect(blocks.whereType<FlowFoldedPrefixBlock>(), isEmpty, reason: '遇到排队节点立即停止前序完成收合');
  });
}
