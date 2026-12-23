// 團隊流程（GET /api/v1/teams/{id}/flow）的資料模型、解析、排序、篩選、搜尋、統計與狀態文案純函式。
// 只認核心回傳的結構化記錄，不自行推斷階段、依賴或影響範圍。
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show debugPrint;

import 'team.dart' show TeamAttention, attentionTitle;
import 'team_dashboard.dart' show compareTimes;
import 'team_pending.dart' show TeamPendingItem, TeamPendingKind;

/// 後端 `/info` 的 `capabilities.teamFlow` 是否支援團隊流程接口（整數協議版本 >= 1 或布林 true）。
bool teamFlowSupported(Map<String, dynamic> capabilities) {
  final raw = capabilities['teamFlow'];
  return raw == true || (raw is num && raw >= 1);
}

/// 流程標準階段欄位（列為展示分類，不以列順序推斷依賴）。
enum FlowStageKey { plan, develop, review, verify, deliver, other }

/// 標準五欄順序；有活躍「其他／未标阶段」節點時再補上 [FlowStageKey.other]。
const flowPrimaryStages = [
  FlowStageKey.plan,
  FlowStageKey.develop,
  FlowStageKey.review,
  FlowStageKey.verify,
  FlowStageKey.deliver,
];

FlowStageKey flowStageKeyOf(String? raw) => switch (raw?.trim()) {
  'plan' => FlowStageKey.plan,
  'develop' => FlowStageKey.develop,
  'review' => FlowStageKey.review,
  'verify' => FlowStageKey.verify,
  'deliver' => FlowStageKey.deliver,
  _ => FlowStageKey.other,
};

/// 階段欄標題：第一步（`stages == 'derived'`）的 `other` 欄依協議第 8.3 節顯示「未标阶段」。
String flowStageTitle(FlowStageKey key, {bool derived = false}) => switch (key) {
  FlowStageKey.plan => '方案',
  FlowStageKey.develop => '开发',
  FlowStageKey.review => '审查',
  FlowStageKey.verify => '整合验证',
  FlowStageKey.deliver => '交付',
  FlowStageKey.other => derived ? '未标阶段' : '其他',
};

/// 流程快照頂層能力旗標（協議第 4 節）：旗標為假時顯示「未记录」或「此内核不支持」，不自行推斷。
class FlowCapabilities {
  const FlowCapabilities({
    this.requirements = false,
    this.batches = false,
    this.executionEvidence = false,
    this.reviewVerdicts = false,
    this.reworkChain = false,
    this.retryAttempts = false,
    this.stages = 'derived',
    this.verifyMatch = 'none',
    this.explicitDependencies = false,
    this.sharedWaits = false,
    this.deliveryRecords = false,
    this.decisions = 'locate',
    this.reviewTargets = false,
    this.blockedReasons = false,
  });

  final bool requirements;
  final bool batches;
  final bool executionEvidence;
  final bool reviewVerdicts;
  final bool reworkChain;
  final bool retryAttempts;

  /// `'derived'` | `'explicit'` | `'none'`
  final String stages;

  /// `'integratingWindow'` | `'batchRound'` | `'none'`
  final String verifyMatch;
  final bool explicitDependencies;
  final bool sharedWaits;
  final bool deliveryRecords;

  /// `'locate'` | `'sharedWait'` | `'answerApproval'` | `'none'`
  final String decisions;

  /// 選填旗標（無記錄時省略）：團隊至少有一個任務記了審查對象（協議第 18 節）。
  final bool reviewTargets;

  /// 選填旗標（無記錄時省略）：團隊至少有一筆受阻回報記了等待對象（協議第 19 節）。
  final bool blockedReasons;

  bool get stagesDerived => stages == 'derived';
  bool get stagesExplicit => stages == 'explicit';
  bool get verifyBatchRound => verifyMatch == 'batchRound';
  bool get canResolveSharedWait => decisions == 'sharedWait';

  factory FlowCapabilities.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowCapabilities(
      requirements: map['requirements'] == true,
      batches: map['batches'] == true,
      executionEvidence: map['executionEvidence'] == true,
      reviewVerdicts: map['reviewVerdicts'] == true,
      reworkChain: map['reworkChain'] == true,
      retryAttempts: map['retryAttempts'] == true,
      stages: _str(map['stages']) ?? 'derived',
      verifyMatch: _str(map['verifyMatch']) ?? 'none',
      explicitDependencies: map['explicitDependencies'] == true,
      sharedWaits: map['sharedWaits'] == true,
      deliveryRecords: map['deliveryRecords'] == true,
      decisions: _str(map['decisions']) ?? 'locate',
      reviewTargets: map['reviewTargets'] == true,
      blockedReasons: map['blockedReasons'] == true,
    );
  }
}

/// 權限範圍（協議第 5 節）：第一步只讀投影不看輸入權、不給 `canAct`。
class FlowAccess {
  const FlowAccess({this.scope = 'team', this.hiddenCount = 0});

  /// 目前為 `'team'`。
  final String scope;
  final int hiddenCount;

  factory FlowAccess.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowAccess(scope: _str(map['scope']) ?? 'team', hiddenCount: _int(map['hiddenCount']) ?? 0);
  }
}

/// 缺口裡的未知引用明細（協議第 12 節）。
class FlowGapRef {
  const FlowGapRef({required this.node, required this.field});

  final String node;
  final String field;

  factory FlowGapRef.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowGapRef(node: _str(map['node']) ?? '', field: _str(map['field']) ?? '');
  }
}

/// 資料缺口項目（協議第 12 節）。
class FlowGap {
  const FlowGap({required this.code, this.count = 0, this.nodes = const [], this.refs = const []});

  final String code;
  final int count;
  final List<String> nodes;
  final List<FlowGapRef> refs;

  factory FlowGap.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowGap(
      code: _str(map['code']) ?? 'unknown',
      count: _int(map['count']) ?? 0,
      nodes: _strList(map['nodes']),
      refs: [
        if (map['refs'] is List)
          for (final item in map['refs'] as List) FlowGapRef.fromJson(item),
      ],
    );
  }
}

/// 頂部摘要的受阻分類統計（協議第 6、19 節，僅 `capabilities.blockedReasons` 為真時輸出）。
class FlowSummaryBlocked {
  const FlowSummaryBlocked({this.explicit = 0, this.unclassified = 0, this.waitingUser = 0});

  /// 明確受阻件數（`waitingOn != 'user'`，含未分類）。
  final int explicit;

  /// 其中未分類件數（`waitingOn` 省略）。
  final int unclassified;

  /// 等使用者處理的受阻件數（`waitingOn == 'user'`，亦已計入 `userPending.items`）。
  final int waitingUser;

  factory FlowSummaryBlocked.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowSummaryBlocked(
      explicit: _int(map['explicit']) ?? 0,
      unclassified: _int(map['unclassified']) ?? 0,
      waitingUser: _int(map['waitingUser']) ?? 0,
    );
  }
}

/// 頂部摘要統計（協議第 6 節）。
class FlowSummary {
  const FlowSummary({
    this.openRequirements = 0,
    this.executingMembers = 0,
    this.queuedMembers = 0,
    this.userPendingItems = 0,
    this.userPendingTargets = 0,
    this.userPendingUnknownTargets = 0,
    this.failures = 0,
    this.attentionRequirements = 0,
    this.unownedTasks = 0,
    this.blocked,
    this.fromServer = false,
  });

  final int openRequirements;
  final int executingMembers;
  final int queuedMembers;
  final int userPendingItems;
  final int userPendingTargets;
  final int userPendingUnknownTargets;
  final int failures;
  final int attentionRequirements;
  final int unownedTasks;
  final FlowSummaryBlocked? blocked;

  /// 是否直接解析自伺服器回傳的 `summary` 物件（供 [computeFlowStats] 優先採用伺服器口徑，避免前後端分歧）。
  final bool fromServer;

  factory FlowSummary.fromJson(Object? raw) {
    final hasMap = raw is Map && raw.isNotEmpty;
    final map = raw is Map ? raw : const <Object?, Object?>{};
    final pending = map['userPending'] is Map ? map['userPending'] as Map : const <Object?, Object?>{};
    return FlowSummary(
      openRequirements: _int(map['openRequirements']) ?? 0,
      executingMembers: _int(map['executingMembers']) ?? 0,
      queuedMembers: _int(map['queuedMembers']) ?? 0,
      userPendingItems: _int(pending['items']) ?? 0,
      userPendingTargets: _int(pending['targets']) ?? 0,
      userPendingUnknownTargets: _int(pending['unknownTargets']) ?? 0,
      failures: _int(map['failures']) ?? 0,
      attentionRequirements: _int(map['attentionRequirements']) ?? 0,
      unownedTasks: _int(map['unownedTasks']) ?? 0,
      blocked: map['blocked'] is Map ? FlowSummaryBlocked.fromJson(map['blocked']) : null,
      fromServer: hasMap,
    );
  }
}

/// 團隊成員投影（協議第 7 節）。
class FlowMember {
  const FlowMember({
    required this.memberId,
    required this.name,
    this.agent = '',
    this.role = 'member',
    this.state = 'idle',
    this.liveState = 'idle',
    this.cli = 'stopped',
    this.executing = const [],
    this.queued = const [],
    this.assigned = const [],
  });

  final String memberId;
  final String name;
  final String agent;
  final String role;

  /// `'executing'` | `'busy'` | 同 [liveState]。注意 `'busy'` 無任務執行證據，不計入執行中成員。
  final String state;
  final String liveState;

  /// `'busy'` | `'waiting'` | `'idle'` | `'unknown'` | `'stopped'`
  final String cli;
  final List<String> executing;
  final List<String> queued;
  final List<String> assigned;

  /// 只認有 `running` 節點執行證據者；排隊或無證據忙碌（`busy`）均不算。
  bool get isExecuting => executing.isNotEmpty;

  factory FlowMember.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    final live = _str(map['liveState']) ?? _str(map['state']) ?? 'idle';
    return FlowMember(
      memberId: _str(map['memberId']) ?? '',
      name: _str(map['name']) ?? '',
      agent: _str(map['agent']) ?? '',
      role: _str(map['role']) ?? 'member',
      state: _str(map['state']) ?? live,
      liveState: live,
      cli: _str(map['cli']) ?? 'stopped',
      executing: _strList(map['executing']),
      queued: _strList(map['queued']),
      assigned: _strList(map['assigned']),
    );
  }
}

class FlowOwner {
  const FlowOwner({required this.memberId, required this.name, this.agent});

  final String memberId;
  final String name;
  final String? agent;

  factory FlowOwner.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowOwner(memberId: _str(map['memberId']) ?? '', name: _str(map['name']) ?? '', agent: _str(map['agent']));
  }
}

class FlowReviewCounts {
  const FlowReviewCounts({this.must = 0, this.should = 0, this.optional = 0});

  final int must;
  final int should;
  final int optional;

  bool get hasAny => must > 0 || should > 0 || optional > 0;

  factory FlowReviewCounts.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowReviewCounts(
      must: _int(map['must']) ?? 0,
      should: _int(map['should']) ?? 0,
      optional: _int(map['optional']) ?? 0,
    );
  }
}

class FlowReviewInfo {
  const FlowReviewInfo({required this.verdict, this.reviewId, this.reviewer, this.at});

  /// `'pass'` | `'rework'`
  final String verdict;
  final String? reviewId;
  final String? reviewer;
  final int? at;

  factory FlowReviewInfo.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowReviewInfo(
      verdict: _str(map['verdict']) ?? '',
      reviewId: _str(map['reviewId']),
      reviewer: _str(map['reviewer']),
      at: _int(map['at']),
    );
  }
}

/// 任務執行證據（協議第 9.1 節：`attempt` 與 `cli`）。
class FlowEvidence {
  const FlowEvidence({
    required this.kind,
    this.id,
    this.attemptKind,
    this.writtenAt,
    this.confirmedAt,
    this.turnOpen,
    this.cli,
    this.turnTask,
    this.seq,
    this.path,
    this.at,
  });

  final String kind;
  final String? id;
  final String? attemptKind;
  final int? writtenAt;
  final int? confirmedAt;
  final bool? turnOpen;
  final String? cli;
  final bool? turnTask;
  final int? seq;
  final String? path;
  final int? at;

  factory FlowEvidence.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowEvidence(
      kind: _str(map['kind']) ?? '',
      id: _str(map['id']),
      attemptKind: _str(map['attemptKind']),
      writtenAt: _int(map['writtenAt']),
      confirmedAt: _int(map['confirmedAt']),
      turnOpen: map['turnOpen'] is bool ? map['turnOpen'] as bool : null,
      cli: _str(map['cli']),
      turnTask: map['turnTask'] is bool ? map['turnTask'] as bool : null,
      seq: _int(map['seq']),
      path: _str(map['path']),
      at: _int(map['at']),
    );
  }
}

/// 流程節點（協議第 9 節：`task`、`review`、`verify`、`merge`、`step`）。
class FlowNode {
  const FlowNode({
    required this.id,
    required this.kind,
    this.taskId,
    this.taskCode,
    this.stepId,
    this.taskNode,
    this.title,
    this.name,
    this.requirementId,
    this.batchId,
    this.batchRequirementId,
    this.stage = FlowStageKey.other,
    this.stageName,
    this.stageSource = 'notRecorded',
    this.state = 'unknown',
    this.stateReason,
    this.status,
    this.waitReason,
    this.owner,
    this.reviewer,
    this.createdBy,
    this.createdAt,
    this.updatedAt,
    this.startedAt,
    this.queuedAt,
    this.endedAt,
    this.at,
    this.round,
    this.roundAtLeast,
    this.reworkOf,
    this.reworkOfCode,
    this.reworkSource = 'none',
    this.reviewOf,
    this.reviewOfCode,
    this.reviewTargetSource,
    this.retries = 0,
    this.attempts = 0,
    this.review,
    this.reviewCounts,
    this.verdict,
    this.failedTests = const [],
    this.commit,
    this.snapshot,
    this.mergedCommit,
    this.jobId,
    this.reviewId,
    this.of,
    this.match,
    this.waitIds = const [],
    this.evidence = const [],
    this.lastEventSeq,
    this.lastEventAt,
  });

  final String id;

  /// `'task'` | `'review'` | `'verify'` | `'merge'` | `'step'`
  final String kind;
  final String? taskId;
  final String? taskCode;
  final String? stepId;
  final String? taskNode;
  final String? title;
  final String? name;
  final String? requirementId;
  final String? batchId;
  final String? batchRequirementId;
  final FlowStageKey stage;
  final String? stageName;
  final String stageSource;
  final String state;
  final String? stateReason;
  final String? status;
  final String? waitReason;
  final FlowOwner? owner;
  final String? reviewer;
  final String? createdBy;
  final int? createdAt;
  final int? updatedAt;
  final int? startedAt;
  final int? queuedAt;
  final int? endedAt;
  final int? at;

  bool get isStep => kind == 'step';

  /// 返工輪次；返工鏈斷裂或循環時為 `null`，搭配 [roundAtLeast]。
  final int? round;
  final int? roundAtLeast;

  /// 上一輪節點 ID；僅在該節點位於本快照內時給值，否則為 `null`（不可點擊跳轉）。
  final String? reworkOf;

  /// 上一輪任務編號（即使上一輪不在快照內亦提供，供顯示「源自 T1」）。
  final String? reworkOfCode;

  /// `'none'` | `'recorded'` | `'outsideSnapshot'` | `'unknown'`
  final String reworkSource;

  /// 審查任務的被審節點 ID（協議第 18 節，僅在被審任務位於本快照內時給值）。
  final String? reviewOf;

  /// 審查任務的被審任務編號（例如 `'T47'`，即使不在快照內亦提供）。
  final String? reviewOfCode;

  /// `'recorded'` | `'outsideSnapshot'` | `'unknown'` | `null`（未記審查對象時省略）。
  final String? reviewTargetSource;

  bool get hasReviewTarget =>
      reviewTargetSource != null ||
      (reviewOf != null && reviewOf!.isNotEmpty) ||
      (reviewOfCode != null && reviewOfCode!.isNotEmpty);

  final int retries;
  final int attempts;
  final FlowReviewInfo? review;
  final FlowReviewCounts? reviewCounts;
  final String? verdict;
  final List<String> failedTests;
  final String? commit;
  final String? snapshot;
  final String? mergedCommit;
  final String? jobId;
  final String? reviewId;
  final String? of;
  final String? match;
  final List<String> waitIds;
  final List<FlowEvidence> evidence;
  final int? lastEventSeq;
  final int? lastEventAt;

  /// 節點主要顯示名稱。
  String get displayTitle {
    if (title != null && title!.trim().isNotEmpty) return title!.trim();
    if (name != null && name!.trim().isNotEmpty) return name!.trim();
    if (kind == 'step') {
      if (state == 'notApplicable' || status == 'skipped') {
        return '${flowStageTitle(stage)}不适用';
      }
      if (stepId != null && stepId!.trim().isNotEmpty) return stepId!.trim();
    }
    if (kind == 'review') {
      final target = of != null && of!.isNotEmpty ? of!.replaceFirst('task:', '') : (reviewId ?? id);
      return '审查 $target';
    }
    if (kind == 'merge') {
      final b = batchId ?? id.replaceFirst('merge:', '');
      return mergedCommit != null && mergedCommit!.isNotEmpty ? '批次 $b 合入 ($mergedCommit)' : '批次 $b 合入';
    }
    if (stageName != null && stageName!.trim().isNotEmpty) return stageName!.trim();
    if (taskCode != null && taskCode!.trim().isNotEmpty) return taskCode!.trim();
    if (stepId != null && stepId!.trim().isNotEmpty) return stepId!.trim();
    return id;
  }

  /// 是否批次所屬需求與任務自身需求不一致。
  bool get hasBatchRequirementMismatch =>
      batchRequirementId != null &&
      batchRequirementId!.isNotEmpty &&
      requirementId != null &&
      requirementId!.isNotEmpty &&
      batchRequirementId != requirementId;

  factory FlowNode.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    final reviewerRaw = map['reviewer'];
    final reviewerStr = reviewerRaw is String
        ? reviewerRaw
        : (reviewerRaw is Map ? _str(reviewerRaw['name']) ?? _str(reviewerRaw['memberId']) : null);
    return FlowNode(
      id: _str(map['id']) ?? '',
      kind: _str(map['kind']) ?? 'task',
      taskId: _str(map['taskId']),
      taskCode: _str(map['taskCode']),
      stepId: _str(map['stepId']),
      taskNode: _str(map['taskNode']),
      title: _str(map['title']),
      name: _str(map['name']),
      requirementId: _str(map['requirementId']),
      batchId: _str(map['batchId']),
      batchRequirementId: _str(map['batchRequirementId']),
      stage: flowStageKeyOf(_str(map['stage'])),
      stageName: _str(map['stageName']),
      stageSource: _str(map['stageSource']) ?? 'notRecorded',
      state: _str(map['state']) ?? 'unknown',
      stateReason: _str(map['stateReason']),
      status: _str(map['status']),
      waitReason: _str(map['waitReason']),
      owner: map['owner'] is Map ? FlowOwner.fromJson(map['owner']) : null,
      reviewer: reviewerStr,
      createdBy: _str(map['createdBy']),
      createdAt: _int(map['createdAt']),
      updatedAt: _int(map['updatedAt']),
      startedAt: _int(map['startedAt']),
      queuedAt: _int(map['queuedAt']),
      endedAt: _int(map['endedAt']),
      at: _int(map['at']),
      round: _int(map['round']),
      roundAtLeast: _int(map['roundAtLeast']),
      reworkOf: _str(map['reworkOf']),
      reworkOfCode: _str(map['reworkOfCode']),
      reworkSource: _str(map['reworkSource']) ?? 'none',
      reviewOf: _str(map['reviewOf']),
      reviewOfCode: _str(map['reviewOfCode']),
      reviewTargetSource: _str(map['reviewTargetSource']),
      retries: _int(map['retries']) ?? 0,
      attempts: _int(map['attempts']) ?? 0,
      review: map['review'] is Map ? FlowReviewInfo.fromJson(map['review']) : null,
      reviewCounts: map['counts'] is Map ? FlowReviewCounts.fromJson(map['counts']) : null,
      verdict: _str(map['verdict']),
      failedTests: _strList(map['failedTests']),
      commit: _str(map['commit']),
      snapshot: _str(map['snapshot']),
      mergedCommit: _str(map['mergedCommit']),
      jobId: _str(map['jobId']),
      reviewId: _str(map['reviewId']),
      of: _str(map['of']),
      match: _str(map['match']),
      waitIds: _strList(map['waitIds']),
      evidence: [
        if (map['evidence'] is List)
          for (final item in map['evidence'] as List) FlowEvidence.fromJson(item),
      ],
      lastEventSeq: _int(map['lastEventSeq']),
      lastEventAt: _int(map['lastEventAt']),
    );
  }
}

/// 需求各階段儲存格（協議第 8.3 節）。
class FlowStageCell {
  const FlowStageCell({
    this.state = 'notRecorded',
    this.label,
    this.passed = 0,
    this.rework = 0,
    this.notReviewed = 0,
    this.failed = 0,
    this.nodes = const [],
  });

  final String state;
  final String? label;
  final int passed;
  final int rework;
  final int notReviewed;
  final int failed;
  final List<String> nodes;

  bool get isActive =>
      state == 'running' ||
      state == 'waiting' ||
      state == 'failed' ||
      state == 'blocked' ||
      state == 'interrupted' ||
      state == 'incomplete' ||
      state == 'rework' ||
      state == 'queued' ||
      state == 'assigned' ||
      state == 'unknown' ||
      state == 'partial' ||
      state == 'pending';

  factory FlowStageCell.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowStageCell(
      state: _str(map['state']) ?? 'notRecorded',
      label: _str(map['label']),
      passed: _int(map['passed']) ?? 0,
      rework: _int(map['rework']) ?? 0,
      notReviewed: _int(map['notReviewed']) ?? 0,
      failed: _int(map['failed']) ?? 0,
      nodes: _strList(map['nodes']),
    );
  }
}

/// 批次驗證歷史項目（協議第 8.4、20 節）：不算入本輪通過、失敗。
class FlowBatchVerifyHistoryItem {
  const FlowBatchVerifyHistoryItem({
    required this.jobId,
    required this.name,
    this.round,
    this.status = 'unknown',
    this.snapshot,
    this.queuedAt,
    this.endedAt,
  });

  final String jobId;
  final String name;
  final int? round;
  final String status;
  final String? snapshot;
  final int? queuedAt;
  final int? endedAt;

  factory FlowBatchVerifyHistoryItem.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowBatchVerifyHistoryItem(
      jobId: _str(map['jobId']) ?? '',
      name: _str(map['name']) ?? '',
      round: _int(map['round']),
      status: _str(map['status']) ?? 'unknown',
      snapshot: _str(map['snapshot']),
      queuedAt: _int(map['queuedAt']),
      endedAt: _int(map['endedAt']),
    );
  }
}

/// 批次的本輪驗證摘要（協議第 8.4、20 節）。
class FlowBatchVerify {
  const FlowBatchVerify({
    required this.state,
    this.match = 'integratingWindow',
    this.round,
    this.snapshot,
    this.passed = 0,
    this.total = 0,
    this.active = 0,
    this.failed = 0,
    this.interrupted = 0,
    this.nodes = const [],
    this.history = const [],
  });

  final String state;
  final String match;

  /// `batchRound` 時批次目前的整合輪次（第 20.1 節）；`integratingWindow` 時省略。
  final int? round;
  final String? snapshot;
  final int passed;
  final int total;
  final int active;
  final int failed;
  final int interrupted;
  final List<String> nodes;

  /// 帶此批次、但不算本輪的歷史驗證記錄（最多 20 筆，不計入通過與失敗）。
  final List<FlowBatchVerifyHistoryItem> history;

  bool get isBatchRound => match == 'batchRound';

  factory FlowBatchVerify.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowBatchVerify(
      state: _str(map['state']) ?? 'notRecorded',
      match: _str(map['match']) ?? 'integratingWindow',
      round: _int(map['round']),
      snapshot: _str(map['snapshot']),
      passed: _int(map['passed']) ?? 0,
      total: _int(map['total']) ?? 0,
      active: _int(map['active']) ?? 0,
      failed: _int(map['failed']) ?? 0,
      interrupted: _int(map['interrupted']) ?? 0,
      nodes: _strList(map['nodes']),
      history: [
        if (map['history'] is List)
          for (final item in map['history'] as List)
            if (item is Map) FlowBatchVerifyHistoryItem.fromJson(item),
      ],
    );
  }
}

/// 需求涉及的批次（協議第 8.4 節）。
class FlowBatch {
  const FlowBatch({
    required this.id,
    this.title = '',
    this.status = 'running',
    this.current = false,
    this.home = true,
    this.startedAt,
    this.integratingAt,
    this.endedAt,
    this.mergedCommit,
    this.verify,
  });

  final String id;
  final String title;
  final String status;
  final bool current;
  final bool home;
  final int? startedAt;
  final int? integratingAt;
  final int? endedAt;
  final String? mergedCommit;
  final FlowBatchVerify? verify;

  factory FlowBatch.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowBatch(
      id: _str(map['id']) ?? '',
      title: _str(map['title']) ?? '',
      status: _str(map['status']) ?? 'running',
      current: map['current'] == true,
      home: map['home'] != false,
      startedAt: _int(map['startedAt']),
      integratingAt: _int(map['integratingAt']),
      endedAt: _int(map['endedAt']),
      mergedCommit: _str(map['mergedCommit']),
      verify: map['verify'] is Map ? FlowBatchVerify.fromJson(map['verify']) : null,
    );
  }
}

/// 審查分支鏈（協議第 8.5 節）。
class FlowBranch {
  const FlowBranch({
    required this.root,
    required this.tip,
    this.path = const [],
    this.state = 'notReviewed',
    this.round,
  });

  final String root;
  final String tip;
  final List<String> path;

  /// `'passed'` | `'rework'` | `'notReviewed'`
  final String state;
  final int? round;

  factory FlowBranch.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowBranch(
      root: _str(map['root']) ?? '',
      tip: _str(map['tip']) ?? '',
      path: _strList(map['path']),
      state: _str(map['state']) ?? 'notReviewed',
      round: _int(map['round']),
    );
  }
}

/// 需求的返工與重試匯總（協議第 8.5 節）：`reworks` 為返工次數，`reworkTasks` 為返工任務數。
class FlowReworkStats {
  const FlowReworkStats({
    this.rounds = 0,
    this.reworks = 0,
    this.reworkTasks = 0,
    this.retries = 0,
    this.unknownChains = 0,
  });

  final int rounds;
  final int reworks;
  final int reworkTasks;
  final int retries;
  final int unknownChains;

  factory FlowReworkStats.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowReworkStats(
      rounds: _int(map['rounds']) ?? 0,
      reworks: _int(map['reworks']) ?? 0,
      reworkTasks: _int(map['reworkTasks']) ?? 0,
      retries: _int(map['retries']) ?? 0,
      unknownChains: _int(map['unknownChains']) ?? 0,
    );
  }
}

class FlowRequirementCounts {
  const FlowRequirementCounts({
    this.tasks = 0,
    this.open = 0,
    this.done = 0,
    this.cancelled = 0,
    this.reworks = 0,
    this.reworkTasks = 0,
  });

  final int tasks;
  final int open;
  final int done;
  final int cancelled;

  /// 返工次數（照返工鏈深度算，同一輪拆多任務仍算 1 次）。
  final int reworks;

  /// 返工任務數。
  final int reworkTasks;

  factory FlowRequirementCounts.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowRequirementCounts(
      tasks: _int(map['tasks']) ?? 0,
      open: _int(map['open']) ?? 0,
      done: _int(map['done']) ?? 0,
      cancelled: _int(map['cancelled']) ?? 0,
      reworks: _int(map['reworks']) ?? 0,
      reworkTasks: _int(map['reworkTasks']) ?? 0,
    );
  }
}

/// 需求四項獨立里程碑（協議第 21.2 節，僅 `capabilities.deliveryRecords` 為真時由核心輸出）：
/// 把任務完成、合入、需求關閉、交付四件事分開呈現，不把合入或關閉寫成已交付。
class FlowMilestoneTasks {
  const FlowMilestoneTasks({this.state = 'none', this.done = 0, this.total = 0, this.at});

  /// `'none'` | `'open'` | `'done'`
  final String state;
  final int done;
  final int total;
  final int? at;

  factory FlowMilestoneTasks.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowMilestoneTasks(
      state: _str(map['state']) ?? 'none',
      done: _int(map['done']) ?? 0,
      total: _int(map['total']) ?? 0,
      at: _int(map['at']),
    );
  }
}

class FlowMilestoneMerged {
  const FlowMilestoneMerged({this.state = 'notRecorded', this.batches = const [], this.at});

  /// `'notRecorded'` | `'notStarted'` | `'partial'` | `'done'` | `'none'`
  final String state;
  final List<String> batches;
  final int? at;

  factory FlowMilestoneMerged.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowMilestoneMerged(
      state: _str(map['state']) ?? 'notRecorded',
      batches: _strList(map['batches']),
      at: _int(map['at']),
    );
  }
}

class FlowMilestoneClosed {
  const FlowMilestoneClosed({this.state = 'open', this.at});

  /// `'open'` | `'done'` | `'cancelled'`
  final String state;
  final int? at;

  factory FlowMilestoneClosed.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowMilestoneClosed(state: _str(map['state']) ?? 'open', at: _int(map['at']));
  }
}

class FlowMilestoneDelivered {
  const FlowMilestoneDelivered({this.state = 'notStarted', this.records = const [], this.at});

  /// `'recorded'` | `'notRecorded'` | `'notApplicable'` | `'notStarted'`
  final String state;
  final List<String> records;
  final int? at;

  factory FlowMilestoneDelivered.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowMilestoneDelivered(
      state: _str(map['state']) ?? 'notStarted',
      records: _strList(map['records']),
      at: _int(map['at']),
    );
  }
}

class FlowMilestones {
  const FlowMilestones({
    this.tasks = const FlowMilestoneTasks(),
    this.merged = const FlowMilestoneMerged(),
    this.closed = const FlowMilestoneClosed(),
    this.delivered = const FlowMilestoneDelivered(),
  });

  final FlowMilestoneTasks tasks;
  final FlowMilestoneMerged merged;
  final FlowMilestoneClosed closed;
  final FlowMilestoneDelivered delivered;

  factory FlowMilestones.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowMilestones(
      tasks: FlowMilestoneTasks.fromJson(map['tasks']),
      merged: FlowMilestoneMerged.fromJson(map['merged']),
      closed: FlowMilestoneClosed.fromJson(map['closed']),
      delivered: FlowMilestoneDelivered.fromJson(map['delivered']),
    );
  }
}

/// 開放需求行（協議第 8 節）。真接口不回 `headline`，概覽摘要由 [flowRequirementSummaryLine] 依結構欄位組合。
class FlowRequirement {
  const FlowRequirement({
    required this.id,
    required this.title,
    this.status = 'open',
    this.attention = 'undispatched',
    this.rankLevel = 5,
    this.rankNum,
    String? rankId,
    this.createdAt,
    this.updatedAt,
    this.finishedAt,
    this.stages = const {},
    this.next = const [],
    this.milestones,
    this.batches = const [],
    this.branches = const [],
    this.rework = const FlowReworkStats(),
    this.counts = const FlowRequirementCounts(),
    this.nodes = const [],
    this.waitIds = const [],
    this.lastEventSeq,
    this.lastEventAt,
  }) : rankId = rankId ?? id;

  final String id;
  final String title;
  final String status;

  /// `'userPending'` | `'failed'` | `'blocked'` | `'running'` | `'queued'` | `'undispatched'` | `'ended'`
  final String attention;
  final int rankLevel;

  /// `rank[1]`：需求編號內的數字（無數字時為 `null`，排序在有數字之後）。
  final int? rankNum;
  final String rankId;
  final int? createdAt;
  final int? updatedAt;
  final int? finishedAt;
  final Map<FlowStageKey, FlowStageCell> stages;

  /// 下一步：計畫中的步驟節點 ID（協議第 8.3 節，照階段與編號排；無計畫步驟時省略）。
  final List<String> next;

  /// 四項獨立里程碑（協議第 21.2 節，團隊有交付記錄時存在，否則省略）。
  final FlowMilestones? milestones;
  final List<FlowBatch> batches;
  final List<FlowBranch> branches;
  final FlowReworkStats rework;
  final FlowRequirementCounts counts;
  final List<FlowNode> nodes;
  final List<String> waitIds;
  final int? lastEventSeq;
  final int? lastEventAt;

  FlowStageCell stageOf(FlowStageKey key) => stages[key] ?? const FlowStageCell();

  FlowNode? nodeById(String nodeId) {
    for (final node in nodes) {
      if (node.id == nodeId) return node;
    }
    return null;
  }

  /// 同時處於活躍態的階段數。
  int get activeStageCount => [
    for (final key in FlowStageKey.values)
      if (stageOf(key).isActive) key,
  ].length;

  /// 是否有非空的 `other`（未标阶段）任務節點。
  bool get hasOtherStage {
    final cell = stages[FlowStageKey.other];
    return cell != null && (cell.state != 'none' || cell.nodes.isNotEmpty);
  }

  factory FlowRequirement.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    final id = _str(map['id']) ?? '';
    final attention = _str(map['attention']) ?? 'undispatched';
    var rankLevel = _attentionOrder(attention);
    int? rankNum = _extractNumericSuffix(id);
    var rankId = id;
    if (map['rank'] is List) {
      final list = map['rank'] as List;
      if (list.isNotEmpty) rankLevel = _int(list[0]) ?? rankLevel;
      if (list.length >= 3) {
        rankNum = _int(list[1]);
        rankId = _str(list[2]) ?? rankId;
      } else if (list.length == 2) {
        rankId = _str(list[1]) ?? rankId;
        rankNum = _extractNumericSuffix(rankId);
      }
    }
    final stagesMap = <FlowStageKey, FlowStageCell>{};
    if (map['stages'] is Map) {
      for (final entry in (map['stages'] as Map).entries) {
        stagesMap[flowStageKeyOf('${entry.key}')] = FlowStageCell.fromJson(entry.value);
      }
    }
    return FlowRequirement(
      id: id,
      title: _str(map['title']) ?? '',
      status: _str(map['status']) ?? 'open',
      attention: attention,
      rankLevel: rankLevel,
      rankNum: rankNum,
      rankId: rankId,
      createdAt: _int(map['createdAt']),
      updatedAt: _int(map['updatedAt']),
      finishedAt: _int(map['finishedAt']),
      stages: stagesMap,
      next: _strList(map['next']),
      milestones: map['milestones'] is Map ? FlowMilestones.fromJson(map['milestones']) : null,
      batches: _parseKeyedList(map['batches'], FlowBatch.fromJson, (b) => b.id),
      branches: [
        if (map['branches'] is List)
          for (final item in map['branches'] as List)
            if (item is Map) FlowBranch.fromJson(item),
      ],
      rework: FlowReworkStats.fromJson(map['rework']),
      counts: FlowRequirementCounts.fromJson(map['counts']),
      nodes: _parseKeyedList(map['nodes'], FlowNode.fromJson, (n) => n.id),
      waitIds: _strList(map['waitIds']),
      lastEventSeq: _int(map['lastEventSeq']),
      lastEventAt: _int(map['lastEventAt']),
    );
  }
}

/// 已結束需求的批次合入紀錄（協議第 10.2 節）。
class FlowEndedMerged {
  const FlowEndedMerged({required this.batchId, this.title = '', this.mergedCommit, this.endedAt});

  final String batchId;
  final String title;
  final String? mergedCommit;
  final int? endedAt;

  factory FlowEndedMerged.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowEndedMerged(
      batchId: _str(map['batchId']) ?? '',
      title: _str(map['title']) ?? '',
      mergedCommit: _str(map['mergedCommit']),
      endedAt: _int(map['endedAt']),
    );
  }
}

/// 已結束需求（協議第 10.2 節）。
class FlowEndedRequirement {
  const FlowEndedRequirement({
    required this.id,
    required this.title,
    required this.status,
    this.finishedAt,
    this.counts = const FlowRequirementCounts(),
    this.merged = const [],
    this.milestones,
  });

  final String id;
  final String title;

  /// `'done'` | `'cancelled'`
  final String status;
  final int? finishedAt;
  final FlowRequirementCounts counts;
  final List<FlowEndedMerged> merged;
  final FlowMilestones? milestones;

  factory FlowEndedRequirement.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowEndedRequirement(
      id: _str(map['id']) ?? '',
      title: _str(map['title']) ?? '',
      status: _str(map['status']) ?? 'done',
      finishedAt: _int(map['finishedAt']),
      counts: FlowRequirementCounts.fromJson(map['counts']),
      merged: [
        if (map['merged'] is List)
          for (final item in map['merged'] as List) FlowEndedMerged.fromJson(item),
      ],
      milestones: map['milestones'] is Map ? FlowMilestones.fromJson(map['milestones']) : null,
    );
  }
}

class FlowEnded {
  const FlowEnded({this.count = 0, this.limit = 20, this.requirements = const []});

  final int count;
  final int limit;
  final List<FlowEndedRequirement> requirements;

  factory FlowEnded.fromJson(Object? raw, {void Function(int dropped)? onDropped}) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    var dropped = 0;
    final reqs = _parseKeyedList(
      map['requirements'],
      FlowEndedRequirement.fromJson,
      (r) => r.id,
      onDrop: () => dropped++,
    );
    if (dropped > 0) onDropped?.call(dropped);
    return FlowEnded(count: _int(map['count']) ?? reqs.length, limit: _int(map['limit']) ?? 20, requirements: reqs);
  }
}

/// 明確記錄的依賴邊（協議第 15 節）：`after` 等待 `before` 達到 `when`。
/// 畫在哪個節點一律依核心給的 `beforeAnchor`、`afterAnchor`，不自行依 `taskNode` 推斷。
class FlowDependency {
  const FlowDependency({
    required this.id,
    this.kind = 'requires',
    this.when = 'done',
    this.before,
    this.beforeAnchor,
    this.beforeRef,
    this.beforeRequirementId,
    this.beforeState,
    this.after,
    this.afterAnchor,
    this.afterRef,
    this.afterRequirementId,
    this.satisfied,
    this.createdBy,
    this.createdAt,
  });

  final String id;
  final String kind;

  /// `'done'` | `'passed'` | `'merged'` | `'decided'`
  final String when;
  final String? before;

  /// 畫前置那一端的節點或需求（協議第 15 節，由核心決定；不在快照或已取消未接任務時為 `null`）。
  final String? beforeAnchor;
  final String? beforeRef;
  final String? beforeRequirementId;
  final String? beforeState;
  final String? after;

  /// 畫後續那一端的節點或需求（協議第 15 節，由核心決定；不在快照或已取消未接任務時為 `null`）。
  final String? afterAnchor;
  final String? afterRef;
  final String? afterRequirementId;

  /// `true` 已滿足、`false` 未滿足、`null` 關聯未知或等待自身工作。
  final bool? satisfied;
  final String? createdBy;
  final int? createdAt;

  /// 兩端是否落於同一個畫圖節點（協議第 15 節：不畫箭頭，在該節點上註明）。
  bool get isSameAnchor => beforeAnchor != null && beforeAnchor!.isNotEmpty && beforeAnchor == afterAnchor;

  factory FlowDependency.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowDependency(
      id: _str(map['id']) ?? '',
      kind: _str(map['kind']) ?? 'requires',
      when: _str(map['when']) ?? 'done',
      before: _str(map['before']),
      beforeAnchor: _str(map['beforeAnchor']),
      beforeRef: _str(map['beforeRef']),
      beforeRequirementId: _str(map['beforeRequirementId']),
      beforeState: _str(map['beforeState']),
      after: _str(map['after']),
      afterAnchor: _str(map['afterAnchor']),
      afterRef: _str(map['afterRef']),
      afterRequirementId: _str(map['afterRequirementId']),
      satisfied: map['satisfied'] is bool ? map['satisfied'] as bool : null,
      createdBy: _str(map['createdBy']),
      createdAt: _int(map['createdAt']),
    );
  }
}

class FlowWaitTarget {
  const FlowWaitTarget({this.requirementId, this.nodeId, this.impact = 'unknown', this.via = const [], this.targetRef});

  final String? requirementId;
  final String? nodeId;

  /// `'direct'` | `'potential'` | `'unknown'`
  final String impact;

  /// 僅 `impact == 'potential'` 時存在：從直接目標沿未滿足 `requires` 依賴走到此節點的最短依賴編號路徑。
  final List<String> via;

  /// 僅直接目標為需求層級或節點不在開放快照內時存在（此時 `nodeId` 為 `null`）。
  final String? targetRef;

  bool get isDirect => impact == 'direct';
  bool get isPotential => impact == 'potential';
  bool get isUnknown => impact == 'unknown';

  bool get hasDirectIdentity =>
      isDirect &&
      ((nodeId != null && nodeId!.isNotEmpty) ||
          (requirementId != null && requirementId!.isNotEmpty) ||
          (targetRef != null && targetRef!.isNotEmpty));

  factory FlowWaitTarget.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowWaitTarget(
      requirementId: _str(map['requirementId']),
      nodeId: _str(map['nodeId']),
      impact: _str(map['impact']) ?? 'unknown',
      via: _strList(map['via']),
      targetRef: _str(map['targetRef']),
    );
  }
}

class FlowWaitOption {
  const FlowWaitOption({this.id, required this.label, this.description});

  /// 共同等待的穩定選項 ID（例如 `'o1'`）；一般提問卡省略。
  final String? id;
  final String label;
  final String? description;

  factory FlowWaitOption.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowWaitOption(id: _str(map['id']), label: _str(map['label']) ?? '', description: _str(map['description']));
  }
}

class FlowWaitAction {
  const FlowWaitAction({required this.kind, this.sessionId, this.seq, this.path, this.revision});

  /// `'locate'` | `'resolveWait'`
  final String kind;
  final String? sessionId;
  final int? seq;

  /// 共同等待處理接口相對 `/api/v1` 的路徑（例如 `"/teams/team-eng/waits/D17/resolve"`）。
  final String? path;

  /// 動作附帶的等待版本號（樂觀鎖）。
  final int? revision;

  bool get isResolveWait => kind == 'resolveWait' && path != null && path!.isNotEmpty;

  factory FlowWaitAction.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowWaitAction(
      kind: _str(map['kind']) ?? 'locate',
      sessionId: _str(map['sessionId']),
      seq: _int(map['seq']),
      path: _str(map['path']),
      revision: _int(map['revision']),
    );
  }
}

/// 等待事項（協議第 11 節：`shared`、`question`、`approval`、`blocked`、`watchdog`）。
class FlowWait {
  const FlowWait({
    required this.id,
    this.waitId,
    this.kind = 'question',
    this.watchdogKind,
    this.waitingOn,
    this.sourceSessionId,
    this.sourceRole,
    this.sourceApprovalId,
    this.sourceIncidentId,
    this.sourceNodeId,
    this.sourceSeq,
    this.reason = '',
    this.detail,
    this.tool,
    this.since,
    this.userPending = false,
    this.options = const [],
    this.targets = const [],
    this.targetsKnown = false,
    this.related = const [],
    this.action,
    this.state = 'open',
    this.revision,
  });

  final String id;

  /// 共同等待編號（例如 `'D17'`）；其餘等待省略。
  final String? waitId;

  /// `'shared'` | `'question'` | `'approval'` | `'blocked'` | `'watchdog'`
  final String kind;
  final String? watchdogKind;

  /// 受阻等待的等待對象分類（協議第 19 節：`user`／`leader`／`member`／`external`／`resource`，未分類時省略）。
  final String? waitingOn;
  final String? sourceSessionId;
  final String? sourceRole;
  final String? sourceApprovalId;
  final String? sourceIncidentId;
  final String? sourceNodeId;
  final int? sourceSeq;
  final String reason;

  /// 共同等待補充說明；統籌未填時省略。
  final String? detail;
  final String? tool;
  final int? since;
  final bool userPending;
  final List<FlowWaitOption> options;
  final List<FlowWaitTarget> targets;
  final bool targetsKnown;
  final List<String> related;
  final FlowWaitAction? action;

  /// `'open'` | `'resolved'` | `'cancelled'`
  final String state;

  /// 共同等待樂觀鎖版本號；其餘等待省略。
  final int? revision;

  bool get isShared => kind == 'shared';

  /// 簡短編號（共同等待優先用 `waitId` 如 `D17`，其次去掉 `wait:` 前綴）。
  String get shortId {
    if (waitId != null && waitId!.isNotEmpty) return waitId!;
    if (id.startsWith('wait:')) return id.substring('wait:'.length);
    return id;
  }

  /// 提交處理時使用的版本號（優先 `revision`，其次 `action?.revision`）。
  int? get effectiveRevision => revision ?? action?.revision;

  List<FlowWaitTarget> get directTargets => [
    for (final t in targets)
      if (t.isDirect) t,
  ];

  List<FlowWaitTarget> get potentialTargets => [
    for (final t in targets)
      if (t.isPotential) t,
  ];

  String get displayLabel => displayLabelAt();

  /// 等待類型顯示標題；看守類型沿用團隊固定文案 [attentionTitle]。
  /// [blockedReasons] 為真且此項為 `blocked` 時附帶受阻等待對象分類（協議第 19 節）；未開啟旗標時維持「任务受阻」。
  String displayLabelAt({int? now, bool blockedReasons = false}) => switch (kind) {
    'shared' => shortId.isNotEmpty ? '共同等待 $shortId' : '共同等待',
    'question' => '提问卡',
    'approval' => tool != null && tool!.isNotEmpty ? '审批 · $tool' : '权限审批',
    'blocked' => blockedReasons ? '受阻 · ${flowBlockedWaitingOnLabel(waitingOn)}' : '任务受阻',
    'watchdog' =>
      watchdogKind != null && watchdogKind!.isNotEmpty
          ? _watchdogKindLabel(watchdogKind!, since: since, now: now)
          : '需要关注',
    _ => '待处理',
  };

  /// 直接受影響的去重需求 ID 清單（僅計 `impact == 'direct'`，不含 `potential` 間接影響）。
  List<String> get directRequirementIds {
    final seen = <String>{};
    final out = <String>[];
    for (final t in targets) {
      if (t.isDirect && t.requirementId != null && t.requirementId!.isNotEmpty && seen.add(t.requirementId!)) {
        out.add(t.requirementId!);
      }
    }
    return out;
  }

  /// 直接受影響的去重目標鍵清單（僅計 `impact == 'direct'`，優先 `nodeId`，次之 `targetRef`，再之 `requirementId`）。
  List<String> get directTargetKeys {
    final seen = <String>{};
    final out = <String>[];
    for (final t in targets) {
      if (!t.isDirect) continue;
      final key = (t.nodeId != null && t.nodeId!.isNotEmpty)
          ? t.nodeId!
          : (t.targetRef != null && t.targetRef!.isNotEmpty)
          ? t.targetRef!
          : (t.requirementId ?? '');
      if (key.isNotEmpty && seen.add(key)) out.add(key);
    }
    return out;
  }

  /// 是否沒有記錄有效直接影響範圍（提問卡或未指定直接目標的共同等待為 true；僅有 `potential` 不算直接影響）。
  bool get hasUnknownImpact => !targetsKnown || !targets.any((t) => t.hasDirectIdentity);

  factory FlowWait.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    final source = map['source'] is Map ? map['source'] as Map : const <Object?, Object?>{};
    final targetsList = [
      if (map['targets'] is List)
        for (final item in map['targets'] as List) FlowWaitTarget.fromJson(item),
    ];
    final known = map['targetsKnown'] is bool
        ? map['targetsKnown'] as bool
        : targetsList.any((t) => t.hasDirectIdentity);
    return FlowWait(
      id: _str(map['id']) ?? '',
      waitId: _str(map['waitId']),
      kind: _str(map['kind']) ?? 'question',
      watchdogKind: _str(map['watchdogKind']),
      waitingOn: _str(map['waitingOn']),
      sourceSessionId: _str(source['sessionId']),
      sourceRole: _str(source['role']),
      sourceApprovalId: _str(source['approvalId']),
      sourceIncidentId: _str(source['incidentId']),
      sourceNodeId: _str(source['nodeId']),
      sourceSeq: _int(source['seq']),
      reason: _str(map['reason']) ?? '',
      detail: _str(map['detail']),
      tool: _str(map['tool']),
      since: _int(map['since']),
      userPending: map['userPending'] == true,
      options: [
        if (map['options'] is List)
          for (final item in map['options'] as List) FlowWaitOption.fromJson(item),
      ],
      targets: targetsList,
      targetsKnown: known,
      related: _strList(map['related']),
      action: map['action'] is Map ? FlowWaitAction.fromJson(map['action']) : null,
      state: _str(map['state']) ?? 'open',
      revision: _int(map['revision']),
    );
  }
}

class FlowDelivery {
  const FlowDelivery({
    required this.id,
    this.requirementId,
    this.batchId,
    this.kind = 'released',
    this.ref = '',
    this.note,
    this.createdBy,
    this.createdAt,
  });

  final String id;
  final String? requirementId;
  final String? batchId;

  /// `'released'` | `'deployed'` | `'accepted'`
  final String kind;
  final String ref;
  final String? note;
  final String? createdBy;
  final int? createdAt;

  factory FlowDelivery.fromJson(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return FlowDelivery(
      id: _str(map['id']) ?? '',
      requirementId: _str(map['requirementId']),
      batchId: _str(map['batchId']),
      kind: _str(map['kind']) ?? 'released',
      ref: _str(map['ref']) ?? '',
      note: _str(map['note']),
      createdBy: _str(map['createdBy']),
      createdAt: _int(map['createdAt']),
    );
  }
}

/// 完整的團隊流程快照（協議第 3 節）。
class FlowSnapshot {
  const FlowSnapshot({
    this.schema = 1,
    required this.teamId,
    required this.revision,
    this.lastSeq = 0,
    required this.asOf,
    this.digest = '',
    this.complete = true,
    this.gaps = const [],
    this.capabilities = const FlowCapabilities(),
    this.access = const FlowAccess(),
    this.summary = const FlowSummary(),
    this.members = const [],
    this.requirements = const [],
    this.ended = const FlowEnded(),
    this.unownedCount = 0,
    this.unowned = const [],
    this.dependencies = const [],
    this.waits = const [],
    this.deliveries = const [],
    this.droppedRecords = 0,
  });

  final int schema;
  final String teamId;
  final int revision;
  final int lastSeq;
  final int asOf;
  final String digest;
  final bool complete;
  final List<FlowGap> gaps;
  final FlowCapabilities capabilities;
  final FlowAccess access;
  final FlowSummary summary;
  final List<FlowMember> members;
  final List<FlowRequirement> requirements;
  final FlowEnded ended;
  final int unownedCount;
  final List<FlowNode> unowned;
  final List<FlowDependency> dependencies;
  final List<FlowWait> waits;
  final List<FlowDelivery> deliveries;

  /// 解析時略過的無效筆數（非物件、缺 `id` 或重複 `id`），供缺口列提示「部分记录不完整」。
  final int droppedRecords;

  FlowMember? memberById(String? memberId) {
    if (memberId == null || memberId.isEmpty) return null;
    for (final m in members) {
      if (m.memberId == memberId) return m;
    }
    return null;
  }

  FlowRequirement? requirementById(String? id) {
    if (id == null || id.isEmpty) return null;
    for (final r in requirements) {
      if (r.id == id) return r;
    }
    return null;
  }

  FlowEndedRequirement? endedRequirementById(String? id) {
    if (id == null || id.isEmpty) return null;
    for (final r in ended.requirements) {
      if (r.id == id) return r;
    }
    return null;
  }

  FlowWait? waitById(String? id) {
    if (id == null || id.isEmpty) return null;
    for (final w in waits) {
      if (w.id == id) return w;
    }
    return null;
  }

  FlowDelivery? deliveryById(String? id) {
    if (id == null || id.isEmpty) return null;
    for (final d in deliveries) {
      if (d.id == id) return d;
    }
    return null;
  }

  List<FlowDelivery> deliveriesForRequirement(String reqId) => [
    for (final d in deliveries)
      if (d.requirementId == reqId) d,
  ];

  FlowNode? nodeById(String? id) {
    if (id == null || id.isEmpty) return null;
    for (final req in requirements) {
      for (final node in req.nodes) {
        if (node.id == id) return node;
      }
    }
    for (final node in unowned) {
      if (node.id == id) return node;
    }
    return null;
  }

  /// 是否任一開放需求有非空的 `other`（未标阶段）階段。
  bool get hasAnyOtherStage => requirements.any((r) => r.hasOtherStage);

  factory FlowSnapshot.fromJson(Map<String, dynamic> json) {
    var dropped = 0;
    final unownedMap = json['unowned'] is Map ? json['unowned'] as Map : const <Object?, Object?>{};
    final unownedNodes = _parseKeyedList(unownedMap['nodes'], FlowNode.fromJson, (n) => n.id, onDrop: () => dropped++);
    final members = _parseKeyedList(json['members'], FlowMember.fromJson, (m) => m.memberId, onDrop: () => dropped++);
    final requirements = _parseKeyedList(
      json['requirements'],
      (raw) {
        final req = FlowRequirement.fromJson(raw);
        if (raw['nodes'] is List) {
          final rawNodesCount = (raw['nodes'] as List).length;
          if (rawNodesCount > req.nodes.length) {
            dropped += rawNodesCount - req.nodes.length;
          }
        }
        return req;
      },
      (r) => r.id,
      onDrop: () => dropped++,
    );
    final ended = FlowEnded.fromJson(json['ended'], onDropped: (n) => dropped += n);
    final waits = _parseKeyedList(json['waits'], FlowWait.fromJson, (w) => w.id, onDrop: () => dropped++);
    return FlowSnapshot(
      schema: _int(json['schema']) ?? 1,
      teamId: _str(json['teamId']) ?? '',
      revision: _int(json['revision']) ?? 0,
      lastSeq: _int(json['lastSeq']) ?? 0,
      asOf: _int(json['asOf']) ?? 0,
      digest: _str(json['digest']) ?? '',
      complete: json['complete'] != false,
      gaps: [
        if (json['gaps'] is List)
          for (final item in json['gaps'] as List)
            if (item is Map) FlowGap.fromJson(item),
      ],
      capabilities: FlowCapabilities.fromJson(json['capabilities']),
      access: FlowAccess.fromJson(json['access']),
      summary: FlowSummary.fromJson(json['summary']),
      members: members,
      requirements: requirements,
      ended: ended,
      unownedCount: _int(unownedMap['count']) ?? unownedNodes.length,
      unowned: unownedNodes,
      dependencies: [
        if (json['dependencies'] is List)
          for (final item in json['dependencies'] as List)
            if (item is Map) FlowDependency.fromJson(item),
      ],
      waits: waits,
      deliveries: [
        if (json['deliveries'] is List)
          for (final item in json['deliveries'] as List)
            if (item is Map) FlowDelivery.fromJson(item),
      ],
      droppedRecords: dropped,
    );
  }
}

// ── 純函式：版本比較、統計去重、排序與凍結、篩選搜尋、批次分組與文案 ──

/// 只接受修訂號較新的快照；修訂號相同時不回退到較舊的 `asOf`（協議第 13 節）。
bool flowSnapshotNewer(FlowSnapshot incoming, FlowSnapshot? current) {
  if (current == null) return true;
  if (incoming.revision != current.revision) return incoming.revision > current.revision;
  return incoming.asOf >= current.asOf;
}

/// 頂部統計（去重成員、提醒計件與直接影響／未知影響數、未歸屬任務不計作需求）。
class FlowComputedStats {
  const FlowComputedStats({
    required this.openRequirements,
    required this.executingMembers,
    required this.queuedMembers,
    required this.userPendingItems,
    required this.userPendingTargets,
    required this.userPendingUnknownTargets,
    required this.attentionRequirements,
    required this.unownedTasks,
    this.blocked,
  });

  final int openRequirements;
  final int executingMembers;
  final int queuedMembers;
  final int userPendingItems;
  final int userPendingTargets;
  final int userPendingUnknownTargets;
  final int attentionRequirements;
  final int unownedTasks;
  final FlowSummaryBlocked? blocked;
}

/// 取得頂部統計（協議第 6 節）：
/// - 伺服器回傳 `summary` 時直接使用，不在用戶端重算造成口徑分歧；
/// - 僅在測試或舊結構未提供 `summary` 時退回由快照結構推導。
FlowComputedStats computeFlowStats(FlowSnapshot snapshot) {
  if (snapshot.summary.fromServer) {
    final s = snapshot.summary;
    return FlowComputedStats(
      openRequirements: s.openRequirements,
      executingMembers: s.executingMembers,
      queuedMembers: s.queuedMembers,
      userPendingItems: s.userPendingItems,
      userPendingTargets: s.userPendingTargets,
      userPendingUnknownTargets: s.userPendingUnknownTargets,
      attentionRequirements: s.attentionRequirements,
      unownedTasks: s.unownedTasks,
      blocked: snapshot.capabilities.blockedReasons ? s.blocked : null,
    );
  }
  final openReqs = snapshot.requirements.where((r) => r.status == 'open').toList();

  final execIds = <String>{};
  final queuedIds = <String>{};
  for (final member in snapshot.members) {
    if (member.memberId.isEmpty) continue;
    if (member.isExecuting) {
      execIds.add(member.memberId);
    } else if (member.queued.isNotEmpty) {
      queuedIds.add(member.memberId);
    }
  }
  if (snapshot.members.isEmpty) {
    for (final req in openReqs) {
      for (final node in req.nodes) {
        if (node.state == 'running' && node.owner != null && node.owner!.memberId.isNotEmpty) {
          execIds.add(node.owner!.memberId);
        }
      }
    }
    for (final node in snapshot.unowned) {
      if (node.state == 'running' && node.owner != null && node.owner!.memberId.isNotEmpty) {
        execIds.add(node.owner!.memberId);
      }
    }
  }

  final pendingWaits = sortedUserPendingWaits(snapshot);
  final directTargets = <String>{};
  var unknownTargets = 0;
  for (final w in pendingWaits) {
    final keys = w.directTargetKeys;
    if (!w.targetsKnown || keys.isEmpty) {
      unknownTargets++;
    } else {
      directTargets.addAll(keys);
    }
  }

  FlowSummaryBlocked? blockedStats;
  if (snapshot.capabilities.blockedReasons) {
    var explicit = 0;
    var unclassified = 0;
    var waitingUser = 0;
    for (final w in snapshot.waits) {
      if (w.state != 'open' || w.kind != 'blocked') continue;
      if (w.waitingOn == 'user') {
        waitingUser++;
      } else {
        explicit++;
        if (w.waitingOn == null || w.waitingOn!.isEmpty) unclassified++;
      }
    }
    blockedStats = FlowSummaryBlocked(explicit: explicit, unclassified: unclassified, waitingUser: waitingUser);
  }

  return FlowComputedStats(
    openRequirements: openReqs.length,
    executingMembers: execIds.length,
    queuedMembers: queuedIds.length,
    userPendingItems: pendingWaits.length,
    userPendingTargets: directTargets.length,
    userPendingUnknownTargets: unknownTargets,
    attentionRequirements: openReqs.where(isFlowAttention).length,
    unownedTasks: snapshot.unownedCount > 0 ? snapshot.unownedCount : snapshot.unowned.length,
    blocked: blockedStats,
  );
}

/// 開放中的待使用者處理事項，照等待時長由久到短（`since` 越小越久，無 `since` 排在後面）排列；平手以自然編號穩定打破。
List<FlowWait> sortedUserPendingWaits(FlowSnapshot snapshot) {
  final list = [
    for (final w in snapshot.waits)
      if (w.state == 'open' && w.userPending) w,
  ];
  list.sort((a, b) {
    final cmp = compareTimes(a.since, b.since);
    if (cmp != 0) return cmp;
    return _compareNaturalId(a.id, b.id);
  });
  return list;
}

/// 「需要关注」篩選（協議第 8.2 節）：等級 0–2（`userPending`、`failed`、`blocked`），不含普通排隊。
bool isFlowAttention(FlowRequirement req) =>
    req.attention == 'userPending' || req.attention == 'failed' || req.attention == 'blocked';

int _attentionOrder(String attention) => switch (attention) {
  'userPending' => 0,
  'failed' => 1,
  'blocked' => 2,
  'running' => 3,
  'queued' => 4,
  'undispatched' => 5,
  'settled' => 6,
  'ended' => 7,
  _ => 5,
};

int? _extractNumericSuffix(String id) {
  final m = RegExp(r'(\d+)$').firstMatch(id);
  return m == null ? null : int.tryParse(m.group(1)!);
}

int _compareNaturalId(String a, String b) {
  final ma = RegExp(r'^([A-Za-z_:-]*)(\d+)$').firstMatch(a);
  final mb = RegExp(r'^([A-Za-z_:-]*)(\d+)$').firstMatch(b);
  if (ma != null && mb != null && ma.group(1) == mb.group(1)) {
    final na = int.tryParse(ma.group(2)!);
    final nb = int.tryParse(mb.group(2)!);
    if (na != null && nb != null && na != nb) return na.compareTo(nb);
  }
  return a.compareTo(b);
}

/// 照伺服器 `rank = [等級, 編號數字, id]` 排序（協議第 8.2 節）：無數字排在有數字之後，再以 ID 字串穩定打破平手。
int compareFlowRequirements(FlowRequirement a, FlowRequirement b) {
  if (a.rankLevel != b.rankLevel) return a.rankLevel.compareTo(b.rankLevel);
  if (a.rankNum != b.rankNum) {
    if (a.rankNum == null) return 1;
    if (b.rankNum == null) return -1;
    return a.rankNum!.compareTo(b.rankNum!);
  }
  return a.rankId.compareTo(b.rankId);
}

/// 排序需求清單：操作中凍結 [pinnedOrder] 維持既有列相對順序防止跳行，新增需求仍依伺服器 `rank` 插入對應位置；未凍結時照伺服器 `rank`。
List<FlowRequirement> orderFlowRequirements(List<FlowRequirement> requirements, {List<String>? pinnedOrder}) {
  final sorted = [...requirements]..sort(compareFlowRequirements);
  if (pinnedOrder == null || pinnedOrder.isEmpty) return sorted;
  final indexMap = <String, int>{};
  for (var i = 0; i < pinnedOrder.length; i++) {
    indexMap[pinnedOrder[i]] = i;
  }
  final pinned = <FlowRequirement>[];
  final fresh = <FlowRequirement>[];
  for (final req in sorted) {
    if (indexMap.containsKey(req.id)) {
      pinned.add(req);
    } else {
      fresh.add(req);
    }
  }
  pinned.sort((a, b) => indexMap[a.id]!.compareTo(indexMap[b.id]!));
  if (fresh.isEmpty) return pinned;
  final result = [...pinned];
  for (final item in fresh) {
    var insertAt = result.length;
    for (var i = 0; i < result.length; i++) {
      if (compareFlowRequirements(item, result[i]) < 0) {
        insertAt = i;
        break;
      }
    }
    result.insert(insertAt, item);
  }
  return result;
}

/// 依「需要关注」、選定成員與搜尋關鍵字（需求編號、標題、批次、任務編號／標題、成員名、交付記錄）篩選需求。
List<FlowRequirement> filterFlowRequirements(
  FlowSnapshot snapshot, {
  bool attentionOnly = false,
  String query = '',
  String? memberId,
  List<String>? pinnedOrder,
}) {
  final ordered = orderFlowRequirements(snapshot.requirements, pinnedOrder: pinnedOrder);
  final needle = query.trim().toLowerCase();
  final filterMember = (memberId != null && memberId.isNotEmpty) ? memberId : null;
  return [
    for (final req in ordered)
      if ((!attentionOnly || isFlowAttention(req)) &&
          (filterMember == null || _requirementMatchesMember(req, snapshot, filterMember)) &&
          (needle.isEmpty || _requirementMatchesQuery(req, snapshot, needle)))
        req,
  ];
}

bool _requirementMatchesMember(FlowRequirement req, FlowSnapshot snapshot, String memberId) {
  for (final node in req.nodes) {
    if (node.owner?.memberId == memberId) return true;
  }
  final member = snapshot.memberById(memberId);
  if (member == null) return false;
  final memberNodes = <String>{...member.executing, ...member.queued, ...member.assigned};
  if (memberNodes.isEmpty) return false;
  for (final node in req.nodes) {
    if (memberNodes.contains(node.id)) return true;
  }
  return false;
}

/// 頂部「執行中成員快覽條」單一項目（只列目前執行中與排隊的成員，沿用快照既有 `members` 欄位）。
class FlowActiveMemberItem {
  const FlowActiveMemberItem({
    required this.memberId,
    required this.name,
    required this.agent,
    required this.executing,
    this.requirementId,
    this.taskCode,
    this.extraTasks = 0,
  });

  final String memberId;
  final String name;
  final String agent;

  /// `true` 表示有執行證據（`executing` 非空）；`false` 表示僅排隊中（`queued` 非空）。
  final bool executing;
  final String? requirementId;
  final String? taskCode;
  final int extraTasks;

  /// 條內顯示文字：執行中顯示「小林 · R1 T41」（多任務附 `+N`），僅排隊顯示「阿宁 · 排队」。
  String get chipLabel {
    if (!executing) return '$name · 排队';
    final taskParts = <String>[
      if (requirementId != null && requirementId!.isNotEmpty) requirementId!,
      if (taskCode != null && taskCode!.isNotEmpty) taskCode!,
    ];
    if (taskParts.isEmpty) return '$name · 执行中';
    final extra = extraTasks > 0 ? ' +$extraTasks' : '';
    return '$name · ${taskParts.join(' ')}$extra';
  }

  /// 讀屏與懸停補充文字（列出成員狀態與對應任務）。
  String detailText() {
    final taskParts = <String>[
      if (requirementId != null && requirementId!.isNotEmpty) requirementId!,
      if (taskCode != null && taskCode!.isNotEmpty) taskCode!,
    ];
    final target = taskParts.isEmpty ? null : '${taskParts.join(' ')}${extraTasks > 0 ? ' 等 ${extraTasks + 1} 项' : ''}';
    if (!executing) {
      return target != null ? '排队中（$target）' : '排队中';
    }
    return target != null ? '执行中（$target）' : '执行中';
  }
}

/// 抽出目前執行中與排隊的成員清單（執行中優先，其次僅排隊中，依快照原順序排列）。
List<FlowActiveMemberItem> flowActiveMembers(FlowSnapshot snapshot) {
  FlowActiveMemberItem buildItem(FlowMember member, {required bool executing}) {
    final nodeIds = executing ? member.executing : member.queued;
    String? reqId;
    String? taskCode;
    if (nodeIds.isNotEmpty) {
      final firstId = nodeIds.first;
      final node = snapshot.nodeById(firstId);
      reqId = node?.requirementId;
      taskCode = node?.taskCode;
      if ((taskCode == null || taskCode.isEmpty) && firstId.startsWith('task:')) {
        final raw = firstId.substring('task:'.length);
        final hash = raw.indexOf('#');
        taskCode = hash > 0 ? raw.substring(0, hash) : raw;
      }
    }
    return FlowActiveMemberItem(
      memberId: member.memberId,
      name: member.name.isNotEmpty ? member.name : member.memberId,
      agent: member.agent,
      executing: executing,
      requirementId: reqId,
      taskCode: taskCode,
      extraTasks: nodeIds.length > 1 ? nodeIds.length - 1 : 0,
    );
  }

  return [
    for (final m in snapshot.members)
      if (m.executing.isNotEmpty) buildItem(m, executing: true),
    for (final m in snapshot.members)
      if (m.executing.isEmpty && m.queued.isNotEmpty) buildItem(m, executing: false),
  ];
}

bool _requirementMatchesQuery(FlowRequirement req, FlowSnapshot snapshot, String needle) {
  if (req.id.toLowerCase().contains(needle)) return true;
  if (req.title.toLowerCase().contains(needle)) return true;
  for (final batch in req.batches) {
    if (batch.id.toLowerCase().contains(needle) || batch.title.toLowerCase().contains(needle)) return true;
  }
  for (final node in req.nodes) {
    if ((node.taskCode ?? '').toLowerCase().contains(needle)) return true;
    if ((node.reviewOfCode ?? '').toLowerCase().contains(needle)) return true;
    if ((node.stepId ?? '').toLowerCase().contains(needle)) return true;
    if ((node.title ?? '').toLowerCase().contains(needle)) return true;
    if ((node.name ?? '').toLowerCase().contains(needle)) return true;
    if ((node.stageName ?? '').toLowerCase().contains(needle)) return true;
    if ((node.owner?.name ?? '').toLowerCase().contains(needle)) return true;
    if ((node.reviewer ?? '').toLowerCase().contains(needle)) return true;
    final member = snapshot.memberById(node.owner?.memberId);
    if (member != null && member.name.toLowerCase().contains(needle)) return true;
  }
  for (final nextId in req.next) {
    if (nextId.toLowerCase().contains(needle)) return true;
    final nextNode = snapshot.nodeById(nextId);
    if (nextNode != null) {
      if ((nextNode.stepId ?? '').toLowerCase().contains(needle)) return true;
      if ((nextNode.name ?? '').toLowerCase().contains(needle)) return true;
      if ((nextNode.stageName ?? '').toLowerCase().contains(needle)) return true;
    }
  }
  if (snapshot.capabilities.deliveryRecords) {
    for (final d in snapshot.deliveriesForRequirement(req.id)) {
      if (d.id.toLowerCase().contains(needle)) return true;
      if (d.ref.toLowerCase().contains(needle)) return true;
      if ((d.note ?? '').toLowerCase().contains(needle)) return true;
    }
  }
  return false;
}

/// 預設密度：若使用者已設定則照偏好，否則首次打開超過 10 項開放需求預設緊湊。
bool flowDefaultCompact(FlowSnapshot snapshot, {bool? savedCompact}) {
  if (savedCompact != null) return savedCompact;
  return snapshot.requirements.length > 10;
}

/// 展開視圖的批次分組（無明確依賴邊時按批次分組，不畫箭頭）。
class FlowBatchGroup {
  const FlowBatchGroup({this.batch, required this.label, required this.nodes});

  final FlowBatch? batch;
  final String label;
  final List<FlowNode> nodes;
}

/// 將需求內的節點依所屬批次分組（目前歸屬批次在前，其餘批次次之，未歸批任務與計畫步驟依序排在最後）。
List<FlowBatchGroup> groupRequirementNodesByBatch(FlowRequirement req) {
  final batchById = {for (final b in req.batches) b.id: b};
  final byBatch = <String, List<FlowNode>>{};
  final unbatchedTasks = <FlowNode>[];
  final unbatchedSteps = <FlowNode>[];
  for (final node in req.nodes) {
    final bid = node.batchId;
    if (bid != null && bid.isNotEmpty) {
      byBatch.putIfAbsent(bid, () => []).add(node);
    } else if (node.isStep) {
      unbatchedSteps.add(node);
    } else {
      unbatchedTasks.add(node);
    }
  }
  final orderedIds = <String>[
    for (final b in req.batches)
      if (b.current && byBatch.containsKey(b.id)) b.id,
    for (final b in req.batches)
      if (!b.current && byBatch.containsKey(b.id)) b.id,
    for (final id in byBatch.keys)
      if (!batchById.containsKey(id)) id,
  ];
  return [
    for (final bid in orderedIds)
      FlowBatchGroup(batch: batchById[bid], label: _batchGroupLabel(bid, batchById[bid]), nodes: byBatch[bid]!),
    if (unbatchedTasks.isNotEmpty)
      FlowBatchGroup(
        batch: null,
        label: orderedIds.isEmpty && unbatchedSteps.isEmpty ? '全部节点' : '未归批节点',
        nodes: unbatchedTasks,
      ),
    if (unbatchedSteps.isNotEmpty) FlowBatchGroup(batch: null, label: '计划步骤', nodes: unbatchedSteps),
  ];
}

String _batchGroupLabel(String id, FlowBatch? batch) {
  if (batch == null) return '批次 $id';
  final verify = batch.verify;
  String? verifyText;
  String? historyText;
  if (verify != null) {
    if (verify.isBatchRound) {
      final prefix = (verify.round != null && verify.round! > 0) ? '第 ${verify.round} 轮验证' : '本轮验证';
      if (verify.total > 0) {
        verifyText = '$prefix ${verify.passed}/${verify.total}${verify.failed > 0 ? '（${verify.failed} 失败）' : ''}';
      } else if (verify.state == 'expired') {
        verifyText = '$prefix记录已清除';
      } else if (verify.state == 'notStarted' && batch.status == 'integrating') {
        verifyText = '$prefix尚未启动';
      }
      if (verify.history.isNotEmpty) {
        historyText = '历史验证 ${verify.history.length} 条';
      }
    } else if (verify.total > 0) {
      verifyText = '验证 ${verify.passed}/${verify.total}${verify.failed > 0 ? '（${verify.failed} 失败）' : ''}';
    }
  }
  final parts = <String>[
    if (batch.current) '当前批次 $id' else '批次 $id',
    if (batch.title.isNotEmpty) batch.title,
    flowBatchStatusLabel(batch.status),
    if (!batch.home) '跨需求批次',
    ?verifyText,
    ?historyText,
    if (batch.mergedCommit != null && batch.mergedCommit!.isNotEmpty) batch.mergedCommit!,
  ];
  return parts.join(' · ');
}

/// 判斷依賴是否屬於「等自己的工作」（協議第 15 節）：除兩端落於同一個畫圖節點外，
/// 亦涵蓋兩端不同點但核心計入 `gaps.selfDependency` 的情形（例如需求等自身任務、返工任務等原任務、
/// 或接到同一任務但分列兩欄的兩個步驟）。
bool isFlowSelfDependency(FlowSnapshot snapshot, FlowDependency dep) {
  if (dep.isSameAnchor) return true;
  if (dep.id.isEmpty) return false;
  final depNode = 'dependency:${dep.id}';
  for (final gap in snapshot.gaps) {
    if (gap.code == 'selfDependency' && gap.nodes.contains(depNode)) {
      return true;
    }
  }
  return false;
}

/// 查詢落於某個節點上的「等自己的工作」依賴清單（協議第 15 節：含同節點與 `gaps.selfDependency` 標記者，不畫箭頭，直接於節點註明）。
List<FlowDependency> sameAnchorDependenciesFor(FlowSnapshot snapshot, String nodeId) => [
  for (final dep in snapshot.dependencies)
    if (isFlowSelfDependency(snapshot, dep) && (dep.beforeAnchor == nodeId || dep.afterAnchor == nodeId)) dep,
];

/// 查詢畫在某個節點上的前置依賴清單（協議第 15 節：一律照 `afterAnchor` 歸屬，不自行依 `taskNode` 推斷；等自己的工作另列）。
List<FlowDependency> incomingDependenciesFor(FlowSnapshot snapshot, String nodeId) => [
  for (final dep in snapshot.dependencies)
    if (!isFlowSelfDependency(snapshot, dep) && dep.afterAnchor == nodeId) dep,
];

/// 查詢畫在某個節點上的後續依賴清單（協議第 15 節：一律照 `beforeAnchor` 歸屬，不自行依 `taskNode` 推斷；等自己的工作另列）。
List<FlowDependency> outgoingDependenciesFor(FlowSnapshot snapshot, String nodeId) => [
  for (final dep in snapshot.dependencies)
    if (!isFlowSelfDependency(snapshot, dep) && dep.beforeAnchor == nodeId) dep,
];

/// 查詢某項需求涉及的明確依賴（協議第 15 節）：
/// - `incoming`：此需求或其內部節點在等待誰（含同需求內依賴、跨需求前置依賴與自依賴）；
/// - `outgoing`：其他需求在等待此需求或其內部節點（不含同需求內依賴，避免重複列出）。
({List<FlowDependency> incoming, List<FlowDependency> outgoing}) dependenciesForRequirement(
  FlowSnapshot snapshot,
  String reqId,
) {
  final req = snapshot.requirementById(reqId);
  bool matchesEnd(String? id, String? anchor, String? endReqId) {
    if (endReqId == reqId) return true;
    if (id == 'requirement:$reqId' || anchor == 'requirement:$reqId') return true;
    if (req == null) return false;
    if (id != null && id.isNotEmpty && req.nodeById(id) != null) return true;
    if (anchor != null && anchor.isNotEmpty && req.nodeById(anchor) != null) return true;
    return false;
  }

  final incoming = <FlowDependency>[];
  final outgoing = <FlowDependency>[];
  for (final dep in snapshot.dependencies) {
    final afterHere = matchesEnd(dep.after, dep.afterAnchor, dep.afterRequirementId);
    final beforeHere = matchesEnd(dep.before, dep.beforeAnchor, dep.beforeRequirementId);
    if (afterHere) {
      incoming.add(dep);
    } else if (beforeHere) {
      outgoing.add(dep);
    }
  }
  return (incoming: incoming, outgoing: outgoing);
}

/// 依賴條件動詞文字（協議第 15 節）：直接接在被等待對象之後，組成「A 等待 B 完成／审查通过／合入／作出决定」。
String flowDependencyWhenLabel(String when) => switch (when) {
  'done' => '完成',
  'passed' => '审查通过',
  'merged' => '合入',
  'decided' => '作出决定',
  _ => '满足条件',
};

/// 依賴前置無法讀取（`before` 與 `beforeRef` 皆缺失）時的通順整句謂語，避免出現「等待 关联未知 作出决定」。
String flowDependencyUnknownPredecessorPhrase(String when) => switch (when) {
  'done' => '等待的前置工作已无法读取',
  'passed' => '等待的前置审查已无法读取',
  'merged' => '等待的前置合入已无法读取',
  'decided' => '等待的决定已无法读取',
  _ => '等待的前置条件已无法读取',
};

/// 依賴滿足狀態文字（協議第 15 節：等自己的工作寫「不计入」，前置已取消寫「前置已取消」，未知寫「关联未知」）。
String flowDependencyStatusLabel(bool? satisfied, {String? beforeState, bool selfDependency = false}) {
  if (selfDependency) return '不计入';
  if (satisfied == true) return '已满足';
  if (satisfied == false) return beforeState == 'cancelled' ? '前置已取消' : '未满足';
  return '关联未知';
}

/// 依賴單端（`before` 或 `after`）的解析結果：顯示名稱一律照 `before`/`beforeRef`（或 `after`/`afterRef`），
/// 畫圖與點擊定位一律照核心給的 `beforeAnchor`/`afterAnchor`（`anchor == null` 時不做成連結）。
typedef FlowDependencyEndInfo = ({
  String label,
  String? anchorId,
  String? anchorNodeId,
  String? anchorWaitId,
  String? targetRequirementId,
  bool unknown,
  bool outsideSnapshot,
});

String _formatOutsideRef(String ref) {
  if (ref.startsWith('task:')) return ref.substring('task:'.length);
  if (ref.startsWith('step:')) return ref.substring('step:'.length);
  if (ref.startsWith('requirement:')) return ref.substring('requirement:'.length);
  if (ref.startsWith('wait:')) return ref.substring('wait:'.length);
  return ref;
}

/// 判斷此等待是否允許在流程頁直接選擇提交（協議第 4、11、17 節）：
/// 只有 `decisions == 'sharedWait'`、共同等待開著、帶有 `resolveWait` 動作與版本號且至少有一個具 ID 的選項才可提交；
/// 提問卡、審批、看守、受阻與 `decisions == 'locate'` 一律只定位。
bool flowWaitCanResolveOnPage(FlowSnapshot snapshot, FlowWait wait) {
  if (!snapshot.capabilities.canResolveSharedWait) return false;
  if (!wait.isShared || wait.state != 'open') return false;
  final action = wait.action;
  if (action == null || !action.isResolveWait) return false;
  if (wait.effectiveRevision == null) return false;
  return wait.options.any((o) => o.id != null && o.id!.isNotEmpty && o.label.isNotEmpty);
}

/// 共同等待影響目標（直接或間接）的畫面呈現與定位資訊。
typedef FlowWaitTargetInfo = ({
  String label,
  String shortLabel,
  String? nodeId,
  String? requirementId,
  bool outsideSnapshot,
  List<String> via,
});

FlowWaitTargetInfo flowWaitTargetInfo(FlowSnapshot snapshot, FlowWaitTarget target) {
  final reqId = target.requirementId;
  final nodeId = target.nodeId;
  if (nodeId != null && nodeId.isNotEmpty) {
    final resolved = flowResolveNodeLabel(snapshot, nodeId);
    final prefix = (reqId != null && reqId.isNotEmpty && !resolved.label.startsWith(reqId)) ? '$reqId · ' : '';
    final shortPrefix = (reqId != null && reqId.isNotEmpty && !resolved.shortLabel.startsWith(reqId))
        ? '$reqId · '
        : '';
    return (
      label: '$prefix${resolved.label}',
      shortLabel: '$shortPrefix${resolved.shortLabel}',
      nodeId: resolved.inSnapshot ? nodeId : null,
      requirementId: (reqId != null && snapshot.requirementById(reqId) != null) ? reqId : null,
      outsideSnapshot: !resolved.inSnapshot,
      via: target.via,
    );
  }
  if (reqId != null && reqId.isNotEmpty) {
    final openReq = snapshot.requirementById(reqId);
    if (openReq != null) {
      final title = openReq.title.isNotEmpty ? '${openReq.id} ${openReq.title}' : openReq.id;
      return (
        label: title,
        shortLabel: openReq.id,
        nodeId: null,
        requirementId: openReq.id,
        outsideSnapshot: false,
        via: target.via,
      );
    }
    final endedReq = snapshot.endedRequirementById(reqId);
    if (endedReq != null) {
      final title = endedReq.title.isNotEmpty ? '${endedReq.id} ${endedReq.title}（已结束）' : '${endedReq.id}（已结束）';
      return (
        label: title,
        shortLabel: '${endedReq.id}（已结束）',
        nodeId: null,
        requirementId: null,
        outsideSnapshot: true,
        via: target.via,
      );
    }
  }
  final ref = target.targetRef;
  if (ref != null && ref.isNotEmpty) {
    if (ref.startsWith('requirement:')) {
      final rid = ref.substring('requirement:'.length);
      final openReq = snapshot.requirementById(rid);
      if (openReq != null) {
        final title = openReq.title.isNotEmpty ? '${openReq.id} ${openReq.title}' : openReq.id;
        return (
          label: title,
          shortLabel: openReq.id,
          nodeId: null,
          requirementId: openReq.id,
          outsideSnapshot: false,
          via: target.via,
        );
      }
      final endedReq = snapshot.endedRequirementById(rid);
      if (endedReq != null) {
        final title = endedReq.title.isNotEmpty ? '${endedReq.id} ${endedReq.title}（已结束）' : '${endedReq.id}（已结束）';
        return (
          label: title,
          shortLabel: '${endedReq.id}（已结束）',
          nodeId: null,
          requirementId: null,
          outsideSnapshot: true,
          via: target.via,
        );
      }
    }
    final clean = _formatOutsideRef(ref);
    return (
      label: '$clean（不在当前快照）',
      shortLabel: clean,
      nodeId: null,
      requirementId: null,
      outsideSnapshot: true,
      via: target.via,
    );
  }
  return (label: '关联未知', shortLabel: '关联未知', nodeId: null, requirementId: null, outsideSnapshot: true, via: target.via);
}

FlowDependencyEndInfo flowDependencyEndInfo(
  FlowSnapshot snapshot, {
  String? id,
  String? anchor,
  String? ref,
  String? requirementId,
  String? state,
}) {
  // 1) 顯示文字一律照 id / ref（步驟畫在任務上時，清單與提示仍寫步驟；共同等待寫編號如 D1；兩者皆為 null 寫「关联未知」）。
  late final String label;
  var unknown = false;
  if (id != null && id.isNotEmpty) {
    if (id.startsWith('requirement:')) {
      final rid = id.substring('requirement:'.length);
      final openReq = snapshot.requirementById(rid);
      if (openReq != null) {
        label = openReq.title.isNotEmpty ? '${openReq.id} ${openReq.title}' : openReq.id;
      } else {
        final endedReq = snapshot.endedRequirementById(rid);
        if (endedReq != null) {
          label = endedReq.title.isNotEmpty ? '${endedReq.id} ${endedReq.title}（已结束）' : '${endedReq.id}（已结束）';
        } else {
          label = '$rid（不在当前快照）';
        }
      }
    } else if (snapshot.waitById(id) case final wait?) {
      label = wait.isShared ? wait.shortId : wait.displayLabel;
    } else if (id.startsWith('wait:')) {
      final clean = _formatOutsideRef(id);
      label = (state == 'resolved' || state == 'cancelled') ? clean : '$clean（不在当前快照）';
    } else if (snapshot.nodeById(id) != null) {
      label = flowResolveNodeLabel(snapshot, id).label;
    } else {
      label = '${_formatOutsideRef(id)}（不在当前快照）';
    }
  } else if (ref != null && ref.isNotEmpty) {
    final clean = _formatOutsideRef(ref);
    final isSettledWait = ref.startsWith('wait:') && (state == 'resolved' || state == 'cancelled');
    label = (anchor != null && anchor.isNotEmpty) || isSettledWait ? clean : '$clean（不在当前快照）';
  } else {
    label = '关联未知';
    unknown = true;
  }

  // 2) 落點與點擊目標一律照核心給的 anchor（beforeAnchor / afterAnchor）；anchor 為 null 時不畫節點、不做成連結。
  final hasAnchor = anchor != null && anchor.isNotEmpty;
  if (!hasAnchor) {
    return (
      label: label,
      anchorId: null,
      anchorNodeId: null,
      anchorWaitId: null,
      targetRequirementId: null,
      unknown: unknown,
      outsideSnapshot: !unknown,
    );
  }
  if (anchor.startsWith('wait:')) {
    final openWait = snapshot.waitById(anchor);
    return (
      label: label,
      anchorId: anchor,
      anchorNodeId: null,
      anchorWaitId: openWait?.id,
      targetRequirementId: null,
      unknown: unknown,
      outsideSnapshot: openWait == null,
    );
  }
  if (anchor.startsWith('requirement:')) {
    final rid = anchor.substring('requirement:'.length);
    final openReq = snapshot.requirementById(rid);
    return (
      label: label,
      anchorId: anchor,
      anchorNodeId: null,
      anchorWaitId: null,
      targetRequirementId: openReq?.id,
      unknown: unknown,
      outsideSnapshot: openReq == null,
    );
  }
  final anchorNode = snapshot.nodeById(anchor);
  final reqCandidate = (requirementId != null && requirementId.isNotEmpty) ? requirementId : anchorNode?.requirementId;
  final targetReq = (anchorNode != null && reqCandidate != null && snapshot.requirementById(reqCandidate) != null)
      ? reqCandidate
      : null;
  return (
    label: label,
    anchorId: anchor,
    anchorNodeId: anchorNode != null ? anchor : null,
    anchorWaitId: null,
    targetRequirementId: targetReq,
    unknown: unknown,
    outsideSnapshot: anchorNode == null,
  );
}

/// 階段格內節點記錄的非空原名清單（僅取 `stageSource == 'explicit'` 且未取消節點的原名，去重、維持節點順序，例如「调研」；
/// 排除驗證節點以 `stageSource == 'derived'` 帶上的驗證項目名稱與已取消任務的舊原名）。
List<String> flowStageCustomNames(FlowStageCell cell, FlowSnapshot snapshot) {
  final seen = <String>{};
  final out = <String>[];
  for (final nid in cell.nodes) {
    final node = snapshot.nodeById(nid);
    if (node == null || node.stageSource != 'explicit' || node.state == 'cancelled') continue;
    final raw = node.stageName?.trim();
    if (raw != null && raw.isNotEmpty && seen.add(raw)) {
      out.add(raw);
    }
  }
  return out;
}

/// 階段格內的計畫步驟節點清單（照欄內既有節點順序取出）。
List<FlowNode> flowStageSteps(FlowStageCell cell, FlowSnapshot snapshot) {
  final steps = <FlowNode>[];
  for (final nid in cell.nodes) {
    final node = snapshot.nodeById(nid);
    if (node != null && node.isStep) steps.add(node);
  }
  return steps;
}

/// 需求「下一步」步驟解析結果（協議第 8.3 節：`requirements[].next` 節點清單）。
List<({String id, String label, String stageLabel, FlowNode? node})> flowRequirementNextSteps(
  FlowRequirement req,
  FlowSnapshot snapshot,
) {
  final out = <({String id, String label, String stageLabel, FlowNode? node})>[];
  for (final nid in req.next) {
    final node = snapshot.nodeById(nid);
    if (node != null) {
      final stageLabel = (node.stageName != null && node.stageName!.trim().isNotEmpty)
          ? node.stageName!.trim()
          : flowStageTitle(node.stage, derived: snapshot.capabilities.stagesDerived);
      final code = node.stepId ?? node.taskCode;
      final title = node.displayTitle;
      final label = (code != null && code.isNotEmpty && !title.startsWith(code)) ? '$code $title' : title;
      out.add((id: nid, label: label, stageLabel: stageLabel, node: node));
    } else {
      out.add((id: nid, label: _formatOutsideRef(nid), stageLabel: '', node: null));
    }
  }
  return out;
}

/// 收合列與展開區共用的「下一步」簡明文字；沒有計畫步驟時回傳 `null`（展開區改寫「下一步：未记录」）。
String? flowRequirementNextText(FlowRequirement req, FlowSnapshot snapshot) {
  final steps = flowRequirementNextSteps(req, snapshot);
  if (steps.isEmpty) return null;
  final first = steps.first;
  final head = first.stageLabel.isNotEmpty ? '${first.stageLabel} · ${first.label}' : first.label;
  return steps.length > 1 ? '$head（共 ${steps.length} 步）' : head;
}

/// 依需求結構欄位（attention、stages、batches、rework、counts）組合簡明狀態摘要句（取代草案 `headline`，不推斷未記錄事項）。
String flowRequirementSummaryLine(FlowRequirement req, FlowSnapshot snapshot) {
  final parts = <String>[];
  final verifyCell = req.stageOf(FlowStageKey.verify);
  final reviewCell = req.stageOf(FlowStageKey.review);

  if (req.waitIds.isNotEmpty) {
    final firstWait = snapshot.waitById(req.waitIds.first);
    if (firstWait != null && firstWait.reason.isNotEmpty) {
      parts.add(firstWait.reason);
    }
  }
  if (verifyCell.state == 'failed') {
    parts.add(verifyCell.failed > 0 ? '整合验证 ${verifyCell.failed} 项未通过' : '整合验证未通过');
  } else if (verifyCell.state == 'running') {
    parts.add('整合验证运行中');
  } else if (verifyCell.state == 'interrupted') {
    parts.add('整合验证已中断');
  } else if (verifyCell.state == 'expired') {
    parts.add('验证记录已清除');
  } else if (snapshot.capabilities.verifyBatchRound &&
      verifyCell.state == 'notStarted' &&
      req.batches.any((b) => b.home && b.status == 'integrating')) {
    parts.add('本轮整合验证尚未启动');
  }

  if (reviewCell.state == 'rework') {
    parts.add('审查要求修改（${reviewCell.rework} 个分支）');
  } else if (reviewCell.state == 'partial') {
    final segs = <String>[
      if (reviewCell.passed > 0) '${reviewCell.passed} 通过',
      if (reviewCell.rework > 0) '${reviewCell.rework} 返工',
      if (reviewCell.notReviewed > 0) '${reviewCell.notReviewed} 未审',
    ];
    if (segs.isNotEmpty) parts.add('审查：${segs.join(' / ')}');
  }

  if (req.rework.reworks > 0) {
    parts.add('返工 ${req.rework.reworks} 次');
  }
  if (req.rework.retries > 0) {
    parts.add('重试 ${req.rework.retries} 次');
  }
  if (parts.isEmpty) {
    final currentBatches = req.batches.where((b) => b.current).toList();
    if (currentBatches.isNotEmpty) {
      final b = currentBatches.first;
      parts.add('${b.id}${b.title.isNotEmpty ? ' ${b.title}' : ''} · ${flowBatchStatusLabel(b.status)}');
    } else if (req.counts.tasks > 0) {
      parts.add('共 ${req.counts.tasks} 项任务（进行 ${req.counts.open} / 完成 ${req.counts.done}）');
    }
  }
  return parts.join(' · ');
}

// ── 簡體中文書面語狀態標籤（嚴禁偽進度百分比、嚴禁口語化） ──

String flowBatchStatusLabel(String status) => switch (status) {
  'running' => '进行中',
  'integrating' => '整合中',
  'merged' => '已合入',
  'cancelled' => '已取消',
  _ => status,
};

String flowAttentionLabel(String attention) => switch (attention) {
  'userPending' => '待决定',
  'failed' => '验证失败',
  'blocked' => '受阻',
  'running' => '执行中',
  'queued' => '排队中',
  'undispatched' => '未派发',
  'settled' => '任务已完成，待关闭',
  'ended' => '已结束',
  _ => '未知',
};

String flowStateReasonLabel(String? reason) => switch (reason) {
  'awaitingApproval' => '等待批准',
  'waitingResource' => '等待资源',
  'startFailed' => '启动失败',
  'delivered' => '已送达',
  'memberQueue' => '成员队列中',
  'notDelivered' => '尚未送达',
  'noAttempt' => '尚无执行记录',
  'notWritten' => '尚未写入终端',
  'notConfirmed' => '尚未确认收到',
  'concluded' => '本轮已结束',
  'memberUnknown' => '成员未识别',
  'notTurnTask' => '成员正处理其他任务',
  'cliWaiting' => '等待回应',
  'cliUnknown' => '状态尚未同步',
  'cliIdle' => '成员空闲',
  'cliStopped' => '会话未运行',
  'task' => '已关联任务',
  'taskUnknown' => '关联未知',
  'sharedWait' => '等待决定',
  _ => '',
};

String flowNodeStateLabel(FlowNode node) => switch (node.state) {
  'running' => '执行中',
  'planned' => '已计划',
  'notApplicable' => '不适用',
  'partial' => '部分完成',
  'queued' => switch (node.stateReason) {
    'waitingResource' => '等待资源',
    'startFailed' => '启动失败',
    _ => '排队中',
  },
  'assigned' => switch (node.stateReason) {
    'delivered' => '已送达',
    'noAttempt' => '已分配 · 尚无执行记录',
    'notWritten' => '已分配 · 尚未写入终端',
    'notConfirmed' => '已分配 · 尚未确认收到',
    'concluded' => '已分配 · 本轮已结束',
    'notTurnTask' => '已分配 · 正处理其他任务',
    'cliIdle' => '已分配 · 成员空闲',
    'cliStopped' => '已分配 · 会话未运行',
    _ => '已分配',
  },
  'waiting' => switch (node.stateReason) {
    'awaitingApproval' => '等待批准',
    'sharedWait' => '等待决定',
    _ => '等待中',
  },
  'blocked' => '受阻',
  'failed' => node.failedTests.isNotEmpty ? '${node.failedTests.length} 项失败' : '失败',
  'interrupted' => '已中断',
  'done' => switch (node.kind) {
    'review' => node.verdict == 'rework' ? '要求修改' : '审查通过',
    'verify' => '已通过',
    'merge' => '已合入',
    _ => '已完成',
  },
  'cancelled' => '已取消',
  'unknown' => node.stateReason == 'taskUnknown' ? '关联未知' : '未知',
  _ => '未知',
};

bool _cellHasNodeKind(FlowStageCell cell, FlowRequirement req, String kind) =>
    cell.nodes.any((nid) => req.nodeById(nid)?.kind == kind);

/// 階段儲存格簡明狀態文字（搭配圖示顯示，不畫偽進度百分比，嚴格對齊協議第 8.3、8.4 節）。
/// [compact] 為真時對審查部分通過使用較短文案（如「2 过 · 6 未审」），避免 1280 寬下截斷數字。
String flowStageCellText(FlowStageCell cell, FlowRequirement req, FlowStageKey stage, {bool compact = false}) {
  if (cell.label != null && cell.label!.isNotEmpty) {
    return cell.label!;
  }
  switch (cell.state) {
    case 'notRecorded':
      return '未记录';
    case 'notApplicable':
      return '不适用';
    case 'planned':
      return '已计划';
    case 'none':
      return '无';
    case 'notStarted':
      return '尚未启动';
    case 'expired':
      return '记录已清除';
    case 'passed':
      return '已通过';
    case 'interrupted':
      return '已中断';
    case 'incomplete':
      return '未完成';
    case 'pending':
      if (stage == FlowStageKey.review && cell.notReviewed > 0) return '待审 (${cell.notReviewed})';
      return '待处理';
    case 'rework':
      return cell.rework > 0 ? '要求修改 (${cell.rework})' : '要求修改';
    case 'running':
      final runningCount = [
        for (final nid in cell.nodes)
          if (req.nodeById(nid)?.state == 'running') nid,
      ].length;
      if (stage == FlowStageKey.verify) return '验证中';
      return runningCount > 1 ? '执行中 ($runningCount)' : '执行中';
    case 'partial':
      if (stage == FlowStageKey.review) {
        final passUnit = compact ? '过' : '通过';
        final reworkUnit = compact ? '返' : '返工';
        final parts = <String>[
          if (cell.passed > 0) '${cell.passed} $passUnit',
          if (cell.rework > 0) '${cell.rework} $reworkUnit',
          if (cell.notReviewed > 0) '${cell.notReviewed} 未审',
        ];
        if (parts.isNotEmpty) return parts.join(' · ');
        return _cellHasNodeKind(cell, req, 'review') ? '部分通过' : '部分完成';
      }
      if (stage == FlowStageKey.deliver) {
        return _cellHasNodeKind(cell, req, 'merge') ? '部分合入' : '部分完成';
      }
      return '部分完成';
    case 'queued':
      return '排队中';
    case 'assigned':
      // 只有明確為 delivered 才寫「已送达」，其餘泛稱「已分配」。
      final allDelivered =
          cell.nodes.isNotEmpty && cell.nodes.every((nid) => req.nodeById(nid)?.stateReason == 'delivered');
      return allDelivered ? '已送达' : '已分配';
    case 'waiting':
      return '等待中';
    case 'blocked':
      return '受阻';
    case 'failed':
      if (cell.failed > 0) return '${cell.failed} 项失败';
      final node = cell.nodes.isEmpty ? null : req.nodeById(cell.nodes.first);
      if (node != null && node.failedTests.isNotEmpty) return '${node.failedTests.length} 项失败';
      return '验证失败';
    case 'done':
      if (stage == FlowStageKey.review) {
        return _cellHasNodeKind(cell, req, 'review') ? '全部通过' : '已完成';
      }
      if (stage == FlowStageKey.deliver) {
        return _cellHasNodeKind(cell, req, 'merge') ? '已合入' : '已完成';
      }
      return '已完成';
    case 'cancelled':
      return '已取消';
    case 'unknown':
      return '未知';
    default:
      return '未知';
  }
}

/// 返工輪次與重試說明（協議第 9.1 節、O5）：重試不增加輪次；返工來源編號優先讀 `reworkOfCode`；
/// 斷鏈時顯示 `roundAtLeast`；輪次未知時寫「返工轮次未知」，不自行推斷為第 2 輪。
/// 驗證節點（`verify`）的 `round` 是批次整合輪次而非返工輪次，這裡只處理任務節點。
String? flowReworkSummary(FlowNode node) {
  if (node.kind != 'task') return null;
  final parts = <String>[];
  String? fallbackCode;
  if (node.reworkOf != null && node.reworkOf!.isNotEmpty) {
    final stripped = node.reworkOf!.replaceFirst('task:', '');
    final hash = stripped.indexOf('#');
    fallbackCode = hash > 0 ? stripped.substring(0, hash) : stripped;
  }
  final sourceCode = (node.reworkOfCode != null && node.reworkOfCode!.isNotEmpty) ? node.reworkOfCode! : fallbackCode;
  if (node.round == null && node.roundAtLeast != null) {
    final suffix = sourceCode != null ? '（源自 $sourceCode）' : (node.reworkSource == 'unknown' ? '（返工来源未知）' : '');
    parts.add('至少第 ${node.roundAtLeast} 轮$suffix');
  } else if (node.round != null && node.round! >= 2) {
    final round = node.round!;
    final reworks = round - 1;
    final src = sourceCode != null ? '（源自 $sourceCode）' : (node.reworkSource == 'unknown' ? '（来源未知）' : '');
    parts.add('第 $round 轮，返工 $reworks 次$src');
  } else if (sourceCode != null ||
      node.reworkSource == 'recorded' ||
      node.reworkSource == 'outsideSnapshot' ||
      node.reworkSource == 'unknown') {
    final src = sourceCode != null ? '（源自 $sourceCode）' : (node.reworkSource == 'unknown' ? '（来源未知）' : '');
    parts.add('返工轮次未知$src');
  }
  if (node.retries > 0) {
    parts.add('重试 ${node.retries} 次');
  }
  return parts.isEmpty ? null : parts.join(' · ');
}

/// 等待時長簡明文字。
String flowWaitDurationText(int? sinceMs, int nowMs) {
  if (sinceMs == null || sinceMs <= 0) return '等待中';
  final diffSec = math.max(0, (nowMs - sinceMs) ~/ 1000);
  if (diffSec < 60) return '已等待不足 1 分钟';
  final mins = diffSec ~/ 60;
  if (mins < 60) return '已等待 $mins 分钟';
  final hours = mins ~/ 60;
  final remMins = mins % 60;
  if (hours < 24) return remMins > 0 ? '已等待 $hours 小时 $remMins 分钟' : '已等待 $hours 小时';
  final days = hours ~/ 24;
  return '已等待 $days 天';
}

/// 階段儲存格是否處於「等你決定／等你回應」狀態（嚴格遵守 The Amber Is Attention Rule）。
bool flowNodeWaitingOnUser(FlowNode node) =>
    node.state == 'waiting' &&
    (node.stateReason == 'awaitingApproval' || node.stateReason == 'cliWaiting' || node.stateReason == 'sharedWait');

/// 階段儲存格是否對應「等你」狀態（僅當該格為 `waiting` 且節點為 `awaitingApproval`／`cliWaiting` 時為真）。
bool flowStageCellWaitingOnUser(FlowStageCell cell, FlowSnapshot snapshot) {
  if (cell.state != 'waiting' || cell.nodes.isEmpty) return false;
  for (final nid in cell.nodes) {
    final node = snapshot.nodeById(nid);
    if (node != null && flowNodeWaitingOnUser(node)) return true;
  }
  return false;
}

/// 方案 2：`stages` 為 `derived` 且全部開放需求的「方案」「开发」皆未記錄時，收窄合併這兩欄以減少大片空白；
/// 一旦 `stages == 'explicit'` 或任一需求已有「方案／开发」記錄，自動恢復完整欄位。
bool flowShouldCollapseEmptyStages(FlowSnapshot snapshot) {
  if (!snapshot.capabilities.stagesDerived || snapshot.requirements.isEmpty) return false;
  for (final req in snapshot.requirements) {
    final plan = req.stageOf(FlowStageKey.plan);
    final dev = req.stageOf(FlowStageKey.develop);
    if (plan.state != 'notRecorded' || plan.nodes.isNotEmpty) return false;
    if (dev.state != 'notRecorded' || dev.nodes.isNotEmpty) return false;
  }
  return true;
}

/// 手機卡片收合態僅展示有實質狀態的階段膠囊（含 `planned`、`partial`、進行中、完成，以及已掛上步驟或任務節點的 `notStarted`），
/// 其餘「未记录／空尚未启动／不适用／无」於展開明細中交代。
bool flowStageSubstantiveForMobile(FlowStageCell cell) {
  if (cell.state == 'notRecorded' || cell.state == 'notApplicable' || cell.state == 'none') {
    return false;
  }
  if (cell.state == 'notStarted') {
    return cell.nodes.isNotEmpty;
  }
  return true;
}

/// 計算流程頁摘要旁「另有 N 项异常，见「团队动态」›」的筆數：
/// - 傳入狀態列待處理清單 [teamPendingItems] 時，扣除已併入流程「待你决定」的同一審批（`approvalId` 相同）、同一看守事故
///   （`incidentId` 相同）或同一會話的使用者等待／`awaitingApproval`／`awaitingAnswer` 看守事故，避免同一件事被算成兩項；
/// - 未傳入清單（例如單元測試只傳 [teamPendingCount]）時退回 `max(0, teamPendingCount - userPendingItems)`。
int flowOtherPendingCount({
  required FlowSnapshot snapshot,
  required FlowComputedStats stats,
  List<TeamPendingItem>? teamPendingItems,
  int? teamPendingCount,
}) {
  if (teamPendingItems != null) {
    final userWaits = snapshot.waits.where((w) => w.userPending && w.state == 'open').toList();
    final waitApprovalIds = <String>{
      for (final w in userWaits)
        if (w.sourceApprovalId != null && w.sourceApprovalId!.isNotEmpty) w.sourceApprovalId!,
    };
    final waitIncidentIds = <String>{
      for (final w in userWaits)
        if (w.sourceIncidentId != null && w.sourceIncidentId!.isNotEmpty) w.sourceIncidentId!,
    };
    final waitSessions = <String>{
      for (final w in userWaits)
        if (!w.isShared) ...[
          if (w.sourceSessionId != null && w.sourceSessionId!.isNotEmpty) w.sourceSessionId!,
          if (w.action?.sessionId != null && w.action!.sessionId!.isNotEmpty) w.action!.sessionId!,
        ],
    };
    var other = 0;
    for (final item in teamPendingItems) {
      final itemApprovalId = item.approval?.id ?? item.event?.approvalId ?? item.attention?.approvalId;
      if (itemApprovalId != null && itemApprovalId.isNotEmpty && waitApprovalIds.contains(itemApprovalId)) {
        continue;
      }
      final itemIncidentId = item.attention?.id;
      if (itemIncidentId != null && itemIncidentId.isNotEmpty && waitIncidentIds.contains(itemIncidentId)) {
        continue;
      }
      final sid = item.sessionId;
      if (sid != null && sid.isNotEmpty && waitSessions.contains(sid)) {
        final isUserWaitDuplicate =
            item.kind == TeamPendingKind.approval ||
            item.kind == TeamPendingKind.sessionApproval ||
            item.kind == TeamPendingKind.startupTrust ||
            item.kind == TeamPendingKind.startupHooks ||
            item.kind == TeamPendingKind.startupChoice ||
            item.kind == TeamPendingKind.terminalWaiting ||
            (item.kind == TeamPendingKind.watchdog &&
                (item.attention?.kind == 'awaitingApproval' || item.attention?.kind == 'awaitingAnswer'));
        if (isUserWaitDuplicate) continue;
      }
      other++;
    }
    return other;
  }
  if (teamPendingCount != null && teamPendingCount > stats.userPendingItems) {
    return teamPendingCount - stats.userPendingItems;
  }
  return 0;
}

/// 受阻等待對象分類文案（協議第 19 節，僅 `capabilities.blockedReasons` 為真時使用）。
String flowBlockedWaitingOnLabel(String? waitingOn) => switch (waitingOn?.trim().toLowerCase()) {
  'user' => '等待用户',
  'leader' => '等待统筹',
  'member' => '等待其他成员',
  'external' => '等待外部条件',
  'resource' => '等待资源',
  _ => '原因未分类',
};

/// 審查任務的審查對象顯示與定位資訊（協議第 18 節，僅 `capabilities.reviewTargets` 為真時啟用）。
typedef FlowReviewTargetInfo = ({String label, String? code, String? targetNodeId, bool unknown, bool outsideSnapshot});

FlowReviewTargetInfo? flowReviewTargetInfo(FlowSnapshot snapshot, FlowNode node) {
  if (!snapshot.capabilities.reviewTargets || !node.hasReviewTarget) return null;
  if (node.reviewTargetSource == 'unknown') {
    return (label: '审查：关联未知', code: null, targetNodeId: null, unknown: true, outsideSnapshot: false);
  }
  final targetId = node.reviewOf;
  String? fallbackCode;
  if (targetId != null && targetId.isNotEmpty) {
    final stripped = targetId.replaceFirst('task:', '');
    final hash = stripped.indexOf('#');
    fallbackCode = hash > 0 ? stripped.substring(0, hash) : stripped;
  }
  final code = (node.reviewOfCode != null && node.reviewOfCode!.isNotEmpty) ? node.reviewOfCode! : fallbackCode;
  if (node.reviewTargetSource == 'outsideSnapshot' || targetId == null || targetId.isEmpty) {
    if (code != null && code.isNotEmpty) {
      return (label: '审查 $code', code: code, targetNodeId: null, unknown: false, outsideSnapshot: true);
    }
    return (label: '审查：关联未知', code: null, targetNodeId: null, unknown: true, outsideSnapshot: false);
  }
  final inSnap = snapshot.nodeById(targetId) != null;
  final displayCode = (code != null && code.isNotEmpty) ? code : _formatOutsideRef(targetId);
  return (
    label: '审查 $displayCode',
    code: displayCode,
    targetNodeId: inSnap ? targetId : null,
    unknown: false,
    outsideSnapshot: !inSnap,
  );
}

/// 階段格活躍負責人資料（供「当前任务」「开发」與「审查」欄展示成員、任務編號、審查對象與狀態）。
typedef FlowStageActor = ({
  String nodeId,
  String memberName,
  String? agent,
  String? taskCode,
  String? reviewTargetLabel,
  bool running,
  String state,
  String? stateReason,
});

/// 從階段格節點取出活躍負責人與任務編號，優先列執行中／等待／受阻／啟動失敗節點，並附帶狀態與審查對象供介面區分。
List<FlowStageActor> flowStageActors(FlowStageCell cell, FlowSnapshot snapshot) {
  final nodes = <FlowNode>[];
  for (final nid in cell.nodes) {
    final node = snapshot.nodeById(nid);
    if (node != null) nodes.add(node);
  }
  int prio(FlowNode n) => switch (n.state) {
    'running' => 0,
    'waiting' => 1,
    'blocked' || 'failed' => 2,
    'queued' when n.stateReason == 'startFailed' => 2,
    'queued' || 'assigned' => 3,
    _ => 4,
  };
  nodes.sort((a, b) => prio(a).compareTo(prio(b)));
  final seen = <String>{};
  final out = <FlowStageActor>[];
  for (final n in nodes) {
    final owner = n.owner;
    if (owner == null || owner.name.isEmpty) continue;
    final key = owner.memberId.isNotEmpty ? '${owner.memberId}:${n.taskCode ?? n.id}' : '${owner.name}:${n.id}';
    if (!seen.add(key)) continue;
    final agent = owner.agent ?? snapshot.memberById(owner.memberId)?.agent;
    final reviewInfo = flowReviewTargetInfo(snapshot, n);
    out.add((
      nodeId: n.id,
      memberName: owner.name,
      agent: agent,
      taskCode: n.taskCode,
      reviewTargetLabel: reviewInfo?.label,
      running: n.state == 'running',
      state: n.state,
      stateReason: n.stateReason,
    ));
  }
  return out;
}

/// 方案 4：分支審查結果固定簡體中文文案。
String flowBranchStateLabel(String state) => switch (state) {
  'passed' => '通过',
  'rework' => '要求修改',
  'notReviewed' => '未审',
  _ => '未知',
};

/// 方案 4 & 核心複查第 3 點：照整份 [FlowSnapshot] 查表解析節點顯示名稱；不在快照內時明確標出「不在当前快照」，不略過。
({String label, String shortLabel, FlowNode? node, bool inSnapshot}) flowResolveNodeLabel(
  FlowSnapshot snapshot,
  String nodeId,
) {
  final node = snapshot.nodeById(nodeId);
  if (node == null) {
    final text = nodeId.isNotEmpty ? '$nodeId（不在当前快照）' : '不在当前快照';
    return (label: text, shortLabel: text, node: null, inSnapshot: false);
  }
  final code = node.isStep ? (node.stepId ?? node.taskCode) : (node.taskCode ?? node.stepId);
  final short = (code != null && code.isNotEmpty) ? code : node.displayTitle;
  final detailTitle = (node.title != null && node.title!.trim().isNotEmpty)
      ? node.title!.trim()
      : (node.name != null && node.name!.trim().isNotEmpty ? node.name!.trim() : null);
  final full = (code != null && code.isNotEmpty && detailTitle != null) ? '$code $detailTitle' : node.displayTitle;
  return (label: full, shortLabel: short, node: node, inSnapshot: true);
}

/// 方案 1：區分「真正讀取失敗的缺口」（進頂部橫幅）與「常規結構缺口」（收進「数据说明」按鈕）。
List<String> flowReadErrorGapNotes(FlowSnapshot snapshot) {
  final notes = <String>[];
  for (final gap in snapshot.gaps) {
    switch (gap.code) {
      case 'verifyReadFailed':
        notes.add('验证状态读取失败');
      case 'watchdogReadFailed':
        notes.add('看守状态读取失败');
      case 'membersReadFailed':
        notes.add('成员运行状态读取失败');
    }
  }
  return notes;
}

/// 方案 1：常規結構缺口說明（如依賴未記錄、未標註階段等），收在「数据说明」按需檢視，不常駐佔位。
List<String> flowStructuralGapNotes(FlowSnapshot snapshot) {
  final notes = <String>[];
  if (!snapshot.capabilities.explicitDependencies) {
    notes.add('依赖未记录，展开后按批次分组');
  }
  for (final gap in snapshot.gaps) {
    switch (gap.code) {
      case 'legacyTasksWithoutRequirement':
        notes.add('${gap.count} 项未归属任务未记录所属需求');
      case 'taskInEndedRequirement':
        notes.add('${gap.count} 项未结束任务所属需求已结束');
      case 'stageNotRecorded':
        notes.add('${gap.count} 项任务未标注阶段');
      case 'batchRequirementMismatch':
        notes.add('${gap.count} 项任务的批次与需求不一致');
      case 'verifyRecordExpired':
        notes.add('${gap.count} 个批次的验证记录可能已清除');
      case 'verifyRowUnreadable':
        notes.add('${gap.count} 条验证记录无法解析');
      case 'unknownReference':
        notes.add('${gap.count} 处关联引用指向未知目标');
      case 'selfDependency':
        notes.add('${gap.count} 条依赖等待自身工作');
      case 'verifyReadFailed':
      case 'watchdogReadFailed':
      case 'membersReadFailed':
        break;
      default:
        debugPrint('[team-flow] unknown gap code: ${gap.code} (count=${gap.count})');
        if (!notes.contains('部分记录不完整')) notes.add('部分记录不完整');
    }
  }
  if (snapshot.droppedRecords > 0 && !notes.contains('部分记录不完整')) {
    notes.add('部分记录不完整');
  }
  if (!snapshot.complete && notes.isEmpty && flowReadErrorGapNotes(snapshot).isEmpty) {
    notes.add('快照数据不完整，部分内容可能未加载');
  }
  return notes;
}

/// 依快照 `capabilities` 與 `gaps` 產生全部資料缺口提示（相容舊呼叫端）。
List<String> flowGapNotes(FlowSnapshot snapshot) => [
  ...flowReadErrorGapNotes(snapshot),
  ...flowStructuralGapNotes(snapshot),
];

/// 按批次與輪次比對驗證時（`capabilities.verifyMatch == 'batchRound'`），整合驗證格的本輪與歷史補充摘要。
/// 本輪數字僅取自當前輪次，`historyCount` 獨立呈現、絕不計入通過或失敗。
class FlowVerifyCellMeta {
  const FlowVerifyCellMeta({
    this.round,
    this.passed = 0,
    this.total = 0,
    this.failed = 0,
    this.historyCount = 0,
    this.integratingWithoutVerify = false,
  });

  final int? round;
  final int passed;
  final int total;
  final int failed;
  final int historyCount;
  final bool integratingWithoutVerify;

  String? get roundLabel => (round != null && round! > 0) ? '第 $round 轮' : null;

  String? get subLabel {
    final parts = <String>[
      ?roundLabel,
      if (total > 0) '$passed/$total${failed > 0 ? '（$failed 失败）' : ''}',
      if (historyCount > 0) '历史 $historyCount',
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  String? get semanticLabel {
    final parts = <String>[
      ?roundLabel,
      if (total > 0) '本轮 $passed/$total 通过${failed > 0 ? '，$failed 项失败' : ''}',
      if (historyCount > 0) '另有 $historyCount 条历史验证',
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }
}

/// 取得需求在 `batchRound` 驗證模式下的本輪輪次、本輪計數與歷史筆數；未啟用 `batchRound` 時回傳 `null`。
FlowVerifyCellMeta? flowVerifyCellMeta(FlowRequirement req, FlowSnapshot snapshot) {
  if (!snapshot.capabilities.verifyBatchRound) return null;
  final homeBatches = [
    for (final b in req.batches)
      if (b.home && b.verify != null && b.verify!.isBatchRound) b,
  ];
  if (homeBatches.isEmpty) return null;
  var historyCount = 0;
  for (final b in homeBatches) {
    historyCount += b.verify!.history.length;
  }
  FlowBatch primary = homeBatches.last;
  for (final b in homeBatches) {
    if (b.current && b.status == 'integrating') {
      primary = b;
      break;
    }
  }
  if (!(primary.current && primary.status == 'integrating')) {
    for (final b in homeBatches) {
      if (b.current) {
        primary = b;
        break;
      }
    }
  }
  final v = primary.verify!;
  return FlowVerifyCellMeta(
    round: v.round,
    passed: v.passed,
    total: v.total,
    failed: v.failed,
    historyCount: historyCount,
    integratingWithoutVerify: primary.status == 'integrating' && v.state == 'notStarted',
  );
}

/// 收集需求下各歸屬批次中不算入本輪的歷史驗證記錄（協議第 8.4、20 節）。
List<({String batchId, FlowBatchVerifyHistoryItem item})> flowRequirementVerifyHistory(FlowRequirement req) => [
  for (final b in req.batches)
    if (b.home && b.verify != null && b.verify!.history.isNotEmpty)
      for (final item in b.verify!.history) (batchId: b.id, item: item),
];

/// 驗證歷史項目狀態文字（簡體中文書面語）。
String flowVerifyStatusLabel(String status) => switch (status) {
  'passed' => '已通过',
  'failed' => '失败',
  'interrupted' => '已中断',
  'running' => '运行中',
  'queued' => '排队中',
  _ => '未知',
};

/// 交付種類文字（協議第 21.1 節）。
String flowDeliveryKindLabel(String kind) => switch (kind) {
  'released' => '发布',
  'deployed' => '部署',
  'accepted' => '验收',
  _ => '交付',
};

/// 需求里程碑：任務完成（協議第 21.2 節）。
String flowMilestoneTasksText(FlowMilestoneTasks m) => switch (m.state) {
  'done' => m.total > 0 ? '已完成（${m.done}/${m.total}）' : '已完成',
  'open' => m.total > 0 ? '进行中（${m.done}/${m.total}）' : '进行中',
  'none' => '无任务',
  _ => '未知',
};

/// 需求里程碑：合入（協議第 21.2 節）。
String flowMilestoneMergedText(FlowMilestoneMerged m) => switch (m.state) {
  'done' => m.batches.isNotEmpty ? '已合入（${m.batches.join('、')}）' : '已合入',
  'partial' => m.batches.isNotEmpty ? '部分合入（${m.batches.join('、')}）' : '部分合入',
  'notStarted' => '尚未合入',
  'notRecorded' => '未记录',
  'none' => '无批次',
  _ => '未知',
};

/// 需求里程碑：需求關閉（協議第 21.2 節）。
String flowMilestoneClosedText(FlowMilestoneClosed m) => switch (m.state) {
  'done' => '已关闭',
  'cancelled' => '已取消',
  'open' => '尚未关闭',
  _ => '未知',
};

/// 需求里程碑：交付（協議第 21.2 節）。已合入或已完成但沒有交付記錄時固定寫「未记录交付」。
String flowMilestoneDeliveredText(FlowMilestoneDelivered m) => switch (m.state) {
  'recorded' => m.records.isNotEmpty ? '已记录交付（${m.records.length} 条）' : '已记录交付',
  'notRecorded' => '未记录交付',
  'notApplicable' => '不适用',
  'notStarted' => '尚未交付',
  _ => '未知',
};

/// 依里程碑 `delivered.records` 與快照 `deliveries[]` 取得該需求的交付記錄清單（去重並保留順序）。
List<FlowDelivery> flowDeliveriesForMilestones(FlowSnapshot snapshot, String requirementId, FlowMilestones milestones) {
  final seen = <String>{};
  final out = <FlowDelivery>[];
  for (final id in milestones.delivered.records) {
    final d = snapshot.deliveryById(id);
    if (d != null && seen.add(d.id)) {
      out.add(d);
    }
  }
  for (final d in snapshot.deliveriesForRequirement(requirementId)) {
    if (seen.add(d.id)) {
      out.add(d);
    }
  }
  return out;
}

/// 看守種類固定文案：正規化後沿用團隊共用的 [attentionTitle]，與看板／動態頁口徑一致。
String _watchdogKindLabel(String kind, {int? since, int? now}) {
  final normalized = switch (kind) {
    'waitingApproval' || 'waiting_approval' => 'awaitingApproval',
    'waitingAnswer' || 'waiting_answer' => 'awaitingAnswer',
    'no_progress' => 'noProgress',
    'not_started' => 'notStarted',
    'awaiting_instruction' => 'awaitingInstruction',
    'round_limit' => 'roundLimit',
    'no_conclusion' => 'noConclusion',
    'send_failed' => 'sendFailed',
    _ => kind,
  };
  if (normalized == 'noProgress' && (since == null || since <= 0)) {
    return '长时间无进展';
  }
  return attentionTitle(
    TeamAttention(id: '', taskId: '', attemptId: '', kind: normalized, since: since ?? 0, reason: ''),
    now: now,
  );
}

List<T> _parseKeyedList<T>(
  Object? raw,
  T Function(Map<Object?, Object?>) parse,
  String Function(T) keyOf, {
  void Function()? onDrop,
}) {
  if (raw is! List) return const [];
  final out = <T>[];
  final seen = <String>{};
  for (final item in raw) {
    if (item is! Map) {
      onDrop?.call();
      continue;
    }
    final parsed = parse(item);
    final key = keyOf(parsed);
    if (key.isEmpty || !seen.add(key)) {
      onDrop?.call();
      continue;
    }
    out.add(parsed);
  }
  return out;
}

String? _str(Object? v) => v is String ? v : null;
int? _int(Object? v) => v is num ? v.toInt() : null;
List<String> _strList(Object? v) => [
  if (v is List)
    for (final item in v)
      if (item is String && item.isNotEmpty) item,
];
