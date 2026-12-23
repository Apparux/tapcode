// 團隊流程純函式與快照解析單元測試（使用 28491bfa 真接口擷取之 prototype.json／stress.json，
// 並補齊執行中成員去重、返工斷鏈、驗證過期與 rank 排序邊界測試）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team.dart' show TeamAttention;
import 'package:tap_code/logic/team_flow.dart';
import 'package:tap_code/logic/team_pending.dart' show TeamPendingItem, TeamPendingKind, TeamPendingTone;
import 'package:tap_code/logic/team_session.dart';
import 'package:tap_code/state/prefs.dart';

Map<String, dynamic> _loadFixture(String name) =>
    jsonDecode(File('test/fixtures/flow/$name').readAsStringSync()) as Map<String, dynamic>;

/// 構造含多位執行中成員、無證據 busy 成員、排隊成員與等待事項的最小協議樣例。
Map<String, dynamic> _protocolExecutingFixture() => {
  'schema': 1,
  'teamId': 'team-proto-exec',
  'revision': 2001,
  'lastSeq': 500,
  'asOf': 1797472800000,
  'digest': 'sha256:exec01',
  'complete': true,
  'gaps': [
    {
      'code': 'stageNotRecorded',
      'count': 4,
      'nodes': ['task:T1', 'task:T2', 'task:T3', 'task:T4'],
    },
    {
      'code': 'unknownReference',
      'count': 1,
      'refs': [
        {'node': 'task:T4', 'field': 'reworkOf'},
      ],
    },
  ],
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
    // 同一成員執行兩個節點並有排隊節點：只計 1 位執行中成員，不計入排隊成員。
    {
      'memberId': 'sess-lin',
      'name': '小林',
      'agent': 'codex',
      'role': 'member',
      'state': 'executing',
      'liveState': 'running',
      'cli': 'busy',
      'executing': ['task:T1', 'task:T2'],
      'queued': ['task:T5'],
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
    // CLI 忙碌但無綁定任務執行證據（state: busy, executing: []）：不計入執行中成員。
    {
      'memberId': 'sess-he',
      'name': '小禾',
      'agent': 'agy',
      'role': 'member',
      'state': 'busy',
      'liveState': 'running',
      'cli': 'busy',
      'executing': [],
      'queued': [],
      'assigned': ['task:T4'],
    },
    // 僅排隊：不計入執行中成員，計入 queuedMembers。
    {
      'memberId': 'sess-ning',
      'name': '阿宁',
      'agent': 'claude',
      'role': 'member',
      'state': 'standby',
      'liveState': 'standby',
      'cli': 'stopped',
      'executing': [],
      'queued': ['task:T6'],
      'assigned': [],
    },
  ],
  'requirements': [
    {
      'id': 'R1',
      'title': 'Windows 端支持',
      'status': 'open',
      'attention': 'userPending',
      'rank': [0, 1, 'R1'],
      'createdAt': 1797400000000,
      'updatedAt': 1797472000000,
      'finishedAt': null,
      'stages': {
        'plan': {'state': 'notRecorded', 'nodes': []},
        'develop': {'state': 'notRecorded', 'nodes': []},
        'review': {
          'state': 'partial',
          'passed': 1,
          'rework': 1,
          'notReviewed': 0,
          'nodes': ['review:rv-1'],
        },
        'verify': {'state': 'expired', 'failed': 0, 'nodes': []},
        'deliver': {
          'state': 'partial',
          'nodes': ['merge:B1'],
        },
        'other': {
          'state': 'running',
          'nodes': ['task:T1', 'task:T4'],
        },
      },
      'batches': [
        {
          'id': 'B1',
          'title': '第一批',
          'status': 'merged',
          'current': false,
          'home': true,
          'mergedCommit': 'abc1234',
          'verify': {'state': 'expired', 'match': 'integratingWindow', 'passed': 0, 'total': 0, 'nodes': []},
        },
        {
          'id': 'B2',
          'title': '第二批',
          'status': 'running',
          'current': true,
          'home': true,
          'verify': {'state': 'notStarted', 'match': 'integratingWindow', 'passed': 0, 'total': 0, 'nodes': []},
        },
      ],
      'branches': [
        {
          'root': 'task:T1',
          'tip': 'task:T4',
          'path': ['task:T1', 'review:rv-1', 'task:T4'],
          'state': 'rework',
          'round': 2,
        },
      ],
      'rework': {'rounds': 2, 'reworks': 1, 'reworkTasks': 2, 'retries': 2, 'unknownChains': 1},
      'counts': {'tasks': 2, 'open': 2, 'done': 0, 'cancelled': 0, 'reworks': 1, 'reworkTasks': 2},
      'nodes': [
        {
          'id': 'task:T1',
          'kind': 'task',
          'taskId': 't-1',
          'taskCode': 'T1',
          'title': '内核适配',
          'requirementId': 'R1',
          'batchId': 'B2',
          'batchRequirementId': null,
          'stage': 'other',
          'stageName': null,
          'stageSource': 'notRecorded',
          'state': 'running',
          'stateReason': null,
          'status': 'running',
          'waitReason': null,
          'owner': {'memberId': 'sess-lin', 'name': '小林', 'agent': 'codex'},
          'round': 1,
          'roundAtLeast': null,
          'reworkOf': null,
          'reworkSource': 'none',
          'retries': 2,
          'attempts': 3,
          'evidence': [
            {
              'kind': 'attempt',
              'id': 'att-1',
              'attemptKind': 'assign',
              'writtenAt': 1797471000000,
              'confirmedAt': 1797471001000,
              'turnOpen': true,
            },
            {'kind': 'cli', 'cli': 'busy', 'turnTask': true},
          ],
          'waitIds': ['approval:ap-1'],
        },
        {
          'id': 'task:T4',
          'kind': 'task',
          'taskId': 't-4',
          'taskCode': 'T4',
          'title': '返工断链测试',
          'requirementId': 'R1',
          'batchId': 'B2',
          'stage': 'other',
          'stageSource': 'notRecorded',
          'state': 'assigned',
          'stateReason': 'notWritten',
          'status': 'running',
          'owner': {'memberId': 'sess-he', 'name': '小禾', 'agent': 'agy'},
          'round': null,
          'roundAtLeast': 3,
          'reworkOf': null,
          'reworkSource': 'unknown',
          'retries': 0,
          'attempts': 1,
          'waitIds': [],
        },
        {
          'id': 'merge:B1',
          'kind': 'merge',
          'batchId': 'B1',
          'requirementId': 'R1',
          'stage': 'deliver',
          'stageSource': 'derived',
          'state': 'done',
          'mergedCommit': 'abc1234',
          'endedAt': 1797460000000,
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
          'state': 'done',
          'nodes': ['task:T3'],
        },
      },
      'batches': [
        {'id': 'B4', 'title': '面板', 'status': 'integrating', 'current': true, 'home': true},
      ],
      'counts': {'tasks': 1, 'open': 0, 'done': 1, 'cancelled': 0, 'reworks': 0},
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
        {
          'id': 'verify:B4:vj-1',
          'kind': 'verify',
          'jobId': 'vj-1',
          'name': 'Flutter 测试',
          'requirementId': 'R4',
          'batchId': 'B4',
          'stage': 'verify',
          'stageName': 'Flutter 测试',
          'stageSource': 'derived',
          'match': 'integratingWindow',
          'state': 'failed',
          'status': 'failed',
          'failedTests': ['test_a', 'test_b'],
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
          'nodes': ['task:T6'],
        },
      },
      'counts': {'tasks': 1, 'open': 1, 'done': 0, 'cancelled': 0, 'reworks': 0},
      'nodes': [
        {
          'id': 'task:T6',
          'kind': 'task',
          'taskCode': 'T6',
          'title': '重连状态机',
          'requirementId': 'R3',
          'stage': 'other',
          'stageSource': 'notRecorded',
          'state': 'queued',
          'stateReason': 'waitingResource',
          'status': 'pending',
          'waitReason': '等待资源：内存不足',
          'owner': {'memberId': 'sess-ning', 'name': '阿宁', 'agent': 'claude'},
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
    // 等待更久（since 更小）的提問卡：關聯未知，應排在前面。
    {
      'id': 'approval:q-1',
      'kind': 'question',
      'watchdogKind': null,
      'source': {'sessionId': 'sess-lead', 'role': 'leader', 'approvalId': 'q-1', 'seq': 100},
      'reason': '需要支持 Windows 10 吗？',
      'tool': 'AskUserQuestion',
      'since': 1797470000000,
      'userPending': true,
      'options': [
        {'label': 'Windows 10 和 11', 'description': null},
        {'label': '仅 Windows 11', 'description': '更小维护面'},
      ],
      'targets': [
        {'requirementId': null, 'nodeId': null, 'impact': 'unknown'},
      ],
      'targetsKnown': false,
      'related': [],
      'action': {'kind': 'locate', 'sessionId': 'sess-lead', 'seq': 100},
      'state': 'open',
    },
    // 較新但直接綁定 R1/T1 的權限審批（合併 1 條看守事故，只計 1 件）。
    {
      'id': 'approval:ap-1',
      'kind': 'approval',
      'watchdogKind': null,
      'source': {'sessionId': 'sess-lin', 'role': 'member', 'approvalId': 'ap-1', 'nodeId': 'task:T1', 'seq': 105},
      'reason': '允许执行 cargo test？',
      'tool': 'Bash',
      'since': 1797471500000,
      'userPending': true,
      'options': [],
      'targets': [
        {'requirementId': 'R1', 'nodeId': 'task:T1', 'impact': 'direct'},
        {'requirementId': 'R1', 'nodeId': 'task:T1', 'impact': 'direct'},
      ],
      'targetsKnown': true,
      'related': ['watchdog:wd-1'],
      'action': {'kind': 'locate', 'sessionId': 'sess-lin', 'seq': 105},
      'state': 'open',
    },
    // 等統籌指示（userPending: false）：不計入待使用者處理。
    {
      'id': 'watchdog:wd-2',
      'kind': 'watchdog',
      'watchdogKind': 'awaitingInstruction',
      'source': {'sessionId': 'sess-ze', 'role': 'member', 'incidentId': 'wd-2', 'nodeId': 'task:T3'},
      'reason': '成员已汇报进度，等待统筹指示',
      'since': 1797469000000,
      'userPending': false,
      'options': [],
      'targets': [
        {'requirementId': 'R4', 'nodeId': 'task:T3', 'impact': 'direct'},
      ],
      'targetsKnown': true,
      'related': [],
      'action': {'kind': 'locate', 'sessionId': 'sess-ze', 'seq': null},
      'state': 'open',
    },
  ],
  'deliveries': [],
};

void main() {
  group('teamFlowSupported', () {
    test('識別布林與版本號能力旗標', () {
      expect(teamFlowSupported(const {'teamFlow': 1}), isTrue);
      expect(teamFlowSupported(const {'teamFlow': 2}), isTrue);
      expect(teamFlowSupported(const {'teamFlow': true}), isTrue);
      expect(teamFlowSupported(const {'teamFlow': 0}), isFalse);
      expect(teamFlowSupported(const {'teamFlow': false}), isFalse);
      expect(teamFlowSupported(const {'teamDashboard': true}), isFalse);
    });
  });

  group('真接口樣例解析（28491bfa + flow-seed.mjs）', () {
    test('prototype.json：解析頂層能力、權限、4 開放需求、3 人執行、1 人排隊、1 已取消、1 未歸屬與提問卡', () {
      final snap = FlowSnapshot.fromJson(_loadFixture('prototype.json'));
      expect(snap.schema, 1);
      expect(snap.complete, isTrue);
      expect(snap.access.scope, 'team');
      expect(snap.access.hiddenCount, 0);
      expect(snap.capabilities.stages, 'derived');
      expect(snap.capabilities.explicitDependencies, isFalse);
      expect(snap.capabilities.sharedWaits, isFalse);
      expect(snap.capabilities.decisions, 'locate');

      final stats = computeFlowStats(snap);
      expect(stats.openRequirements, 4);
      expect(stats.executingMembers, 3);
      expect(stats.queuedMembers, 1);
      expect(stats.userPendingItems, 1);
      expect(stats.openRequirements, snap.summary.openRequirements);
      expect(stats.executingMembers, snap.summary.executingMembers);
      expect(stats.queuedMembers, snap.summary.queuedMembers);
      expect(stats.userPendingItems, snap.summary.userPendingItems);
      expect(stats.userPendingTargets, snap.summary.userPendingTargets);
      expect(stats.userPendingUnknownTargets, snap.summary.userPendingUnknownTargets);
      expect(stats.attentionRequirements, snap.summary.attentionRequirements);
      expect(stats.unownedTasks, snap.summary.unownedTasks);

      expect(snap.requirements.first.id, 'R4');
      expect(snap.requirements.first.attention, 'failed');
      expect(snap.ended.count, 1);
      expect(snap.ended.requirements.single.status, 'cancelled');
      expect(snap.unowned.length, 1);
      expect(snap.unowned.single.id, 'task:T12');

      final pendingWaits = sortedUserPendingWaits(snap);
      expect(pendingWaits.length, 1);
      expect(pendingWaits.single.kind, 'question');
      expect(pendingWaits.single.hasUnknownImpact, isTrue);
      expect(flowGapNotes(snap), contains('依赖未记录，展开后按批次分组'));
    });

    test('stress.json：20 開放需求 / 200 任務（198 + 2 未歸屬）、統計與 summary 一致、首次預設緊湊', () {
      final snap = FlowSnapshot.fromJson(_loadFixture('stress.json'));
      expect(snap.requirements.length, 20);
      expect(snap.unownedCount, 2);
      expect(snap.ended.count, 2);
      expect(snap.ended.requirements.any((e) => e.status == 'done' && e.merged.isNotEmpty), isTrue);
      expect(snap.ended.requirements.any((e) => e.status == 'cancelled'), isTrue);
      expect(flowDefaultCompact(snap), isTrue);
      expect(flowDefaultCompact(snap, savedCompact: false), isFalse);

      final stats = computeFlowStats(snap);
      expect(stats.openRequirements, 20);
      expect(stats.executingMembers, snap.summary.executingMembers);
      expect(stats.queuedMembers, snap.summary.queuedMembers);
      expect(stats.userPendingItems, snap.summary.userPendingItems);
      expect(stats.userPendingUnknownTargets, snap.summary.userPendingUnknownTargets);
      expect(stats.attentionRequirements, snap.summary.attentionRequirements);
      expect(stats.unownedTasks, 2);

      // 開放需求任務節點 + 2 筆未歸屬共 198 筆顯示任務，加上已結束需求任務合計 200 筆。
      final openTaskCount = snap.requirements.fold<int>(
        0,
        (sum, r) => sum + r.nodes.where((n) => n.kind == 'task').length,
      );
      final endedTaskCount = snap.ended.requirements.fold<int>(0, (sum, e) => sum + e.counts.tasks);
      expect(openTaskCount + snap.unowned.length, 198);
      expect(openTaskCount + snap.unowned.length + endedTaskCount, 200);
    });
  });

  group('協議語義測試（執行中去重、排隊、提問卡、返工斷鏈、驗證與 rank）', () {
    test('成員去重：僅計有 executing 證據者，無證據 busy 與排隊不算執行中；提醒一件只計一次且按等待時長排序', () {
      final snap = FlowSnapshot.fromJson(_protocolExecutingFixture());
      final stats = computeFlowStats(snap);
      expect(stats.openRequirements, 3);
      expect(stats.executingMembers, 2);
      expect(stats.queuedMembers, 1);
      expect(stats.userPendingItems, 2);
      expect(stats.userPendingTargets, 1);
      expect(stats.userPendingUnknownTargets, 1);
      expect(stats.attentionRequirements, 2);

      // 待使用者處理排除 awaitingInstruction，並照 since 由久到短排列。
      final waits = sortedUserPendingWaits(snap);
      expect(waits.map((w) => w.id).toList(), ['approval:q-1', 'approval:ap-1']);
      expect(waits.first.hasUnknownImpact, isTrue);
      expect(waits.last.directRequirementIds, ['R1']);
      expect(waits.last.related, ['watchdog:wd-1']);

      // 需要关注不含普通排隊（R3）。
      final attn = filterFlowRequirements(snap, attentionOnly: true);
      expect(attn.map((r) => r.id).toList(), ['R1', 'R4']);

      // 驗證過期顯示「记录已清除」，非未驗證。
      final r1 = snap.requirementById('R1')!;
      expect(flowStageCellText(r1.stageOf(FlowStageKey.verify), r1, FlowStageKey.verify), '记录已清除');
      expect(flowStageTitle(FlowStageKey.other, derived: true), '未标阶段');

      // 節點類型：merge 節點標題與狀態。
      final mergeNode = r1.nodeById('merge:B1')!;
      expect(mergeNode.displayTitle, contains('B1'));
      expect(flowNodeStateLabel(mergeNode), '已合入');
    });

    test('rank=[等級, 編號數字, id] 排序：settled 排在 undispatched 之後、ended 之前；無數字排在有數字之後', () {
      expect(flowAttentionLabel('settled'), '任务已完成，待关闭');
      final rUndisp = FlowRequirement.fromJson({'id': 'R5', 'title': '未派发', 'attention': 'undispatched'});
      final rSettled = FlowRequirement.fromJson({'id': 'R6', 'title': '待关闭', 'attention': 'settled'});
      final rEnded = FlowRequirement.fromJson({'id': 'R7', 'title': '已结束', 'attention': 'ended'});
      expect(rUndisp.rankLevel, 5);
      expect(rSettled.rankLevel, 6);
      expect(rEnded.rankLevel, 7);
      expect(orderFlowRequirements([rEnded, rSettled, rUndisp]).map((r) => r.id).toList(), ['R5', 'R6', 'R7']);

      final r10 = FlowRequirement.fromJson({
        'id': 'R10',
        'title': '第十项',
        'attention': 'running',
        'rank': [3, 10, 'R10'],
      });
      final r2 = FlowRequirement.fromJson({
        'id': 'R2',
        'title': '第二项',
        'attention': 'running',
        'rank': [3, 2, 'R2'],
      });
      final rAlpha = FlowRequirement.fromJson({
        'id': 'ALPHA',
        'title': '无数字',
        'attention': 'running',
        'rank': [3, null, 'ALPHA'],
      });
      final r1 = FlowRequirement.fromJson({
        'id': 'R1',
        'title': '第一项',
        'attention': 'userPending',
        'rank': [0, 1, 'R1'],
      });

      final natural = orderFlowRequirements([rAlpha, r10, r2, r1]);
      expect(natural.map((r) => r.id).toList(), ['R1', 'R2', 'R10', 'ALPHA']);

      final r10Urgent = FlowRequirement.fromJson({
        'id': 'R10',
        'title': '第十项',
        'attention': 'userPending',
        'rank': [0, 10, 'R10'],
      });
      final r11 = FlowRequirement.fromJson({
        'id': 'R11',
        'title': '新需求',
        'attention': 'failed',
        'rank': [1, 11, 'R11'],
      });
      final frozen = orderFlowRequirements(
        [r10Urgent, r11, r2, r1, rAlpha],
        pinnedOrder: const ['R1', 'R2', 'R10', 'ALPHA'],
      );
      // 既有凍結項保持相對順序（R10 仍在 R2 之後不跳行），但新進的高優先需求 R11（rank 1）照 rank 插入 R2（rank 3）前。
      expect(frozen.map((r) => r.id).toList(), ['R1', 'R11', 'R2', 'R10', 'ALPHA']);
    });

    test('搜尋支援需求編號、標題、任務編號、驗證名稱與成員名', () {
      final snap = FlowSnapshot.fromJson(_loadFixture('prototype.json'));
      expect(filterFlowRequirements(snap, query: 'R4').map((r) => r.id), ['R4']);
      expect(filterFlowRequirements(snap, query: '私有版').map((r) => r.id), ['R2']);
      expect(filterFlowRequirements(snap, query: 'T44').map((r) => r.id), ['R2']);
      expect(filterFlowRequirements(snap, query: '小禾').map((r) => r.id), ['R3']);
    });

    test('flowSnapshotNewer 拒絕舊修訂號與同修訂號的較舊 asOf', () {
      const current = FlowSnapshot(teamId: 't1', revision: 10, asOf: 2000);
      expect(flowSnapshotNewer(const FlowSnapshot(teamId: 't1', revision: 9, asOf: 9999), current), isFalse);
      expect(flowSnapshotNewer(const FlowSnapshot(teamId: 't1', revision: 10, asOf: 1999), current), isFalse);
      expect(flowSnapshotNewer(const FlowSnapshot(teamId: 't1', revision: 10, asOf: 2000), current), isTrue);
      expect(flowSnapshotNewer(const FlowSnapshot(teamId: 't1', revision: 11, asOf: 1000), current), isTrue);
    });

    test('flowReworkSummary 區分正常返工、outsideSnapshot reworkOfCode、斷鏈 roundAtLeast 與重試次數', () {
      expect(flowReworkSummary(const FlowNode(id: 'n1', kind: 'task', round: 1, retries: 0)), isNull);
      expect(flowReworkSummary(const FlowNode(id: 'n2', kind: 'task', round: 1, retries: 2)), '重试 2 次');
      expect(
        flowReworkSummary(
          const FlowNode(
            id: 'n3',
            kind: 'task',
            round: 2,
            reworkOf: 'task:T46',
            reworkOfCode: 'T46',
            reworkSource: 'recorded',
          ),
        ),
        '第 2 轮，返工 1 次（源自 T46）',
      );
      expect(
        flowReworkSummary(
          const FlowNode(
            id: 'n3b',
            kind: 'task',
            round: 2,
            reworkOf: null,
            reworkOfCode: 'T1',
            reworkSource: 'outsideSnapshot',
          ),
        ),
        '第 2 轮，返工 1 次（源自 T1）',
      );
      expect(
        flowReworkSummary(
          const FlowNode(id: 'n4', kind: 'task', round: null, roundAtLeast: 3, reworkSource: 'unknown', retries: 1),
        ),
        '至少第 3 轮（返工来源未知） · 重试 1 次',
      );
      // 輪次與下限皆未知時不得推斷為第 2 輪，改寫「返工轮次未知」。
      expect(
        flowReworkSummary(
          const FlowNode(
            id: 'n5',
            kind: 'task',
            round: null,
            roundAtLeast: null,
            reworkOf: 'task:T1#dup',
            reworkOfCode: null,
            reworkSource: 'recorded',
          ),
        ),
        '返工轮次未知（源自 T1）',
      );
      expect(
        flowReworkSummary(
          const FlowNode(id: 'n6', kind: 'task', round: null, roundAtLeast: null, reworkSource: 'unknown'),
        ),
        '返工轮次未知（来源未知）',
      );
    });

    test('S2 看守種類沿用 attentionTitle 固定文案；S3 缺 since 排在後面；S7 assigned 區分已送达與已分配', () {
      const kinds = {
        'awaitingApproval': '等待你批准',
        'awaitingAnswer': '等待回答',
        'roundLimit': '已暂停 · 已达 3 轮',
        'exited': '会话已退出，未汇报',
        'disconnected': '连接中断，状态待确认',
        'sleeping': '成员已休眠，未汇报',
        'noConclusion': '已停止，未汇报',
        'notStarted': '未开始',
        'sendFailed': '任务消息未能送达',
        'awaitingInstruction': '已汇报进度，等待指示',
      };
      for (final entry in kinds.entries) {
        final w = FlowWait(id: 'w:${entry.key}', kind: 'watchdog', watchdogKind: entry.key, state: 'open');
        expect(w.displayLabel, entry.value, reason: entry.key);
      }
      const noProgNull = FlowWait(id: 'w:np0', kind: 'watchdog', watchdogKind: 'noProgress', state: 'open');
      expect(noProgNull.displayLabel, '长时间无进展');
      const noProgTimed = FlowWait(
        id: 'w:np1',
        kind: 'watchdog',
        watchdogKind: 'noProgress',
        since: 1000 * 60 * 5,
        state: 'open',
      );
      expect(noProgTimed.displayLabelAt(now: 1000 * 60 * 20), '15 分钟无进展');

      // 無 since 的待決定排在有 since 的後面（不用 1 << 62 避免 JS 32 位元歸零）。
      final snap = FlowSnapshot(
        teamId: 't1',
        revision: 1,
        asOf: 1000,
        waits: const [
          FlowWait(id: 'w-null', kind: 'question', userPending: true, since: null, state: 'open'),
          FlowWait(id: 'w-old', kind: 'question', userPending: true, since: 100, state: 'open'),
          FlowWait(id: 'w-new', kind: 'question', userPending: true, since: 200, state: 'open'),
        ],
      );
      expect(sortedUserPendingWaits(snap).map((w) => w.id).toList(), ['w-old', 'w-new', 'w-null']);

      // 只有 delivered 寫「已送达」，其餘寫「已分配」或「已分配 · <理由>」。
      const nDeliv = FlowNode(id: 'task:T1', kind: 'task', state: 'assigned', stateReason: 'delivered');
      const nNotConf = FlowNode(id: 'task:T2', kind: 'task', state: 'assigned', stateReason: 'notConfirmed');
      const nNotWritten = FlowNode(id: 'task:T3', kind: 'task', state: 'assigned', stateReason: 'notWritten');
      const nOther = FlowNode(id: 'task:T4', kind: 'task', state: 'assigned');
      expect(flowNodeStateLabel(nDeliv), '已送达');
      expect(flowNodeStateLabel(nNotConf), '已分配 · 尚未确认收到');
      expect(flowNodeStateLabel(nNotWritten), '已分配 · 尚未写入终端');
      expect(flowNodeStateLabel(nOther), '已分配');

      final reqDeliv = FlowRequirement(
        id: 'R1',
        title: 'A',
        nodes: const [nDeliv],
        stages: const {
          FlowStageKey.other: FlowStageCell(state: 'assigned', nodes: ['task:T1']),
        },
      );
      final reqMixed = FlowRequirement(
        id: 'R2',
        title: 'B',
        nodes: const [nDeliv, nNotConf],
        stages: const {
          FlowStageKey.other: FlowStageCell(state: 'assigned', nodes: ['task:T1', 'task:T2']),
        },
      );
      expect(flowStageCellText(reqDeliv.stageOf(FlowStageKey.other), reqDeliv, FlowStageKey.other), '已送达');
      expect(flowStageCellText(reqMixed.stageOf(FlowStageKey.other), reqMixed, FlowStageKey.other), '已分配');
    });

    test('S4 略過缺 id 與非物件項目並去重；S12 未知 gap 不暴露英文代碼；O11 直接使用伺服器 summary', () {
      final snap = FlowSnapshot.fromJson({
        'teamId': 't1',
        'revision': 5,
        'asOf': 1000,
        'summary': {
          'openRequirements': 7,
          'executingMembers': 3,
          'queuedMembers': 2,
          'userPending': {'items': 1, 'targets': 2, 'unknownTargets': 0},
          'failures': 1,
          'attentionRequirements': 2,
          'unownedTasks': 4,
        },
        'gaps': [
          {'code': 'someFutureInternalGap', 'count': 2},
          {'code': 'verifyReadFailed', 'count': 1},
        ],
        'requirements': [
          'not-a-map',
          123,
          {'title': 'missing id'},
          {'id': '', 'title': 'empty id'},
          {
            'id': 'R1',
            'title': '有效需求',
            'nodes': [
              'bad-node',
              {'title': 'no id'},
              {'id': 'task:T1', 'kind': 'task', 'taskCode': 'T1', 'title': 'A'},
              {'id': 'task:T1', 'kind': 'task', 'taskCode': 'T1', 'title': '重複'},
            ],
          },
          {'id': 'R1', 'title': '重複需求'},
        ],
        'waits': [
          'bad',
          {'reason': 'no id'},
          {'id': 'w1', 'kind': 'question', 'userPending': true},
          {'id': 'w1', 'kind': 'question', 'userPending': true},
        ],
        'ended': {
          'count': 1,
          'requirements': [
            42,
            {'title': 'no id'},
            {'id': 'R9', 'title': '已結束', 'status': 'done'},
            {'id': 'R9', 'title': '重複', 'status': 'done'},
          ],
        },
      });
      expect(snap.requirements.map((r) => r.id).toList(), ['R1']);
      expect(snap.requirements.single.nodes.map((n) => n.id).toList(), ['task:T1']);
      expect(snap.waits.map((w) => w.id).toList(), ['w1']);
      expect(snap.ended.requirements.map((r) => r.id).toList(), ['R9']);
      expect(snap.droppedRecords, greaterThan(0));

      // S12 + 方案 1：讀取異常進 flowReadErrorGapNotes，未知 gap 與略過筆數寫成「部分记录不完整」不露英文代碼。
      expect(flowReadErrorGapNotes(snap), ['验证状态读取失败']);
      final struct = flowStructuralGapNotes(snap);
      expect(struct, contains('部分记录不完整'));
      expect(struct.any((n) => n.contains('someFutureInternalGap')), isFalse);

      // O11 第一點：伺服器有回傳 summary 時直接使用伺服器口徑，不在用戶端重算。
      final stats = computeFlowStats(snap);
      expect(stats.openRequirements, 7);
      expect(stats.executingMembers, 3);
      expect(stats.queuedMembers, 2);
      expect(stats.unownedTasks, 4);
    });

    test('方案 2 與方案 4 輔助函式：空階段收窄條件、手機實質階段過濾與全快照分支查表', () {
      final proto = FlowSnapshot.fromJson(_loadFixture('prototype.json'));
      expect(flowShouldCollapseEmptyStages(proto), isTrue);
      expect(flowStageSubstantiveForMobile(const FlowStageCell(state: 'notRecorded')), isFalse);
      expect(flowStageSubstantiveForMobile(const FlowStageCell(state: 'notStarted')), isFalse);
      expect(flowStageSubstantiveForMobile(const FlowStageCell(state: 'running')), isTrue);

      // 只要有任一需求記錄了 plan／develop 或 stages=explicit，即不收窄空階段。
      final explicit = FlowSnapshot.fromJson({
        'teamId': 't1',
        'revision': 1,
        'asOf': 1,
        'capabilities': {'stages': 'explicit'},
        'requirements': [
          {
            'id': 'R1',
            'title': 'A',
            'stages': {
              'plan': {'state': 'notRecorded'},
              'develop': {'state': 'notRecorded'},
            },
          },
        ],
      });
      expect(flowShouldCollapseEmptyStages(explicit), isFalse);

      final withDev = FlowSnapshot.fromJson({
        'teamId': 't1',
        'revision': 1,
        'asOf': 1,
        'capabilities': {'stages': 'derived'},
        'requirements': [
          {
            'id': 'R1',
            'title': 'A',
            'stages': {
              'plan': {'state': 'notRecorded'},
              'develop': {
                'state': 'running',
                'nodes': ['task:T1'],
              },
            },
          },
        ],
      });
      expect(flowShouldCollapseEmptyStages(withDev), isFalse);

      // 方案 4：全快照查表涵蓋跨需求與不在快照的節點。
      final crossSnap = FlowSnapshot(
        teamId: 't1',
        revision: 1,
        asOf: 1,
        unowned: const [FlowNode(id: 'task:T0', kind: 'task', taskCode: 'T0', title: '跨區節點')],
      );
      expect(flowResolveNodeLabel(crossSnap, 'task:T0').inSnapshot, isTrue);
      expect(flowResolveNodeLabel(crossSnap, 'task:T0').shortLabel, 'T0');
      final missing = flowResolveNodeLabel(crossSnap, 'task:T999');
      expect(missing.inSnapshot, isFalse);
      expect(missing.label, contains('不在当前快照'));
    });

    test('Prefs 依工作區與團隊記住分頁、密度與展開項，leaderTabFromName 正確還原', () {
      expect(leaderTabFromName('flow'), LeaderTab.flow);
      expect(leaderTabFromName('chat'), LeaderTab.chat);
      expect(leaderTabFromName('team'), LeaderTab.team);
      expect(leaderTabFromName('dashboard'), LeaderTab.dashboard);
      expect(leaderTabFromName('invalid'), isNull);

      final prefs = Prefs.memory()..useWorkspace('ws-1');
      prefs.setTeamLeaderTab('t1', 'flow');
      prefs.setTeamFlowCompact('t1', true);
      prefs.setTeamFlowExpanded('t1', {'R1', 'R4'});
      expect(prefs.teamLeaderTab('t1'), 'flow');
      expect(prefs.teamFlowCompact('t1'), isTrue);
      expect(prefs.teamFlowExpanded('t1'), {'R1', 'R4'});

      prefs.useWorkspace('ws-2');
      expect(prefs.teamLeaderTab('t1'), isNull);
      expect(prefs.teamFlowCompact('t1'), isNull);
      expect(prefs.teamFlowExpanded('t1'), isEmpty);
    });

    test('O1：flowOtherPendingCount 扣除已併入「待你决定」的同一審批與同會話等待看守事故，不重複計入', () {
      final snap = FlowSnapshot.fromJson({
        'teamId': 't1',
        'revision': 1,
        'asOf': 1000,
        'summary': {
          'openRequirements': 1,
          'executingMembers': 1,
          'queuedMembers': 0,
          'userPending': {'items': 1, 'targets': 1, 'unknownTargets': 0},
          'failures': 0,
          'attentionRequirements': 1,
          'unownedTasks': 0,
        },
        'waits': [
          {
            'id': 'question:ap-1',
            'kind': 'question',
            'source': {'sessionId': 's_fe', 'approvalId': 'ap-1'},
            'reason': '请选择方案',
            'userPending': true,
            'state': 'open',
          },
        ],
      });
      final stats = computeFlowStats(snap);

      // 同一會話 s_fe 有開著的提問卡＋對應 awaitingAnswer 看守事故：狀態列計 2 項，扣除重複後差額應為 0。
      final dupItems = [
        TeamPendingItem(
          id: 'session-approval:s_fe:ap-1',
          kind: TeamPendingKind.sessionApproval,
          memberName: '前端开发',
          sessionId: 's_fe',
          summary: '等待回答',
          tone: TeamPendingTone.waiting,
        ),
        TeamPendingItem(
          id: 'watchdog:inc-ans',
          kind: TeamPendingKind.watchdog,
          memberName: '前端开发',
          sessionId: 's_fe',
          summary: '等待回答',
          tone: TeamPendingTone.critical,
          attention: TeamAttention.fromJson({'id': 'inc-ans', 'kind': 'awaitingAnswer', 'since': 900}),
        ),
      ];
      expect(flowOtherPendingCount(snapshot: snap, stats: stats, teamPendingItems: dupItems, teamPendingCount: 2), 0);

      // 再加上一筆不同性質的 noProgress 看守事故：只計那 1 筆真實差額。
      final withOther = [
        ...dupItems,
        TeamPendingItem(
          id: 'watchdog:inc-np',
          kind: TeamPendingKind.watchdog,
          memberName: '后端开发',
          sessionId: 's_be',
          summary: '15 分钟无进展',
          tone: TeamPendingTone.critical,
          attention: TeamAttention.fromJson({'id': 'inc-np', 'kind': 'noProgress', 'since': 800}),
        ),
      ];
      expect(flowOtherPendingCount(snapshot: snap, stats: stats, teamPendingItems: withOther, teamPendingCount: 3), 1);

      // 未傳入明細清單時退回簡單相減，保持相容。
      expect(flowOtherPendingCount(snapshot: snap, stats: stats, teamPendingCount: 3), 2);
    });
  });

  group('明確階段、計畫步驟、下一步與依賴（協議第 4、8.3、9.3、15 節）', () {
    Map<String, dynamic> explicitStepsJson() => {
      'schema': 1,
      'teamId': 'team-steps',
      'revision': 200,
      'lastSeq': 50,
      'asOf': 1797500000000,
      'digest': 'sha256:steps-1',
      'complete': true,
      'gaps': [
        {
          'code': 'stageNotRecorded',
          'count': 1,
          'nodes': ['task:T99'],
        },
        {
          'code': 'unknownReference',
          'count': 2,
          'refs': [
            {'node': 'step:S4', 'field': 'taskCode'},
            {'node': 'dependency:L3', 'field': 'before'},
          ],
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
        'failures': 0,
        'attentionRequirements': 0,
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
          'title': '流程步骤可视化',
          'status': 'open',
          'attention': 'running',
          'rank': [3, 1, 'R1'],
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
              'title': '模型扩展',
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
              'title': '未标阶段杂项',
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
              'taskCode': null,
              'taskNode': null,
              'createdBy': 'sess-lead',
              'createdAt': 1000,
              'updatedAt': 1000,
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
              'id': 'step:S4',
              'kind': 'step',
              'stepId': 'S4',
              'requirementId': 'R1',
              'stage': 'verify',
              'stageSource': 'explicit',
              'name': '旧任务挂载',
              'state': 'unknown',
              'stateReason': 'taskUnknown',
              'status': 'planned',
              'taskCode': null,
              'taskNode': null,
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
            {
              'id': 'future:X1',
              'kind': 'future_kind',
              'requirementId': 'R1',
              'stage': 'other',
              'state': 'mystery_state',
              'title': '未来节点',
            },
          ],
          'waitIds': [],
        },
        {
          'id': 'R2',
          'title': '后端投影协议',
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
      'ended': {
        'count': 1,
        'limit': 20,
        'requirements': [
          {
            'id': 'R0',
            'title': '前期准备',
            'status': 'done',
            'counts': {'tasks': 1, 'done': 1},
          },
        ],
      },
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
          'before': null,
          'beforeAnchor': null,
          'beforeRef': 'task:T1',
          'beforeRequirementId': 'R0',
          'beforeState': 'done',
          'after': 'requirement:R1',
          'afterAnchor': 'requirement:R1',
          'afterRef': 'requirement:R1',
          'afterRequirementId': 'R1',
          'satisfied': true,
        },
      ],
      'waits': [],
      'deliveries': [],
    };

    test('解析 explicit 階段、step 節點、next、dependencies 與未知 kind/state 不崩潰', () {
      final snap = FlowSnapshot.fromJson(explicitStepsJson());
      expect(snap.capabilities.stagesExplicit, isTrue);
      expect(snap.capabilities.explicitDependencies, isTrue);
      expect(flowShouldCollapseEmptyStages(snap), isFalse);

      final r1 = snap.requirementById('R1')!;
      expect(r1.next, ['step:S2', 'step:S3']);
      expect(flowRequirementNextText(r1, snap), '开发 · S2 界面渲染适配（共 2 步）');
      expect(flowRequirementNextText(snap.requirementById('R2')!, snap), isNull);

      expect(flowStageCustomNames(r1.stageOf(FlowStageKey.plan), snap), ['调研']);
      expect(flowStageCellText(r1.stageOf(FlowStageKey.verify), r1, FlowStageKey.verify), '已计划');
      expect(flowStageCellText(r1.stageOf(FlowStageKey.develop), r1, FlowStageKey.develop), '部分完成');
      expect(flowStageCellText(r1.stageOf(FlowStageKey.deliver), r1, FlowStageKey.deliver), '不适用');

      // 步驟節點與未知 kind/state 皆安全解析與轉文案。
      final s2 = snap.nodeById('step:S2')!;
      expect(s2.isStep, isTrue);
      expect(s2.stepId, 'S2');
      expect(flowNodeStateLabel(s2), '已计划');

      final s4 = snap.nodeById('step:S4')!;
      expect(flowNodeStateLabel(s4), '关联未知');

      final s5 = snap.nodeById('step:S5')!;
      expect(s5.displayTitle, '交付不适用');
      expect(flowNodeStateLabel(s5), '不适用');

      final future = snap.nodeById('future:X1')!;
      expect(future.displayTitle, '未来节点');
      expect(flowNodeStateLabel(future), '未知');

      // 手機實質階段：planned 與掛有節點的 notStarted 顯示，空 notStarted 與 notApplicable 不佔收合態。
      expect(flowStageSubstantiveForMobile(r1.stageOf(FlowStageKey.verify)), isTrue);
      expect(flowStageSubstantiveForMobile(const FlowStageCell(state: 'notStarted', nodes: ['step:S2'])), isTrue);
      expect(flowStageSubstantiveForMobile(const FlowStageCell(state: 'notStarted')), isFalse);
      expect(flowStageSubstantiveForMobile(r1.stageOf(FlowStageKey.deliver)), isFalse);

      // verify 節點以 stageSource=derived 帶上的驗證名稱不應被當成階段原名。
      final verifySnap = FlowSnapshot(
        teamId: 't-v',
        revision: 1,
        asOf: 1,
        requirements: const [
          FlowRequirement(
            id: 'R1',
            title: 'V',
            nodes: [
              FlowNode(
                id: 'verify:B1:v1',
                kind: 'verify',
                name: 'Flutter 相关测试',
                stage: FlowStageKey.verify,
                stageName: 'Flutter 相关测试',
                stageSource: 'derived',
                state: 'failed',
              ),
            ],
          ),
        ],
      );
      expect(flowStageCustomNames(const FlowStageCell(state: 'failed', nodes: ['verify:B1:v1']), verifySnap), isEmpty);

      // 新狀態不計入「需要关注」。
      expect(isFlowAttention(r1), isFalse);
      expect(isFlowAttention(snap.requirementById('R2')!), isFalse);

      // explicitDependencies=true 時結構缺口不再提示「依赖未记录」。
      final gaps = flowStructuralGapNotes(snap);
      expect(gaps.any((g) => g.contains('依赖未记录')), isFalse);
      expect(gaps, contains('1 项任务未标注阶段'));
      expect(gaps, contains('2 处关联引用指向未知目标'));
    });

    test('依賴解析（本快照、跨需求、不在快照、完全未知）、條件文案與原名／步驟搜尋', () {
      final snap = FlowSnapshot.fromJson(explicitStepsJson());
      final r1Deps = dependenciesForRequirement(snap, 'R1');
      expect(r1Deps.incoming.map((d) => d.id), ['L1', 'L2', 'L3', 'L4']);
      expect(r1Deps.outgoing, isEmpty);

      final r2Deps = dependenciesForRequirement(snap, 'R2');
      expect(r2Deps.incoming, isEmpty);
      expect(r2Deps.outgoing.map((d) => d.id), ['L2']);

      final l2Before = flowDependencyEndInfo(
        snap,
        id: r1Deps.incoming[1].before,
        anchor: r1Deps.incoming[1].beforeAnchor,
        ref: r1Deps.incoming[1].beforeRef,
        requirementId: r1Deps.incoming[1].beforeRequirementId,
      );
      expect(l2Before.targetRequirementId, 'R2');
      expect(l2Before.anchorId, 'requirement:R2');
      expect(l2Before.label, 'R2 后端投影协议');
      expect(l2Before.unknown, isFalse);

      final l3Before = flowDependencyEndInfo(
        snap,
        id: r1Deps.incoming[2].before,
        anchor: r1Deps.incoming[2].beforeAnchor,
        ref: r1Deps.incoming[2].beforeRef,
        requirementId: r1Deps.incoming[2].beforeRequirementId,
      );
      expect(l3Before.unknown, isTrue);
      expect(l3Before.anchorId, isNull);
      expect(l3Before.label, '关联未知');
      expect(flowDependencyStatusLabel(r1Deps.incoming[2].satisfied), '关联未知');

      final l4Before = flowDependencyEndInfo(
        snap,
        id: r1Deps.incoming[3].before,
        anchor: r1Deps.incoming[3].beforeAnchor,
        ref: r1Deps.incoming[3].beforeRef,
        requirementId: r1Deps.incoming[3].beforeRequirementId,
      );
      expect(l4Before.outsideSnapshot, isTrue);
      expect(l4Before.anchorId, isNull);
      expect(l4Before.targetRequirementId, isNull);
      expect(l4Before.label, 'T1（不在当前快照）');
      expect(flowDependencyStatusLabel(r1Deps.incoming[3].satisfied), '已满足');

      expect(flowDependencyWhenLabel('done'), '完成');
      expect(flowDependencyWhenLabel('passed'), '审查通过');
      expect(flowDependencyWhenLabel('merged'), '合入');
      expect(flowDependencyWhenLabel('decided'), '作出决定');
      expect(flowDependencyWhenLabel('unknownFutureWhen'), '满足条件');

      // 搜尋支援原名、步驟編號與步驟名稱。
      expect(filterFlowRequirements(snap, query: '调研').map((r) => r.id), ['R1']);
      expect(filterFlowRequirements(snap, query: '安装测试').map((r) => r.id), ['R1']);
      expect(filterFlowRequirements(snap, query: 'S2').map((r) => r.id), ['R1']);
    });

    test('協議第 15 節：beforeAnchor／afterAnchor 歸屬、不自推 taskNode、null 落點、自依賴與前置已取消', () {
      final snap = FlowSnapshot.fromJson({
        'schema': 1,
        'teamId': 'team-anchors',
        'revision': 210,
        'asOf': 1797500000000,
        'capabilities': {'stages': 'explicit', 'explicitDependencies': true},
        'gaps': [
          {
            'code': 'selfDependency',
            'count': 1,
            'nodes': ['dependency:L_self'],
          },
        ],
        'requirements': [
          {
            'id': 'R1',
            'title': '依賴錨點驗證',
            'status': 'open',
            'attention': 'running',
            'rank': [3, 1, 'R1'],
            'stages': {
              'plan': {
                'state': 'done',
                'nodes': ['task:T1'],
              },
              'develop': {
                'state': 'planned',
                'nodes': ['step:S2'],
              },
              'review': {'state': 'notApplicable', 'nodes': []},
              'verify': {'state': 'notApplicable', 'nodes': []},
              'deliver': {'state': 'notApplicable', 'nodes': []},
              'other': {'state': 'none', 'nodes': []},
            },
            'nodes': [
              {
                'id': 'task:T1',
                'kind': 'task',
                'taskId': 't1',
                'taskCode': 'T1',
                'title': '寫協議',
                'requirementId': 'R1',
                'stage': 'plan',
                'stageSource': 'explicit',
                'state': 'done',
              },
              {
                'id': 'step:S1',
                'kind': 'step',
                'stepId': 'S1',
                'requirementId': 'R1',
                'stage': 'plan',
                'stageSource': 'explicit',
                'name': '設計方案',
                'state': 'done',
                'taskCode': 'T1',
                'taskNode': 'task:T1',
              },
              {
                'id': 'step:S2',
                'kind': 'step',
                'stepId': 'S2',
                'requirementId': 'R1',
                'stage': 'develop',
                'stageSource': 'explicit',
                'name': '實作前端',
                'state': 'planned',
              },
              {
                'id': 'step:S_cancel',
                'kind': 'step',
                'stepId': 'S_cancel',
                'requirementId': 'R1',
                'stage': 'develop',
                'stageSource': 'explicit',
                'name': '取消的步驟',
                'state': 'cancelled',
              },
            ],
          },
        ],
        'unowned': {
          'count': 1,
          'nodes': [
            {
              'id': 'task:T_old',
              'kind': 'task',
              'taskId': 't_old',
              'taskCode': 'T_old',
              'title': '舊需求未結束任務',
              'stage': 'other',
              'stageSource': 'notRecorded',
              'state': 'running',
            },
          ],
        },
        'dependencies': [
          // 1) 步驟 S1 接到同一欄任務 T1：before=step:S1、beforeAnchor=task:T1（畫在 T1 上，清單仍寫 S1）
          {
            'id': 'L_linked',
            'kind': 'requires',
            'when': 'done',
            'before': 'step:S1',
            'beforeAnchor': 'task:T1',
            'beforeRef': 'step:S1',
            'beforeRequirementId': 'R1',
            'beforeState': 'done',
            'after': 'step:S2',
            'afterAnchor': 'step:S2',
            'afterRef': 'step:S2',
            'afterRequirementId': 'R1',
            'satisfied': true,
          },
          // 2) 同節點自依賴（兩端 anchor 均為 task:T1）：不進 incoming/outgoing，進 sameAnchorDependenciesFor
          {
            'id': 'L_self',
            'kind': 'requires',
            'when': 'done',
            'before': 'task:T1',
            'beforeAnchor': 'task:T1',
            'beforeRef': 'task:T1',
            'beforeRequirementId': 'R1',
            'beforeState': 'done',
            'after': 'step:S1',
            'afterAnchor': 'task:T1',
            'afterRef': 'step:S1',
            'afterRequirementId': 'R1',
            'satisfied': null,
          },
          // 3) 已取消步驟作前置：beforeAnchor 為 null，beforeState 為 cancelled，不畫在節點上且標「前置已取消」
          {
            'id': 'L_cancelled',
            'kind': 'requires',
            'when': 'done',
            'before': 'step:S_cancel',
            'beforeAnchor': null,
            'beforeRef': 'step:S_cancel',
            'beforeRequirementId': 'R1',
            'beforeState': 'cancelled',
            'after': 'step:S2',
            'afterAnchor': 'step:S2',
            'afterRef': 'step:S2',
            'afterRequirementId': 'R1',
            'satisfied': false,
          },
          // 4) 已結束需求的步驟不在快照（before=null, beforeRef=step:S9），但接到的任務還在 unowned（beforeAnchor=task:T_old）
          {
            'id': 'L_unowned',
            'kind': 'requires',
            'when': 'done',
            'before': null,
            'beforeAnchor': 'task:T_old',
            'beforeRef': 'step:S9',
            'beforeRequirementId': null,
            'beforeState': 'running',
            'after': 'step:S2',
            'afterAnchor': 'step:S2',
            'afterRef': 'step:S2',
            'afterRequirementId': 'R1',
            'satisfied': false,
          },
          // 5) 兩端 anchor 皆為 null：只列在需求清單，不歸屬任何節點
          {
            'id': 'L_both_null',
            'kind': 'requires',
            'when': 'done',
            'before': null,
            'beforeAnchor': null,
            'beforeRef': 'task:T_gone',
            'beforeRequirementId': 'R0',
            'beforeState': 'done',
            'after': null,
            'afterAnchor': null,
            'afterRef': 'step:S_gone',
            'afterRequirementId': 'R1',
            'satisfied': true,
          },
        ],
      });

      // 步驟 S1 的 anchor 是 task:T1：L_linked 畫在 task:T1 上，不畫在 step:S1 上；L_self 歸入 sameAnchor 不畫箭頭。
      expect(outgoingDependenciesFor(snap, 'task:T1').map((d) => d.id), ['L_linked']);
      expect(outgoingDependenciesFor(snap, 'step:S1'), isEmpty);
      expect(incomingDependenciesFor(snap, 'task:T1'), isEmpty);
      expect(sameAnchorDependenciesFor(snap, 'task:T1').map((d) => d.id), ['L_self']);

      // 清單與提示仍保留步驟 S1 名稱，點擊目標指向 beforeAnchor（task:T1）。
      final lLinked = snap.dependencies.firstWhere((d) => d.id == 'L_linked');
      final linkedBefore = flowDependencyEndInfo(
        snap,
        id: lLinked.before,
        anchor: lLinked.beforeAnchor,
        ref: lLinked.beforeRef,
        requirementId: lLinked.beforeRequirementId,
      );
      expect(linkedBefore.label, 'S1 設計方案');
      expect(linkedBefore.anchorNodeId, 'task:T1');
      expect(linkedBefore.outsideSnapshot, isFalse);

      // 已取消步驟 beforeAnchor=null：不掛在 step:S_cancel 上、不可點，且狀態文案為「前置已取消」。
      expect(outgoingDependenciesFor(snap, 'step:S_cancel'), isEmpty);
      final lCancelled = snap.dependencies.firstWhere((d) => d.id == 'L_cancelled');
      final cancelBefore = flowDependencyEndInfo(
        snap,
        id: lCancelled.before,
        anchor: lCancelled.beforeAnchor,
        ref: lCancelled.beforeRef,
        requirementId: lCancelled.beforeRequirementId,
      );
      expect(cancelBefore.anchorNodeId, isNull);
      expect(cancelBefore.targetRequirementId, isNull);
      expect(cancelBefore.label, 'S_cancel 取消的步驟');
      expect(flowDependencyStatusLabel(lCancelled.satisfied, beforeState: lCancelled.beforeState), '前置已取消');

      // unowned 任務上的依賴：清單文字寫 S9，畫在 task:T_old 上。
      expect(outgoingDependenciesFor(snap, 'task:T_old').map((d) => d.id), ['L_unowned']);
      final lUnowned = snap.dependencies.firstWhere((d) => d.id == 'L_unowned');
      final unownedBefore = flowDependencyEndInfo(
        snap,
        id: lUnowned.before,
        anchor: lUnowned.beforeAnchor,
        ref: lUnowned.beforeRef,
        requirementId: lUnowned.beforeRequirementId,
      );
      expect(unownedBefore.label, 'S9');
      expect(unownedBefore.anchorNodeId, 'task:T_old');
      expect(unownedBefore.outsideSnapshot, isFalse);

      // 兩端 anchor 皆 null：僅列在需求清單中。
      expect(dependenciesForRequirement(snap, 'R1').incoming.map((d) => d.id), contains('L_both_null'));

      // selfDependency 缺口文案與等自身工作狀態文案（含同節點與兩端不同節點）。
      expect(flowStructuralGapNotes(snap), contains('1 条依赖等待自身工作'));
      expect(flowDependencyStatusLabel(null, selfDependency: true), '不计入');

      // 兩端不在同一個節點的 selfDependency（例如需求等自己底下的任務，由 gaps.selfDependency 標記）
      // 應歸入 selfDependency，不寫成「关联未知」，也不進 incoming／outgoing。
      final crossSelfSnap = FlowSnapshot.fromJson({
        'schema': 1,
        'teamId': 'team-cross-self',
        'revision': 2,
        'asOf': 1797500000000,
        'capabilities': {'stages': 'explicit', 'explicitDependencies': true},
        'gaps': [
          {
            'code': 'selfDependency',
            'count': 1,
            'nodes': ['dependency:L_req_self'],
          },
        ],
        'requirements': [
          {
            'id': 'R1',
            'title': '跨點自依賴',
            'status': 'open',
            'attention': 'running',
            'rank': [3, 1, 'R1'],
            'stages': {
              'develop': {
                'state': 'running',
                'nodes': ['task:T1'],
              },
            },
            'nodes': [
              {
                'id': 'task:T1',
                'kind': 'task',
                'taskId': 't1',
                'taskCode': 'T1',
                'title': '實作核心',
                'requirementId': 'R1',
                'stage': 'develop',
                'stageSource': 'explicit',
                'state': 'running',
              },
            ],
          },
        ],
        'dependencies': [
          {
            'id': 'L_req_self',
            'kind': 'requires',
            'when': 'done',
            'before': 'requirement:R1',
            'beforeAnchor': 'requirement:R1',
            'beforeRef': 'requirement:R1',
            'beforeRequirementId': 'R1',
            'beforeState': 'open',
            'after': 'task:T1',
            'afterAnchor': 'task:T1',
            'afterRef': 'task:T1',
            'afterRequirementId': 'R1',
            'satisfied': null,
          },
        ],
      });
      final crossSelfDep = crossSelfSnap.dependencies.single;
      expect(crossSelfDep.isSameAnchor, isFalse);
      expect(isFlowSelfDependency(crossSelfSnap, crossSelfDep), isTrue);
      expect(sameAnchorDependenciesFor(crossSelfSnap, 'task:T1').map((d) => d.id), ['L_req_self']);
      expect(incomingDependenciesFor(crossSelfSnap, 'task:T1'), isEmpty);
      expect(
        flowDependencyStatusLabel(
          crossSelfDep.satisfied,
          beforeState: crossSelfDep.beforeState,
          selfDependency: isFlowSelfDependency(crossSelfSnap, crossSelfDep),
        ),
        '不计入',
      );
    });

    test('S1：審查與交付欄只有統籌記錄項目（無 review／merge 節點）時寫「已完成」「部分完成」', () {
      final reqOnlySteps = FlowRequirement.fromJson({
        'id': 'R1',
        'title': '純步驟審查與交付',
        'stages': {
          'review': {
            'state': 'done',
            'nodes': ['step:S1'],
          },
          'deliver': {
            'state': 'done',
            'nodes': ['step:S2'],
          },
        },
        'nodes': [
          {'id': 'step:S1', 'kind': 'step', 'stepId': 'S1', 'stage': 'review', 'name': '人工覆核', 'state': 'done'},
          {'id': 'step:S2', 'kind': 'step', 'stepId': 'S2', 'stage': 'deliver', 'name': '通知上架', 'state': 'done'},
        ],
      });
      expect(flowStageCellText(reqOnlySteps.stageOf(FlowStageKey.review), reqOnlySteps, FlowStageKey.review), '已完成');
      expect(flowStageCellText(reqOnlySteps.stageOf(FlowStageKey.deliver), reqOnlySteps, FlowStageKey.deliver), '已完成');
      expect(
        flowStageCellText(const FlowStageCell(state: 'partial', nodes: ['step:S1']), reqOnlySteps, FlowStageKey.review),
        '部分完成',
      );
      expect(
        flowStageCellText(
          const FlowStageCell(state: 'partial', nodes: ['step:S2']),
          reqOnlySteps,
          FlowStageKey.deliver,
        ),
        '部分完成',
      );

      final reqWithRecords = FlowRequirement.fromJson({
        'id': 'R2',
        'title': '含審查與合入節點',
        'stages': {
          'review': {
            'state': 'done',
            'nodes': ['review:rv1'],
          },
          'deliver': {
            'state': 'done',
            'nodes': ['merge:B1'],
          },
        },
        'nodes': [
          {'id': 'review:rv1', 'kind': 'review', 'stage': 'review', 'state': 'done'},
          {'id': 'merge:B1', 'kind': 'merge', 'stage': 'deliver', 'state': 'done'},
        ],
      });
      expect(
        flowStageCellText(reqWithRecords.stageOf(FlowStageKey.review), reqWithRecords, FlowStageKey.review),
        '全部通过',
      );
      expect(
        flowStageCellText(reqWithRecords.stageOf(FlowStageKey.deliver), reqWithRecords, FlowStageKey.deliver),
        '已合入',
      );
      expect(
        flowStageCellText(
          const FlowStageCell(state: 'partial', nodes: ['review:rv1']),
          reqWithRecords,
          FlowStageKey.review,
        ),
        '部分通过',
      );
      expect(
        flowStageCellText(
          const FlowStageCell(state: 'partial', nodes: ['merge:B1']),
          reqWithRecords,
          FlowStageKey.deliver,
        ),
        '部分合入',
      );
    });

    test('真接口樣例 steps.json：明確階段、原名、步驟、下一步、L10 落點在 T48、跨需求 L7 與未知 L9', () {
      final snap = FlowSnapshot.fromJson(_loadFixture('steps.json'));
      expect(snap.capabilities.stagesExplicit, isTrue);
      expect(snap.capabilities.explicitDependencies, isTrue);
      expect(flowShouldCollapseEmptyStages(snap), isFalse);
      expect(snap.requirements.map((r) => r.id).toList(), ['R4', 'R1', 'R2', 'R3']);

      // 明確原名只取 explicit 且未取消的任務（移植、复现），排除 verify 衍生名稱與已取消任務 T54 的「上传」。
      final r1 = snap.requirementById('R1')!;
      final r2 = snap.requirementById('R2')!;
      final r3 = snap.requirementById('R3')!;
      final r4 = snap.requirementById('R4')!;
      expect(flowStageCustomNames(r1.stageOf(FlowStageKey.develop), snap), ['移植']);
      expect(flowStageCustomNames(r2.stageOf(FlowStageKey.deliver), snap), isEmpty);
      expect(flowStageCustomNames(r3.stageOf(FlowStageKey.plan), snap), ['复现']);
      expect(flowStageCustomNames(r4.stageOf(FlowStageKey.verify), snap), isEmpty);

      // 下一步：四個需求皆有記錄，多步寫「（共 N 步）」。
      expect(flowRequirementNextText(r1, snap), '整合验证 · S2 安装测试（共 2 步）');
      expect(flowRequirementNextText(r2, snap), '交付 · S5 上传签名包');
      expect(flowRequirementNextText(r3, snap), '整合验证 · S9 弱网回归');
      expect(flowRequirementNextText(r4, snap), '交付 · S11 合入 main 并写发布说明');

      // L10：前置為 step:S8（接到同欄 task:T48），beforeAnchor 為 task:T48，落點在 T48 不在 S8，清單仍寫 S8。
      expect(outgoingDependenciesFor(snap, 'task:T48').map((d) => d.id), ['L10']);
      expect(outgoingDependenciesFor(snap, 'step:S8'), isEmpty);
      expect(incomingDependenciesFor(snap, 'step:S9').map((d) => d.id), ['L10']);
      final l10 = snap.dependencies.firstWhere((d) => d.id == 'L10');
      final l10Before = flowDependencyEndInfo(
        snap,
        id: l10.before,
        anchor: l10.beforeAnchor,
        ref: l10.beforeRef,
        requirementId: l10.beforeRequirementId,
      );
      expect(l10Before.label, 'S8 复审断线恢复');
      expect(l10Before.anchorNodeId, 'task:T48');
      expect(l10Before.outsideSnapshot, isFalse);

      // L7 跨需求依賴（R2 merged -> R3）、L2 不適用滿足、L9 未知引用。
      final r3Deps = dependenciesForRequirement(snap, 'R3');
      expect(r3Deps.incoming.map((d) => d.id), containsAll(['L1', 'L6', 'L7', 'L10']));
      final r2Deps = dependenciesForRequirement(snap, 'R2');
      expect(r2Deps.incoming.map((d) => d.id), ['L2']);
      expect(r2Deps.outgoing.map((d) => d.id), ['L7']);
      expect(snap.dependencies.firstWhere((d) => d.id == 'L2').satisfied, isTrue);

      final l9 = snap.dependencies.firstWhere((d) => d.id == 'L9');
      expect(l9.satisfied, isNull);
      final l9Before = flowDependencyEndInfo(
        snap,
        id: l9.before,
        anchor: l9.beforeAnchor,
        ref: l9.beforeRef,
        requirementId: l9.beforeRequirementId,
      );
      expect(l9Before.unknown, isTrue);
      expect(l9Before.label, '关联未知');

      // 結構缺口：無「依赖未记录」，保留未歸屬／未標階段／未知引用。
      final gaps = flowStructuralGapNotes(snap);
      expect(gaps.any((g) => g.contains('依赖未记录')), isFalse);
      expect(gaps, contains('2 项任务未标注阶段'));
      expect(gaps, contains('1 处关联引用指向未知目标'));

      // 搜尋支援原名（移植／复现）與步驟名稱（弱网回归）。
      expect(filterFlowRequirements(snap, query: '移植').map((r) => r.id), ['R1']);
      expect(filterFlowRequirements(snap, query: '复现').map((r) => r.id), ['R3']);
      expect(filterFlowRequirements(snap, query: '弱网回归').map((r) => r.id), ['R3']);
    });
  });

  group('共同等待與直接選擇（協議第 4、11、15、17 節）', () {
    Map<String, dynamic> sharedWaitSnapshotJson({
      String decisions = 'sharedWait',
      bool resolved = false,
      bool cancelled = false,
    }) => {
      'schema': 1,
      'teamId': 'team-waits',
      'revision': resolved || cancelled ? 2 : 1,
      'lastSeq': 50,
      'asOf': 1797472800000,
      'digest': 'sha256:waits',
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
          'items': resolved || cancelled ? 0 : 1,
          'targets': resolved || cancelled ? 0 : 2,
          'unknownTargets': 0,
        },
        'failures': 0,
        'attentionRequirements': resolved || cancelled ? 0 : 2,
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
          'attention': resolved || cancelled ? 'undispatched' : 'userPending',
          'rank': [resolved || cancelled ? 5 : 0, 1, 'R1'],
          'stages': {
            'verify': {
              'state': resolved || cancelled ? 'planned' : 'waiting',
              'nodes': ['step:S3', 'step:S4'],
            },
          },
          'next': ['step:S3', 'step:S4'],
          'nodes': [
            {
              'id': 'step:S3',
              'kind': 'step',
              'stepId': 'S3',
              'name': '安装测试',
              'requirementId': 'R1',
              'stage': 'verify',
              'stageSource': 'explicit',
              'state': resolved || cancelled ? 'planned' : 'waiting',
              'stateReason': resolved || cancelled ? null : 'sharedWait',
              if (!resolved && !cancelled) 'waitIds': ['wait:D17'],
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
          'waitIds': resolved || cancelled ? [] : ['wait:D17'],
        },
        {
          'id': 'R2',
          'title': '私有版发布',
          'status': 'open',
          'attention': resolved || cancelled ? 'undispatched' : 'userPending',
          'rank': [resolved || cancelled ? 5 : 0, 2, 'R2'],
          'stages': {
            'deliver': {
              'state': resolved || cancelled ? 'planned' : 'waiting',
              'nodes': ['step:S7'],
            },
          },
          'next': ['step:S7'],
          'nodes': [
            {
              'id': 'step:S7',
              'kind': 'step',
              'stepId': 'S7',
              'name': '构建安装包',
              'requirementId': 'R2',
              'stage': 'deliver',
              'stageSource': 'explicit',
              'state': resolved || cancelled ? 'planned' : 'waiting',
              'stateReason': resolved || cancelled ? null : 'sharedWait',
              if (!resolved && !cancelled) 'waitIds': ['wait:D17'],
            },
          ],
          'waitIds': resolved || cancelled ? [] : ['wait:D17'],
        },
      ],
      'ended': {'count': 0, 'limit': 20, 'requirements': []},
      'unowned': {'count': 0, 'nodes': []},
      'dependencies': [
        {
          'id': 'L1',
          'kind': 'requires',
          'when': 'decided',
          'before': resolved || cancelled ? null : 'wait:D17',
          'beforeAnchor': resolved || cancelled ? null : 'wait:D17',
          'beforeRef': 'wait:D17',
          'beforeRequirementId': null,
          'beforeState': resolved ? 'resolved' : (cancelled ? 'cancelled' : 'open'),
          'after': 'step:S3',
          'afterAnchor': 'step:S3',
          'afterRef': 'step:S3',
          'afterRequirementId': 'R1',
          'satisfied': resolved ? true : false,
        },
        {
          'id': 'L8',
          'kind': 'requires',
          'when': 'done',
          'before': 'step:S3',
          'beforeAnchor': 'step:S3',
          'beforeRef': 'step:S3',
          'beforeRequirementId': 'R1',
          'beforeState': resolved || cancelled ? 'planned' : 'waiting',
          'after': 'step:S4',
          'afterAnchor': 'step:S4',
          'afterRef': 'step:S4',
          'afterRequirementId': 'R1',
          'satisfied': false,
        },
      ],
      'waits': [
        if (!resolved && !cancelled)
          {
            'id': 'wait:D17',
            'waitId': 'D17',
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
              {'requirementId': 'R1', 'nodeId': 'step:S3', 'impact': 'direct'},
              {'requirementId': 'R2', 'nodeId': 'step:S7', 'impact': 'direct'},
              {
                'requirementId': 'R1',
                'nodeId': 'step:S4',
                'impact': 'potential',
                'via': ['L8'],
              },
              {'requirementId': null, 'nodeId': null, 'impact': 'direct', 'targetRef': 'task:T99'},
            ],
            'targetsKnown': true,
            'related': [],
            'action': {'kind': 'resolveWait', 'path': '/teams/team-waits/waits/D17/resolve', 'revision': 1},
            'state': 'open',
            'revision': 1,
          },
      ],
      'deliveries': [],
    };

    test('解析共同等待新欄位、區分直接與間接影響，且不計間接影響入待決定數', () {
      final snap = FlowSnapshot.fromJson(sharedWaitSnapshotJson());
      expect(snap.capabilities.sharedWaits, isTrue);
      expect(snap.capabilities.canResolveSharedWait, isTrue);

      final w = snap.waitById('wait:D17')!;
      expect(w.isShared, isTrue);
      expect(w.waitId, 'D17');
      expect(w.shortId, 'D17');
      expect(w.detail, '选择只影响测试范围，不会直接发布。');
      expect(w.revision, 1);
      expect(w.effectiveRevision, 1);
      expect(w.displayLabel, '共同等待 D17');
      expect(w.options.map((o) => o.id), ['o1', 'o2']);
      expect(w.action?.isResolveWait, isTrue);
      expect(w.action?.path, '/teams/team-waits/waits/D17/resolve');
      expect(w.directTargets.length, 3);
      expect(w.potentialTargets.length, 1);
      expect(w.potentialTargets.single.via, ['L8']);
      expect(w.directTargetKeys, ['step:S3', 'step:S7', 'task:T99']);
      expect(w.hasUnknownImpact, isFalse);

      // 步驟因共同等待進入 waiting/sharedWait：文案寫「等待决定」，且屬琥珀色等你決定態。
      final s3 = snap.nodeById('step:S3')!;
      expect(s3.waitIds, ['wait:D17']);
      expect(flowNodeStateLabel(s3), '等待决定');
      expect(flowNodeWaitingOnUser(s3), isTrue);
      expect(flowStageCellWaitingOnUser(snap.requirementById('R1')!.stageOf(FlowStageKey.verify), snap), isTrue);

      // 目標標籤解析：直接節點、跨快照 targetRef、間接影響 via。
      final directNodeInfo = flowWaitTargetInfo(snap, w.directTargets.first);
      expect(directNodeInfo.label, 'R1 · S3 安装测试');
      expect(directNodeInfo.shortLabel, 'R1 · S3');
      expect(directNodeInfo.nodeId, 'step:S3');
      expect(directNodeInfo.outsideSnapshot, isFalse);

      final outsideInfo = flowWaitTargetInfo(snap, w.directTargets.last);
      expect(outsideInfo.label, 'T99（不在当前快照）');
      expect(outsideInfo.outsideSnapshot, isTrue);

      final potentialInfo = flowWaitTargetInfo(snap, w.potentialTargets.single);
      expect(potentialInfo.label, 'R1 · S4 签名验证');
      expect(potentialInfo.via, ['L8']);

      // 退回計算統計時：僅計 directTargetKeys，不計 potential。
      final noSummaryJson = {...sharedWaitSnapshotJson()}..remove('summary');
      final noSummaryStats = computeFlowStats(FlowSnapshot.fromJson(noSummaryJson));
      expect(noSummaryStats.userPendingItems, 1);
      expect(noSummaryStats.userPendingTargets, 3);
      expect(noSummaryStats.userPendingUnknownTargets, 0);
    });

    test('flowWaitCanResolveOnPage 嚴格區分 sharedWait 與 locate，非共同等待一律不可頁內提交', () {
      final sharedSnap = FlowSnapshot.fromJson(sharedWaitSnapshotJson(decisions: 'sharedWait'));
      expect(flowWaitCanResolveOnPage(sharedSnap, sharedSnap.waitById('wait:D17')!), isTrue);

      final locateSnap = FlowSnapshot.fromJson(sharedWaitSnapshotJson(decisions: 'locate'));
      expect(flowWaitCanResolveOnPage(locateSnap, locateSnap.waitById('wait:D17')!), isFalse);

      const qWait = FlowWait(
        id: 'approval:q-1',
        kind: 'question',
        userPending: true,
        options: [FlowWaitOption(id: 'o1', label: 'A')],
        action: FlowWaitAction(kind: 'resolveWait', path: '/teams/t/waits/q-1/resolve', revision: 1),
        revision: 1,
      );
      expect(flowWaitCanResolveOnPage(sharedSnap, qWait), isFalse);
    });

    test('依賴 wait:D17 在開啟／已處理／已取消與缺引用時的解析結果', () {
      final openSnap = FlowSnapshot.fromJson(sharedWaitSnapshotJson());
      final l1Open = openSnap.dependencies.firstWhere((d) => d.id == 'L1');
      final openEnd = flowDependencyEndInfo(
        openSnap,
        id: l1Open.before,
        anchor: l1Open.beforeAnchor,
        ref: l1Open.beforeRef,
        requirementId: l1Open.beforeRequirementId,
        state: l1Open.beforeState,
      );
      expect(openEnd.label, 'D17');
      expect(openEnd.anchorWaitId, 'wait:D17');
      expect(openEnd.outsideSnapshot, isFalse);
      expect(openEnd.unknown, isFalse);
      expect(flowDependencyStatusLabel(l1Open.satisfied, beforeState: l1Open.beforeState), '未满足');

      final resolvedSnap = FlowSnapshot.fromJson(sharedWaitSnapshotJson(resolved: true));
      final l1Resolved = resolvedSnap.dependencies.firstWhere((d) => d.id == 'L1');
      final resolvedEnd = flowDependencyEndInfo(
        resolvedSnap,
        id: l1Resolved.before,
        anchor: l1Resolved.beforeAnchor,
        ref: l1Resolved.beforeRef,
        requirementId: l1Resolved.beforeRequirementId,
        state: l1Resolved.beforeState,
      );
      expect(resolvedEnd.label, 'D17');
      expect(resolvedEnd.anchorWaitId, isNull);
      expect(resolvedEnd.outsideSnapshot, isTrue);
      expect(flowDependencyStatusLabel(l1Resolved.satisfied, beforeState: l1Resolved.beforeState), '已满足');

      final cancelledSnap = FlowSnapshot.fromJson(sharedWaitSnapshotJson(cancelled: true));
      final l1Cancelled = cancelledSnap.dependencies.firstWhere((d) => d.id == 'L1');
      final cancelledEnd = flowDependencyEndInfo(
        cancelledSnap,
        id: l1Cancelled.before,
        anchor: l1Cancelled.beforeAnchor,
        ref: l1Cancelled.beforeRef,
        requirementId: l1Cancelled.beforeRequirementId,
        state: l1Cancelled.beforeState,
      );
      expect(cancelledEnd.label, 'D17');
      expect(cancelledEnd.anchorWaitId, isNull);
      expect(flowDependencyStatusLabel(l1Cancelled.satisfied, beforeState: l1Cancelled.beforeState), '前置已取消');
    });

    test('共同等待不誤扣統籌會話自身的其他待處理項目', () {
      final snap = FlowSnapshot.fromJson(sharedWaitSnapshotJson());
      final stats = computeFlowStats(snap);
      final other = flowOtherPendingCount(
        snapshot: snap,
        stats: stats,
        teamPendingItems: const [
          TeamPendingItem(
            id: 'lead-term-wait',
            kind: TeamPendingKind.terminalWaiting,
            memberName: '统筹',
            summary: '等待回应',
            tone: TeamPendingTone.waiting,
            sessionId: 'sess-lead',
          ),
        ],
      );
      expect(other, 1);
    });
  });

  group('審查對象與受阻原因分類（協議第 4、6、18、19 節）', () {
    Map<String, dynamic> reviewAndBlockedJson({bool reviewTargets = true, bool blockedReasons = true}) => {
      'schema': 1,
      'teamId': 'team-m9-m12',
      'revision': 30,
      'lastSeq': 30,
      'asOf': 1797480000000,
      'digest': 'sha256:m9m12',
      'complete': true,
      'gaps': [
        if (reviewTargets)
          {
            'code': 'unknownReference',
            'count': 1,
            'refs': [
              {'node': 'task:T51', 'field': 'reviewOf'},
            ],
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
        if (blockedReasons) 'blocked': {'explicit': 5, 'unclassified': 1, 'waitingUser': 1},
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
          'title': '核心重構與審查',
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
              'title': '實作重連邏輯',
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
              'title': '複審重連邏輯',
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
              'title': '審查歷史任務',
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
              'title': '審查未知目標',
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
          'title': '外部條件與資源受阻',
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
              'title': '部署設定',
              'requirementId': 'R2',
              'stage': 'develop',
              'stageSource': 'explicit',
              'state': 'blocked',
              'waitIds': ['blocked:T61', 'blocked:T62', 'blocked:T63', 'blocked:T64', 'blocked:T65'],
            },
          ],
          'waitIds': ['blocked:T61', 'blocked:T62', 'blocked:T63', 'blocked:T64', 'blocked:T65'],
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
          'reason': '需要用户确认签名密码',
          'since': 1797479000000,
          'userPending': blockedReasons,
          'targets': [
            {'requirementId': 'R1', 'nodeId': 'task:T47', 'impact': 'direct'},
          ],
          'targetsKnown': true,
          'action': {'kind': 'locate', 'sessionId': 'm2', 'seq': 11},
          'state': 'open',
        },
        {
          'id': 'blocked:T61',
          'kind': 'blocked',
          'waitingOn': 'leader',
          'reason': '等统筹拍板范围',
          'since': 1797479100000,
          'userPending': false,
          'targets': [
            {'requirementId': 'R2', 'nodeId': 'task:T60', 'impact': 'direct'},
          ],
          'targetsKnown': true,
          'state': 'open',
        },
        {
          'id': 'blocked:T62',
          'kind': 'blocked',
          'waitingOn': 'member',
          'reason': '等后端补接口',
          'since': 1797479200000,
          'userPending': false,
          'targets': [
            {'requirementId': 'R2', 'nodeId': 'task:T60', 'impact': 'direct'},
          ],
          'targetsKnown': true,
          'state': 'open',
        },
        {
          'id': 'blocked:T63',
          'kind': 'blocked',
          'waitingOn': 'external',
          'reason': '等证书签发',
          'since': 1797479300000,
          'userPending': false,
          'targets': [
            {'requirementId': 'R2', 'nodeId': 'task:T60', 'impact': 'direct'},
          ],
          'targetsKnown': true,
          'state': 'open',
        },
        {
          'id': 'blocked:T64',
          'kind': 'blocked',
          'waitingOn': 'resource',
          'reason': '编译机磁盘不足',
          'since': 1797479400000,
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
          'reason': '旧版未分类受阻',
          'since': 1797479500000,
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

    test('reviewTargets 旗標控制審查對象解析：recorded 可定位、outsideSnapshot 僅寫編號、unknown 寫关联未知', () {
      final snap = FlowSnapshot.fromJson(reviewAndBlockedJson(reviewTargets: true));
      expect(snap.capabilities.reviewTargets, isTrue);

      final t48 = snap.nodeById('task:T48')!;
      final info48 = flowReviewTargetInfo(snap, t48)!;
      expect(info48.label, '审查 T47');
      expect(info48.targetNodeId, 'task:T47');
      expect(info48.outsideSnapshot, isFalse);
      expect(info48.unknown, isFalse);

      final t50 = snap.nodeById('task:T50')!;
      final info50 = flowReviewTargetInfo(snap, t50)!;
      expect(info50.label, '审查 T12');
      expect(info50.targetNodeId, isNull);
      expect(info50.outsideSnapshot, isTrue);

      final t51 = snap.nodeById('task:T51')!;
      final info51 = flowReviewTargetInfo(snap, t51)!;
      expect(info51.label, '审查：关联未知');
      expect(info51.targetNodeId, isNull);
      expect(info51.unknown, isTrue);

      final reviewActors = flowStageActors(snap.requirementById('R1')!.stageOf(FlowStageKey.review), snap);
      expect(reviewActors.map((a) => a.reviewTargetLabel), ['审查 T12', '审查 T47']);

      // 搜尋被審編號也能命中對應需求。
      expect(filterFlowRequirements(snap, query: 'T12').map((r) => r.id), ['R1']);

      // 旗標省略時不顯示審查對象。
      final offSnap = FlowSnapshot.fromJson(reviewAndBlockedJson(reviewTargets: false));
      expect(offSnap.capabilities.reviewTargets, isFalse);
      expect(flowReviewTargetInfo(offSnap, offSnap.nodeById('task:T48')!), isNull);
      expect(
        flowStageActors(
          offSnap.requirementById('R1')!.stageOf(FlowStageKey.review),
          offSnap,
        ).every((a) => a.reviewTargetLabel == null),
        isTrue,
      );
    });

    test('blockedReasons 旗標與 waitingOn 六種文案、summary.blocked 與 userPending 分流', () {
      expect(flowBlockedWaitingOnLabel('user'), '等待用户');
      expect(flowBlockedWaitingOnLabel('leader'), '等待统筹');
      expect(flowBlockedWaitingOnLabel('member'), '等待其他成员');
      expect(flowBlockedWaitingOnLabel('external'), '等待外部条件');
      expect(flowBlockedWaitingOnLabel('resource'), '等待资源');
      expect(flowBlockedWaitingOnLabel(null), '原因未分类');

      final snap = FlowSnapshot.fromJson(reviewAndBlockedJson(blockedReasons: true));
      expect(snap.capabilities.blockedReasons, isTrue);
      final stats = computeFlowStats(snap);
      expect(stats.blocked?.explicit, 5);
      expect(stats.blocked?.unclassified, 1);
      expect(stats.blocked?.waitingUser, 1);

      // 只有 waitingOn == user 計入 sortedUserPendingWaits。
      final pending = sortedUserPendingWaits(snap);
      expect(pending.map((w) => w.id), ['blocked:T47']);
      expect(pending.single.displayLabelAt(blockedReasons: true), '受阻 · 等待用户');
      expect(snap.waitById('blocked:T61')!.displayLabelAt(blockedReasons: true), '受阻 · 等待统筹');
      expect(snap.waitById('blocked:T62')!.displayLabelAt(blockedReasons: true), '受阻 · 等待其他成员');
      expect(snap.waitById('blocked:T63')!.displayLabelAt(blockedReasons: true), '受阻 · 等待外部条件');
      expect(snap.waitById('blocked:T64')!.displayLabelAt(blockedReasons: true), '受阻 · 等待资源');
      expect(snap.waitById('blocked:T65')!.displayLabelAt(blockedReasons: true), '受阻 · 原因未分类');

      // 無 summary 時退回計算口徑一致。
      final noSummary = {...reviewAndBlockedJson(blockedReasons: true)}..remove('summary');
      final fallbackStats = computeFlowStats(FlowSnapshot.fromJson(noSummary));
      expect(fallbackStats.blocked?.explicit, 5);
      expect(fallbackStats.blocked?.unclassified, 1);
      expect(fallbackStats.blocked?.waitingUser, 1);

      // 旗標省略時維持既有「任务受阻」且不輸出 blocked 統計。
      final offSnap = FlowSnapshot.fromJson(reviewAndBlockedJson(blockedReasons: false));
      expect(offSnap.capabilities.blockedReasons, isFalse);
      expect(computeFlowStats(offSnap).blocked, isNull);
      expect(offSnap.waitById('blocked:T47')!.displayLabelAt(blockedReasons: false), '任务受阻');
    });
  });

  group('驗證輪次與交付記錄', () {
    Map<String, dynamic> verifyAndDeliveryJson({bool batchRound = true, bool deliveryRecords = true}) => {
      'schema': 1,
      'teamId': 'team-vd',
      'revision': 55,
      'lastSeq': 55,
      'asOf': 1797500000000,
      'digest': 'sha256:vd-$batchRound-$deliveryRecords',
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
            'verify': {'state': 'notStarted', 'nodes': []},
            'deliver': {'state': 'notStarted', 'nodes': []},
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
            'verify': {'state': 'expired', 'nodes': []},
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

    test('verifyMatch=batchRound 只計本輪通過與失敗、保留歷史且不讓 verify.round 誤當返工', () {
      final snap = FlowSnapshot.fromJson(verifyAndDeliveryJson(batchRound: true, deliveryRecords: false));
      expect(snap.capabilities.verifyBatchRound, isTrue);

      final r12 = snap.requirementById('R12')!;
      final meta12 = flowVerifyCellMeta(r12, snap)!;
      expect(meta12.round, 2);
      expect(meta12.passed, 2);
      expect(meta12.total, 2);
      expect(meta12.failed, 0);
      expect(meta12.historyCount, 2);
      expect(meta12.subLabel, '第 2 轮 · 2/2 · 历史 2');
      expect(meta12.semanticLabel, '第 2 轮 · 本轮 2/2 通过 · 另有 2 条历史验证');

      final history12 = flowRequirementVerifyHistory(r12);
      expect(history12.length, 2);
      expect(history12.first.batchId, 'B7');
      expect(history12.first.item.jobId, 'job-1');
      expect(history12.first.item.round, 1);
      expect(history12.first.item.status, 'failed');

      // 驗證節點的 round 是整合輪次，flowReworkSummary 必須回傳 null，不能誤報「第 2 轮，返工 1 次」。
      final verifyNode = snap.nodeById('verify:B7:job-2')!;
      expect(verifyNode.round, 2);
      expect(verifyNode.match, 'batchRound');
      expect(flowReworkSummary(verifyNode), isNull);

      final groups12 = groupRequirementNodesByBatch(r12);
      expect(groups12.single.label, contains('第 2 轮验证 2/2'));
      expect(groups12.single.label, contains('历史验证 2 条'));

      // R13：整合中但本輪尚無驗證（上一輪通過只留在 history，不算本輪）。
      final r13 = snap.requirementById('R13')!;
      final meta13 = flowVerifyCellMeta(r13, snap)!;
      expect(meta13.round, 2);
      expect(meta13.passed, 0);
      expect(meta13.total, 0);
      expect(meta13.historyCount, 1);
      expect(meta13.integratingWithoutVerify, isTrue);
      expect(flowStageCellText(r13.stageOf(FlowStageKey.verify), r13, FlowStageKey.verify), '尚未启动');
      expect(flowRequirementSummaryLine(r13, snap), contains('本轮整合验证尚未启动'));
      expect(groupRequirementNodesByBatch(r13).single.label, contains('第 2 轮验证尚未启动'));

      // R14：記錄已清除寫「记录已清除」，不寫未驗證。
      final r14 = snap.requirementById('R14')!;
      expect(flowStageCellText(r14.stageOf(FlowStageKey.verify), r14, FlowStageKey.verify), '记录已清除');
      expect(groupRequirementNodesByBatch(r14).single.label, contains('第 3 轮验证记录已清除'));

      // 狀態標籤檢查。
      expect(flowVerifyStatusLabel('passed'), '已通过');
      expect(flowVerifyStatusLabel('failed'), '失败');
      expect(flowVerifyStatusLabel('interrupted'), '已中断');
      expect(flowVerifyStatusLabel('running'), '运行中');
      expect(flowVerifyStatusLabel('queued'), '排队中');
      expect(flowVerifyStatusLabel('other'), '未知');

      // 非 batchRound 模式時 flowVerifyCellMeta 回傳 null。
      final legacy = FlowSnapshot.fromJson(verifyAndDeliveryJson(batchRound: false, deliveryRecords: false));
      expect(legacy.capabilities.verifyBatchRound, isFalse);
      expect(flowVerifyCellMeta(legacy.requirementById('R12')!, legacy), isNull);
    });

    test('deliveryRecords=true 解析 deliveries 與開放／已結束需求四項里程碑，搜尋命中交付編號與引用', () {
      final snap = FlowSnapshot.fromJson(verifyAndDeliveryJson(batchRound: false, deliveryRecords: true));
      expect(snap.capabilities.deliveryRecords, isTrue);
      expect(snap.deliveries.length, 1);
      final dl2 = snap.deliveryById('DL2')!;
      expect(dl2.requirementId, 'R12');
      expect(dl2.batchId, 'B7');
      expect(dl2.kind, 'released');
      expect(dl2.ref, 'v0.42.0');
      expect(dl2.note, '公开仓库发布');
      expect(dl2.createdBy, 'sess-lead');

      final m12 = snap.requirementById('R12')!.milestones!;
      expect(flowMilestoneTasksText(m12.tasks), '已完成（3/3）');
      expect(flowMilestoneMergedText(m12.merged), '已合入（B7）');
      expect(flowMilestoneClosedText(m12.closed), '尚未关闭');
      expect(flowMilestoneDeliveredText(m12.delivered), '已记录交付（1 条）');
      expect(flowDeliveriesForMilestones(snap, 'R12', m12).map((d) => d.id), ['DL2']);

      final m13 = snap.requirementById('R13')!.milestones!;
      expect(flowMilestoneMergedText(m13.merged), '已合入（B8）');
      expect(flowMilestoneDeliveredText(m13.delivered), '未记录交付');

      final ended9 = snap.ended.requirements.single;
      expect(ended9.milestones, isNotNull);
      expect(flowMilestoneClosedText(ended9.milestones!.closed), '已关闭');
      expect(flowMilestoneDeliveredText(ended9.milestones!.delivered), '未记录交付');

      // 其他狀態文案覆蓋。
      expect(flowDeliveryKindLabel('released'), '发布');
      expect(flowDeliveryKindLabel('deployed'), '部署');
      expect(flowDeliveryKindLabel('accepted'), '验收');
      expect(flowMilestoneTasksText(const FlowMilestoneTasks(state: 'open', done: 1, total: 3)), '进行中（1/3）');
      expect(flowMilestoneTasksText(const FlowMilestoneTasks(state: 'none')), '无任务');
      expect(flowMilestoneMergedText(const FlowMilestoneMerged(state: 'partial', batches: ['B1'])), '部分合入（B1）');
      expect(flowMilestoneMergedText(const FlowMilestoneMerged(state: 'notStarted')), '尚未合入');
      expect(flowMilestoneMergedText(const FlowMilestoneMerged(state: 'notRecorded')), '未记录');
      expect(flowMilestoneMergedText(const FlowMilestoneMerged(state: 'none')), '无批次');
      expect(flowMilestoneClosedText(const FlowMilestoneClosed(state: 'cancelled')), '已取消');
      expect(flowMilestoneDeliveredText(const FlowMilestoneDelivered(state: 'notApplicable')), '不适用');
      expect(flowMilestoneDeliveredText(const FlowMilestoneDelivered(state: 'notStarted')), '尚未交付');

      // 搜尋可命中交付編號、引用與備註。
      expect(filterFlowRequirements(snap, query: 'DL2').map((r) => r.id), ['R12']);
      expect(filterFlowRequirements(snap, query: 'v0.42.0').map((r) => r.id), ['R12']);
      expect(filterFlowRequirements(snap, query: '公开仓库').map((r) => r.id), ['R12']);

      // deliveryRecords 關閉時 milestones 為 null。
      final off = FlowSnapshot.fromJson(verifyAndDeliveryJson(batchRound: false, deliveryRecords: false));
      expect(off.capabilities.deliveryRecords, isFalse);
      expect(off.requirementById('R12')!.milestones, isNull);
      expect(off.ended.requirements.single.milestones, isNull);
    });
  });

  group('流程頁收尾與執行中成員快覽條', () {
    test('flowActiveMembers 只列執行中與排隊成員、執行中在前，並支援 memberId 篩選需求', () {
      final snap = FlowSnapshot.fromJson({
        'schema': 1,
        'teamId': 'team-active-members',
        'revision': 1,
        'lastSeq': 1,
        'asOf': 1797500000000,
        'digest': 'sha256:active',
        'complete': true,
        'members': [
          {
            'memberId': 'm-idle',
            'name': '统筹',
            'agent': 'claude',
            'role': 'leader',
            'state': 'idle',
            'executing': [],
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
          {
            'memberId': 'm-lin',
            'name': '小林',
            'agent': 'codex',
            'state': 'executing',
            'executing': ['task:T41', 'task:T42'],
            'queued': [],
          },
          {
            'memberId': 'm-busy-no-evidence',
            'name': '阿乔',
            'agent': 'codex',
            'state': 'busy',
            'executing': [],
            'queued': [],
          },
        ],
        'requirements': [
          {
            'id': 'R1',
            'title': 'Windows 端支持',
            'status': 'open',
            'attention': 'running',
            'rank': [3, 1, 'R1'],
            'nodes': [
              {
                'id': 'task:T41',
                'kind': 'task',
                'taskCode': 'T41',
                'requirementId': 'R1',
                'title': '内核适配',
                'state': 'running',
                'owner': {'memberId': 'm-lin', 'name': '小林', 'agent': 'codex'},
              },
              {
                'id': 'task:T42',
                'kind': 'task',
                'taskCode': 'T42',
                'requirementId': 'R1',
                'title': '补测试',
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
            'nodes': [
              {
                'id': 'task:T48',
                'kind': 'task',
                'taskCode': 'T48',
                'requirementId': 'R3',
                'title': '复审',
                'state': 'queued',
                'owner': {'memberId': 'm-ning', 'name': '阿宁', 'agent': 'claude'},
              },
            ],
          },
        ],
      });

      final items = flowActiveMembers(snap);
      expect(items.map((e) => e.memberId), ['m-lin', 'm-ning']);
      expect(items[0].executing, isTrue);
      expect(items[0].chipLabel, '小林 · R1 T41 +1');
      expect(items[0].detailText(), '执行中（R1 T41 等 2 项）');
      expect(items[1].executing, isFalse);
      expect(items[1].chipLabel, '阿宁 · 排队');
      expect(items[1].detailText(), '排队中（R3 T48）');

      expect(filterFlowRequirements(snap, memberId: 'm-lin').map((r) => r.id), ['R1']);
      expect(filterFlowRequirements(snap, memberId: 'm-ning').map((r) => r.id), ['R3']);
      expect(filterFlowRequirements(snap, memberId: 'm-idle'), isEmpty);
    });

    test('flowDependencyUnknownPredecessorPhrase 與緊湊模式審查格縮寫', () {
      expect(flowDependencyUnknownPredecessorPhrase('done'), '等待的前置工作已无法读取');
      expect(flowDependencyUnknownPredecessorPhrase('passed'), '等待的前置审查已无法读取');
      expect(flowDependencyUnknownPredecessorPhrase('merged'), '等待的前置合入已无法读取');
      expect(flowDependencyUnknownPredecessorPhrase('decided'), '等待的决定已无法读取');
      expect(flowDependencyUnknownPredecessorPhrase('other'), '等待的前置条件已无法读取');

      final req = FlowRequirement.fromJson({'id': 'R1', 'title': '测试'});
      const cell = FlowStageCell(state: 'partial', passed: 2, rework: 1, notReviewed: 6);
      expect(flowStageCellText(cell, req, FlowStageKey.review, compact: false), '2 通过 · 1 返工 · 6 未审');
      expect(flowStageCellText(cell, req, FlowStageKey.review, compact: true), '2 过 · 1 返 · 6 未审');
      const cellNoRework = FlowStageCell(state: 'partial', passed: 2, notReviewed: 6);
      expect(flowStageCellText(cellNoRework, req, FlowStageKey.review, compact: true), '2 过 · 6 未审');
    });
  });
}
