// 團隊需求流程圖（`GET /api/v1/teams/{id}/flow?view=diagram`）純邏輯模型、解碼與版面投影：
// - 能力判斷：`teamFlowDiagramSupported`（決定啟用三頁版面與需求流程圖，或退回舊流程表）與 `teamFlowGatesSupported`
//   （決定顯示方案確認／返工決定按鈕，或僅唯讀顯示狀態）；
// - 完整解碼 `flow-samples.json`（a–e）：需求清單、已結束分頁、選中需求節點／列／邊／詳情、方案確認與返工關卡；
// - 視覺合成與收合：相符唯一審查任務與驗收定案合成單張卡（保留雙 ID）、多輪返工鏈預設折疊前序輪次（並累計總耗時、
//   保留並行額度分支於旁）、前序連續已完成且無異常的長階段（>= 6 項，如 29 步大需求前 16 項）折疊為單行摘要（時間取末端減起點）；
// - 本需求摘要：僅取有記錄的非空結論、驗收、關卡、驗證與合入按由新到舊排列，最後附需求原話；不生成無記錄的「统筹关键结论」。
import 'dart:math' as math;

import 'agent_kinds.dart' show cliOf;
import 'member_color.dart' show memberColorIndicesOf;
import 'team.dart' show TeamTask, stripMarkdownInline;
import 'transcript.dart' show bareModel, turnModel;

final _flowSummarySkipLine = RegExp(r'^(?:`{3,}|~{3,}|(?:[-*_]\s*){3,}|\|?(?:\s*:?-{2,}:?\s*\|)+\s*:?-{2,}:?\s*\|?)$');

/// 將只有一兩行位置的短摘要／事件／退回原因逐行經 [stripMarkdownInline] 去除 `**`、反引號、`#` 等標記，合併為純文字。
String cleanFlowInlineText(String raw) {
  final trimmedRaw = raw.trim();
  if (trimmedRaw.isEmpty) return '';
  if (!trimmedRaw.contains('\n') && !trimmedRaw.contains('\r')) {
    final single = stripMarkdownInline(trimmedRaw);
    return single.isNotEmpty ? single : trimmedRaw;
  }
  final parts = <String>[];
  for (final line in trimmedRaw.split(RegExp(r'\r?\n'))) {
    final t = line.trim();
    if (t.isEmpty || _flowSummarySkipLine.hasMatch(t)) continue;
    final clean = stripMarkdownInline(t);
    if (clean.isNotEmpty) parts.add(clean);
  }
  return parts.isNotEmpty ? parts.join(' ') : stripMarkdownInline(trimmedRaw.replaceAll(RegExp(r'\s+'), ' '));
}

String? _cleanOptionalInline(String? raw) {
  if (raw == null) return null;
  final c = cleanFlowInlineText(raw);
  return c.isEmpty ? null : c;
}

/// 後端 `/info` 的 `capabilities.teamFlowDiagram` 是否支援需求流程圖接口（整數 >= 1 或 `true`）。
bool teamFlowDiagramSupported(Map<String, Object?>? capabilities) => switch (capabilities?['teamFlowDiagram']) {
  final int v => v >= 1,
  final num v => v >= 1,
  true => true,
  _ => false,
};

/// 後端 `/info` 的 `capabilities.teamFlowGates` 是否支援方案確認與返工上限決定提交（整數 >= 1 或 `true`）。
bool teamFlowGatesSupported(Map<String, Object?>? capabilities) => switch (capabilities?['teamFlowGates']) {
  final int v => v >= 1,
  final num v => v >= 1,
  true => true,
  _ => false,
};

int _asInt(Object? raw, [int fallback = 0]) => switch (raw) {
  final int v => v,
  final num v => v.toInt(),
  final String s => int.tryParse(s) ?? fallback,
  _ => fallback,
};

int? _asNullableInt(Object? raw) => switch (raw) {
  final int v => v,
  final num v => v.toInt(),
  final String s => int.tryParse(s),
  _ => null,
};

String? _asNonEmptyString(Object? raw) {
  if (raw is! String) return null;
  final trimmed = raw.trim();
  return trimmed.isEmpty ? null : trimmed;
}

Map<String, Object?> _asMap(Object? raw) =>
    raw is Map ? raw.map((k, v) => MapEntry('$k', v)) : const <String, Object?>{};

List<Object?> _asList(Object? raw) => raw is List ? raw.cast<Object?>() : const <Object?>[];

class FlowDiagramMember {
  const FlowDiagramMember({
    required this.id,
    required this.name,
    required this.agent,
    this.model,
    this.colorIndex,
    this.left = false,
    this.isLeader,
  });

  factory FlowDiagramMember.fromJson(Map<String, Object?> json) => FlowDiagramMember(
    id: _asNonEmptyString(json['id']) ?? '',
    name: _asNonEmptyString(json['name']) ?? '',
    agent: _asNonEmptyString(json['agent']) ?? 'claude',
    model: _asNonEmptyString(json['model']),
    colorIndex: _asNullableInt(json['colorIndex']),
    left: json['left'] == true,
    isLeader: json['role'] is String
        ? (json['role'] == 'leader' || json['role'] == 'deputy')
        : (json['isLeader'] is bool ? json['isLeader'] as bool : null),
  );

  final String id;
  final String name;
  final String agent;
  final String? model;
  final int? colorIndex;
  final bool left;
  final bool? isLeader;

  bool get effectiveIsLeader => isLeader ?? (name == '统筹' || name == '临时统筹');
}

class FlowDiagramRequirementRow {
  const FlowDiagramRequirementRow({
    required this.id,
    required this.title,
    required this.status,
    required this.createdAt,
    required this.updatedAt,
    required this.pendingWaitIds,
    this.quotaResetsAt,
    required this.quotaCount,
    required this.activeCount,
    required this.doneCount,
    required this.taskCount,
    this.summary,
    this.finishedAt,
  });

  factory FlowDiagramRequirementRow.fromJson(Map<String, Object?> json) => FlowDiagramRequirementRow(
    id: _asNonEmptyString(json['id']) ?? '',
    title: _asNonEmptyString(json['title']) ?? '',
    status: _asNonEmptyString(json['status']) ?? 'open',
    createdAt: _asInt(json['createdAt']),
    updatedAt: _asInt(json['updatedAt']),
    pendingWaitIds: [for (final item in _asList(json['pendingWaitIds'])) ?_asNonEmptyString(item)],
    quotaResetsAt: _asNullableInt(json['quotaResetsAt']),
    quotaCount: _asInt(json['quotaCount']),
    activeCount: _asInt(json['activeCount']),
    doneCount: _asInt(json['doneCount']),
    taskCount: _asInt(json['taskCount']),
    summary: _asNonEmptyString(json['summary']),
    finishedAt: _asNullableInt(json['finishedAt']),
  );

  final String id;
  final String title;
  final String status;
  final int createdAt;
  final int updatedAt;
  final List<String> pendingWaitIds;
  final int? quotaResetsAt;
  final int quotaCount;
  final int activeCount;
  final int doneCount;
  final int taskCount;
  final String? summary;
  final int? finishedAt;

  bool get isPending => pendingWaitIds.isNotEmpty;

  bool get isEnded => status == 'done' || status == 'closed' || status == 'cancelled' || finishedAt != null;

  bool get isQuotaWaiting => !isPending && activeCount == 0 && quotaCount > 0;
}

class FlowDiagramEndedPage {
  const FlowDiagramEndedPage({required this.total, required this.items});

  factory FlowDiagramEndedPage.fromJson(Map<String, Object?> json) => FlowDiagramEndedPage(
    total: _asInt(json['total']),
    items: [
      for (final item in _asList(json['items']))
        if (item is Map) FlowDiagramRequirementRow.fromJson(_asMap(item)),
    ],
  );

  final int total;
  final List<FlowDiagramRequirementRow> items;
}

class FlowNodeQuota {
  const FlowNodeQuota({required this.exhausted, this.resetsAt, this.autoResume = false});

  factory FlowNodeQuota.fromJson(Map<String, Object?> json) => FlowNodeQuota(
    exhausted: json['exhausted'] == true,
    resetsAt: _asNullableInt(json['resetsAt']),
    autoResume: json['autoResume'] == true,
  );

  final bool exhausted;
  final int? resetsAt;
  final bool autoResume;
}

class FlowNodeChanges {
  const FlowNodeChanges({required this.added, required this.removed});

  factory FlowNodeChanges.fromJson(Map<String, Object?> json) =>
      FlowNodeChanges(added: _asInt(json['added']), removed: _asInt(json['removed']));

  final int added;
  final int removed;
}

class FlowReviewCounts {
  const FlowReviewCounts({required this.must, required this.should, required this.optional});

  factory FlowReviewCounts.fromJson(Map<String, Object?> json) =>
      FlowReviewCounts(must: _asInt(json['must']), should: _asInt(json['should']), optional: _asInt(json['optional']));

  final int must;
  final int should;
  final int optional;
}

class FlowDiagramWaitOption {
  const FlowDiagramWaitOption({required this.id, required this.label});

  factory FlowDiagramWaitOption.fromJson(Map<String, Object?> json) =>
      FlowDiagramWaitOption(id: _asNonEmptyString(json['id']) ?? '', label: _asNonEmptyString(json['label']) ?? '');

  final String id;
  final String label;
}

class FlowDiagramWaitResolution {
  const FlowDiagramWaitResolution({required this.optionId, required this.label, this.via, this.comment, this.memberId});

  factory FlowDiagramWaitResolution.fromJson(Map<String, Object?> json) => FlowDiagramWaitResolution(
    optionId: _asNonEmptyString(json['optionId']) ?? '',
    label: _asNonEmptyString(json['label']) ?? '',
    via: _asNonEmptyString(json['via']),
    comment: _asNonEmptyString(json['comment']),
    memberId: _asNonEmptyString(json['memberId']),
  );

  final String optionId;
  final String label;
  final String? via;
  final String? comment;
  final String? memberId;
}

class FlowPlanDocument {
  const FlowPlanDocument({required this.name, required this.markdown});

  factory FlowPlanDocument.fromJson(Map<String, Object?> json) => FlowPlanDocument(
    name: _asNonEmptyString(json['name']) ?? '',
    markdown: json['markdown'] is String ? json['markdown'] as String : '',
  );

  final String name;
  final String markdown;
}

class FlowDiagramNode {
  const FlowDiagramNode({
    required this.id,
    required this.kind,
    required this.title,
    required this.stage,
    required this.state,
    this.ownerId,
    this.startedAt,
    this.endedAt,
    this.result,
    this.taskCode,
    this.batchId,
    this.round,
    this.reworkOf,
    this.reviewOf,
    this.quota,
    this.changes,
    this.model,
    this.waitingForTask,
    this.ofNodeId,
    this.counts,
    this.reason,
    this.jobId,
    this.mergedCommit,
    this.waitId,
    this.revision,
    this.gateType,
    this.resolution,
    this.options = const [],
    this.document,
    this.returns = const [],
    this.candidateIds = const [],
    this.target,
  });

  factory FlowDiagramNode.fromJson(Map<String, Object?> json) {
    final parsedState = _asNonEmptyString(json['state']) ?? 'unknown';
    return FlowDiagramNode(
      id: _asNonEmptyString(json['id']) ?? '',
      kind: _asNonEmptyString(json['kind']) ?? 'task',
      title: _asNonEmptyString(json['title']) ?? '',
      stage: _asNonEmptyString(json['stage']) ?? 'other',
      state: parsedState,
      ownerId: _asNonEmptyString(json['ownerId']),
      // 排隊中一律不採用 startedAt，相容仍會送出排隊時刻的舊版執行內核。
      startedAt: parsedState == 'queued' ? null : _asNullableInt(json['startedAt']),
      endedAt: _asNullableInt(json['endedAt']),
      result: _asNonEmptyString(json['result']),
      taskCode: _asNonEmptyString(json['taskCode']),
      batchId: _asNonEmptyString(json['batchId']),
      round: _asNullableInt(json['round']),
      reworkOf: _asNonEmptyString(json['reworkOf']),
      reviewOf: _asNonEmptyString(json['reviewOf']),
      quota: json['quota'] is Map ? FlowNodeQuota.fromJson(_asMap(json['quota'])) : null,
      changes: json['changes'] is Map ? FlowNodeChanges.fromJson(_asMap(json['changes'])) : null,
      model: _asNonEmptyString(json['model']),
      waitingForTask: parsedState == 'queued' ? _asNonEmptyString(json['waitingForTask']) : null,
      ofNodeId: _asNonEmptyString(json['of']),
      counts: json['counts'] is Map ? FlowReviewCounts.fromJson(_asMap(json['counts'])) : null,
      reason: _asNonEmptyString(json['reason']),
      jobId: _asNonEmptyString(json['jobId']),
      mergedCommit: _asNonEmptyString(json['mergedCommit']),
      waitId: _asNonEmptyString(json['waitId']),
      revision: _asNullableInt(json['revision']),
      gateType: _asNonEmptyString(json['gateType']),
      resolution: json['resolution'] is Map ? FlowDiagramWaitResolution.fromJson(_asMap(json['resolution'])) : null,
      options: [
        for (final item in _asList(json['options']))
          if (item is Map) FlowDiagramWaitOption.fromJson(_asMap(item)),
      ],
      document: json['document'] is Map ? FlowPlanDocument.fromJson(_asMap(json['document'])) : null,
      returns: [for (final item in _asList(json['returns'])) ?_asNonEmptyString(item)],
      candidateIds: [for (final item in _asList(json['candidateIds'])) ?_asNonEmptyString(item)],
      target: _asNonEmptyString(json['target']),
    );
  }

  final String id;
  final String kind;
  final String title;
  final String stage;
  final String state;
  final String? ownerId;
  final int? startedAt;
  final int? endedAt;
  final String? result;

  // task
  final String? taskCode;
  final String? batchId;
  final int? round;
  final String? reworkOf;
  final String? reviewOf;
  final FlowNodeQuota? quota;
  final FlowNodeChanges? changes;
  final String? model;
  final String? waitingForTask;

  // review
  final String? ofNodeId;
  final FlowReviewCounts? counts;
  final String? reason;

  // verify
  final String? jobId;

  // merge
  final String? mergedCommit;

  // wait
  final String? waitId;
  final int? revision;
  final String? gateType;
  final FlowDiagramWaitResolution? resolution;
  final List<FlowDiagramWaitOption> options;
  final FlowPlanDocument? document;
  final List<String> returns;
  final List<String> candidateIds;
  final String? target;

  bool get isRunning => state == 'running';
  bool get isQueued => state == 'queued';
  bool get isQuota => state == 'quota' || (quota?.exhausted ?? false);
  bool get isOpenWait => kind == 'wait' && state == 'open';
  bool get isResolvedWait => kind == 'wait' && state == 'resolved';
  bool get isPlannedStep => kind == 'step' && state == 'planned';

  bool get isCompletedCleanly => switch (kind) {
    'task' => state == 'done',
    'wait' => state == 'resolved',
    'review' => state == 'pass',
    'verify' => state == 'done' || state == 'pass',
    'merge' => state == 'done',
    'step' => state == 'done',
    _ => false,
  };
}

class FlowDiagramEdge {
  const FlowDiagramEdge({required this.kind, required this.source, required this.target});

  factory FlowDiagramEdge.fromJson(Map<String, Object?> json) => FlowDiagramEdge(
    kind: _asNonEmptyString(json['kind']) ?? 'after',
    source: _asNonEmptyString(json['source']) ?? '',
    target: _asNonEmptyString(json['target']) ?? '',
  );

  final String kind;
  final String source;
  final String target;
}

class FlowDiagramEvent {
  const FlowDiagramEvent({required this.at, required this.text});

  factory FlowDiagramEvent.fromJson(Map<String, Object?> json) =>
      FlowDiagramEvent(at: _asInt(json['at']), text: _asNonEmptyString(json['text']) ?? '');

  final int at;
  final String text;
}

class FlowDiagramFileChange {
  const FlowDiagramFileChange({required this.path, required this.added, required this.removed});

  factory FlowDiagramFileChange.fromJson(Map<String, Object?> json) => FlowDiagramFileChange(
    path: _asNonEmptyString(json['path']) ?? '',
    added: _asInt(json['added']),
    removed: _asInt(json['removed']),
  );

  final String path;
  final int added;
  final int removed;
}

class FlowDiagramNodeDetail {
  const FlowDiagramNodeDetail({this.instruction, this.currentAction, this.events = const [], this.files = const []});

  factory FlowDiagramNodeDetail.fromJson(Map<String, Object?> json) => FlowDiagramNodeDetail(
    instruction: _asNonEmptyString(json['instruction']),
    currentAction: _asNonEmptyString(json['currentAction']),
    events: [
      for (final item in _asList(json['events']))
        if (item is Map) FlowDiagramEvent.fromJson(_asMap(item)),
    ],
    files: [
      for (final item in _asList(json['files']))
        if (item is Map) FlowDiagramFileChange.fromJson(_asMap(item)),
    ],
  );

  final String? instruction;
  final String? currentAction;
  final List<FlowDiagramEvent> events;
  final List<FlowDiagramFileChange> files;
}

class FlowDiagramSelected {
  const FlowDiagramSelected({
    required this.id,
    this.original,
    this.next,
    required this.nodes,
    required this.rows,
    required this.edges,
    required this.details,
  });

  factory FlowDiagramSelected.fromJson(Map<String, Object?> json) {
    final rawDetails = _asMap(json['details']);
    return FlowDiagramSelected(
      id: _asNonEmptyString(json['id']) ?? '',
      original: _asNonEmptyString(json['original']),
      next: _asNonEmptyString(json['next']),
      nodes: [
        for (final item in _asList(json['nodes']))
          if (item is Map) FlowDiagramNode.fromJson(_asMap(item)),
      ],
      rows: [
        for (final row in _asList(json['rows'])) [for (final cell in _asList(row)) ?_asNonEmptyString(cell)],
      ],
      edges: [
        for (final item in _asList(json['edges']))
          if (item is Map) FlowDiagramEdge.fromJson(_asMap(item)),
      ],
      details: {
        for (final entry in rawDetails.entries)
          if (entry.value is Map) entry.key: FlowDiagramNodeDetail.fromJson(_asMap(entry.value)),
      },
    );
  }

  final String id;
  final String? original;
  final String? next;
  final List<FlowDiagramNode> nodes;
  final List<List<String>> rows;
  final List<FlowDiagramEdge> edges;
  final Map<String, FlowDiagramNodeDetail> details;

  Map<String, FlowDiagramNode> get nodeById => {for (final n in nodes) n.id: n};

  /// 目前選中需求下開放中的「方案確認」關卡（若有，右欄預設顯示方案正文，手機底部顯示固定確認欄）。
  FlowDiagramNode? get openPlanGate {
    for (final n in nodes) {
      if (n.isOpenWait && n.gateType == 'plan') return n;
    }
    return null;
  }

  /// 目前選中需求下開放中的「返工決定」關卡。
  FlowDiagramNode? get openReworkGate {
    for (final n in nodes) {
      if (n.isOpenWait && n.gateType == 'rework') return n;
    }
    return null;
  }
}

class FlowDiagramSnapshot {
  const FlowDiagramSnapshot({
    required this.schema,
    required this.teamId,
    required this.revision,
    required this.asOf,
    required this.pendingCount,
    required this.members,
    required this.requirements,
    required this.ended,
    this.selected,
  });

  factory FlowDiagramSnapshot.fromJson(Map<String, Object?> json) => FlowDiagramSnapshot(
    schema: _asInt(json['schema'], 1),
    teamId: _asNonEmptyString(json['teamId']) ?? '',
    revision: _asInt(json['revision']),
    asOf: _asInt(json['asOf']),
    pendingCount: _asInt(json['pendingCount']),
    members: [
      for (final item in _asList(json['members']))
        if (item is Map) FlowDiagramMember.fromJson(_asMap(item)),
    ],
    requirements: [
      for (final item in _asList(json['requirements']))
        if (item is Map) FlowDiagramRequirementRow.fromJson(_asMap(item)),
    ],
    ended: json['ended'] is Map
        ? FlowDiagramEndedPage.fromJson(_asMap(json['ended']))
        : const FlowDiagramEndedPage(total: 0, items: []),
    selected: json['selected'] is Map ? FlowDiagramSelected.fromJson(_asMap(json['selected'])) : null,
  );

  final int schema;
  final String teamId;
  final int revision;
  final int asOf;
  final int pendingCount;
  final List<FlowDiagramMember> members;
  final List<FlowDiagramRequirementRow> requirements;
  final FlowDiagramEndedPage ended;
  final FlowDiagramSelected? selected;

  /// 同一份內容、時間推進到 [asOf]：畫面上的經過時間都照 `asOf` 算，內容沒變時不必為了時間重讀。
  FlowDiagramSnapshot withAsOf(int asOf) => FlowDiagramSnapshot(
    schema: schema,
    teamId: teamId,
    revision: revision,
    asOf: asOf,
    pendingCount: pendingCount,
    members: members,
    requirements: requirements,
    ended: ended,
    selected: selected,
  );

  Map<String, FlowDiagramMember> get memberById => {for (final m in members) m.id: m};

  /// 成員固定色索引映射（統籌為 null、已離開成員為 null，其餘依 `colorIndex` 或名冊順序補號）。
  Map<String, int?> get memberColorIndices => memberColorIndicesOf<FlowDiagramMember>(
    [
      for (final m in members)
        if (!m.left) m,
    ],
    idOf: (m) => m.id,
    isLeaderOf: (m) => m.effectiveIsLeader,
    colorIndexOf: (m) => m.colorIndex,
  );

  /// 選中需求在 `requirements` 或 `ended.items` 中對應的需求行。
  FlowDiagramRequirementRow? get selectedRequirementRow {
    final selId = selected?.id;
    if (selId == null || selId.isEmpty) return null;
    for (final r in requirements) {
      if (r.id == selId) return r;
    }
    for (final r in ended.items) {
      if (r.id == selId) return r;
    }
    return null;
  }

  /// 手機版頂部切換條「另有 K 项待处理」：扣除當前選中需求所含 `pendingWaitIds`，並回傳第一筆其他待處理需求 ID。
  ({int count, String? targetRequirementId}) get otherPendingInfo {
    final currentRow = selectedRequirementRow;
    final currentIds = currentRow?.pendingWaitIds.toSet() ?? const <String>{};
    final otherUniqueIds = <String>{};
    String? firstOtherReqId;
    for (final req in requirements) {
      if (req.id == currentRow?.id) continue;
      final unmatched = req.pendingWaitIds.where((wid) => !currentIds.contains(wid)).toList();
      if (unmatched.isNotEmpty) {
        firstOtherReqId ??= req.id;
        otherUniqueIds.addAll(unmatched);
      }
    }
    final deducted = otherUniqueIds.isNotEmpty ? otherUniqueIds.length : math.max(0, pendingCount - currentIds.length);
    return (count: deducted, targetRequirementId: firstOtherReqId);
  }
}

/// 判斷新快照是否不舊於現有快照（`revision` 較大，或相同且 `asOf` 不更舊，或切換了選中需求／展開已結束清單）。
bool flowDiagramSnapshotAccept(FlowDiagramSnapshot next, FlowDiagramSnapshot? current) {
  if (current == null) return true;
  if (next.teamId != current.teamId) return true;
  if (next.revision > current.revision) return true;
  if (next.revision < current.revision) return false;
  if (next.selected?.id != current.selected?.id) return true;
  if (next.ended.items.length != current.ended.items.length) return true;
  return next.asOf >= current.asOf;
}

/// 將後端回傳的原始模型代號（如 `claude-opus-5-5`、`opus`、`gpt-5.4`、`gemini-3-pro`）轉為對照後的顯示名稱
/// （如 `Opus 5.5`、`Opus`、`GPT-5.4`、`Gemini 3 Pro`）；`default` 或空字串回傳 null。
String? formatFlowModelDisplayName(String? raw, {String? agent}) {
  final trimmed = raw?.trim();
  if (trimmed == null || trimmed.isEmpty || trimmed == 'default') return null;
  if (agent != null && agent.isNotEmpty) {
    final listed = cliOf(agent)?.options?.models(null) ?? const [];
    final match = listed.where((item) => item.value == trimmed).firstOrNull;
    if (match != null && match.label.isNotEmpty) return match.label;
  }
  final bare = bareModel(trimmed);
  if (bare.toLowerCase().startsWith('gemini-')) {
    final parts = bare
        .split('-')
        .where((p) => p.isNotEmpty)
        .map((p) => RegExp(r'^[a-zA-Z]').hasMatch(p) ? '${p[0].toUpperCase()}${p.substring(1)}' : p);
    return parts.join(' ');
  }
  return turnModel(trimmed) ?? trimmed;
}

/// 歷史模型無快照時不把現任模型當歷史：優先讀 `node.model`，僅未結束（執行中或排隊中）才退回 `owner.model`，並統一轉為顯示名稱。
String? resolveFlowNodeModel(FlowDiagramNode node, FlowDiagramMember? owner) {
  final fromNode = formatFlowModelDisplayName(node.model, agent: owner?.agent);
  if (fromNode != null) return fromNode;
  if (node.isRunning || node.isQueued) return formatFlowModelDisplayName(owner?.model, agent: owner?.agent);
  return null;
}

/// 階段顯示文字（缺階段 `other` 標示「未记录阶段」）。
String flowStageLabel(String stage) => switch (stage) {
  'plan' => '方案',
  'develop' => '开发',
  'review' => '审查',
  'verify' => '整合验证',
  'deliver' => '交付',
  _ => '未记录阶段',
};

/// CLI 代理顯示名稱。
String flowAgentDisplayName(String agent) => switch (agent.toLowerCase()) {
  'claude' => 'Claude Code',
  'codex' => 'Codex',
  'agy' || 'antigravity' => 'Antigravity',
  'gemini' => 'Gemini CLI',
  final other => other,
};

/// 統一全端（含手機）耗時寫法：「9 分钟」「1 小时 48 分」「不到 1 分钟」，不使用英文縮寫。
String formatFlowDuration(int durationMs) {
  final clamped = math.max(0, durationMs);
  final totalMinutes = clamped ~/ 60000;
  if (totalMinutes <= 0) return '不到 1 分钟';
  final hours = totalMinutes ~/ 60;
  final mins = totalMinutes % 60;
  if (hours == 0) return '$totalMinutes 分钟';
  if (mins == 0) return '$hours 小时';
  return '$hours 小时 $mins 分';
}

/// 左欄需求軌簡短用時：滿 1 小時只寫「1 小时」「2 小时」（精確分鐘已在中央標題下方顯示），讓左側狀態文字完整露出。
String formatFlowRailElapsed(int durationMs) {
  final clamped = math.max(0, durationMs);
  final totalMinutes = clamped ~/ 60000;
  if (totalMinutes <= 0) return '不到 1 分钟';
  final hours = totalMinutes ~/ 60;
  if (hours == 0) return '$totalMinutes 分钟';
  return '$hours 小时';
}

/// 等待時長顯示文字：不到 1 分鐘統一顯示為簡短的「刚刚」（避免「已等 不到 1 分钟」過長擠壓需求摘要），
/// 滿 1 分鐘起左欄短式寫「已等 5 分钟」「已等 1 小时」，決定卡與摘要寫「已等待 5 分钟」。
String formatFlowWaitElapsed(int elapsedMs, {bool short = false}) {
  if (elapsedMs < 60000) return '刚刚';
  if (short) return '已等 ${formatFlowRailElapsed(elapsedMs)}';
  return '已等待 ${formatFlowDuration(elapsedMs)}';
}

/// 依指定時區偏移格式化 `HH:mm` 時刻（預設使用本地時區偏移）。
String formatFlowClock(int epochMs, {int? utcOffsetMinutes}) {
  final dt = utcOffsetMinutes == null
      ? DateTime.fromMillisecondsSinceEpoch(epochMs)
      : DateTime.fromMillisecondsSinceEpoch(epochMs, isUtc: true).add(Duration(minutes: utcOffsetMinutes));
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  return '$hh:$mm';
}

/// 計算單一節點耗時（毫秒）：排隊中不計時；舊資料已結束但無 `startedAt`／`endedAt` 時回傳 null，不猜測。
int? flowNodeElapsedMs(FlowDiagramNode node, {required int asOf}) {
  if (node.isQueued) return null;
  final start = node.startedAt;
  if (start == null || start <= 0) return null;
  if (node.endedAt != null && node.endedAt! >= start) {
    return node.endedAt! - start;
  }
  if (node.isRunning || node.isOpenWait || node.isQuota || node.state == 'blocked') {
    return math.max(0, asOf - start);
  }
  return null;
}

/// 並排分組標頭文字：「同时进行 N 项」只統計實際執行中的節點，存在排隊節點時另寫「排队 M 项」（全排隊時只寫「排队 M 项」）。
String formatFlowParallelGroupLabel(Iterable<FlowDiagramNode> nodes, {String? stagePrefix}) {
  final list = nodes.toList();
  var running = 0;
  var queued = 0;
  for (final n in list) {
    if (n.isRunning) {
      running++;
    } else if (n.isQueued) {
      queued++;
    }
  }
  final String body;
  if (queued > 0) {
    body = running > 0 ? '同时进行 $running 项 · 排队 $queued 项' : '排队 $queued 项';
  } else {
    body = '同时进行 ${list.length} 项';
  }
  return (stagePrefix != null && stagePrefix.isNotEmpty) ? '$stagePrefix · $body' : body;
}

/// 組裝在「需求」分頁發給統籌時的訊息前綴（全局模式、已帶前綴或 `/` 命令不加）。
String formatRequirementScopedMessage(String text, {String? requirementId}) {
  final trimmed = text.trim();
  if (trimmed.isEmpty || requirementId == null || requirementId.isEmpty) return trimmed;
  if (trimmed.startsWith('/') || trimmed.startsWith('【关联需求 ')) return trimmed;
  return '【关联需求 $requirementId】$trimmed';
}

/// 計算進行中或等待中（尚未完成、尚未取消）且沒有歸入任何需求（`requirementId` 為空）的任務數。
int countUnassignedActiveTasks(Iterable<TeamTask> tasks) {
  var count = 0;
  for (final t in tasks) {
    final reqId = t.requirementId?.trim();
    if (reqId != null && reqId.isNotEmpty) continue;
    if (t.status == 'done' || t.status == 'cancelled') continue;
    count++;
  }
  return count;
}

// ── 流程圖視覺投影（合成審查卡、多輪返工鏈折疊、連續完成前綴折疊） ──

/// 畫面上單張節點卡（一般節點，或審查任務＋驗收定案合成卡，或多輪返工鏈的最新輪代表卡）。
class FlowProjectedCard {
  const FlowProjectedCard({
    required this.primary,
    this.pairedTask,
    this.reviewedTaskCode,
    this.priorTaskCodes = const [],
    this.reworkRoundCount = 1,
    this.reworkReturnCount = 0,
    this.cumulativeDurationMs,
    this.chainRootId,
    this.collapsedPriorCards = const [],
    this.trailingChainCards = const [],
    this.returnIndex,
  });

  /// 主節點（合成審查卡時為 `review:*` 定案節點，一般卡為該節點自身）。
  final FlowDiagramNode primary;

  /// 合成審查卡配對的審查任務節點（`reviewOf == verdict.of && ownerId == verdict.ownerId`）。
  final FlowDiagramNode? pairedTask;

  /// 審查節點或審查任務對應的被審任務編號（合成審查卡在卡面主要顯示此編號，詳情同時列出審查任務編號）。
  final String? reviewedTaskCode;

  /// 多輪返工任務在此輪之前的歷輪任務編號（按輪次由舊到新，供步驟詳情列出以便按舊編號查找）。
  final List<String> priorTaskCodes;

  /// 此任務在返工鏈中的輪次（1 表示無返工或首輪）。
  final int reworkRoundCount;

  /// 此返工鏈已發生的退回總次數。
  final int reworkReturnCount;

  /// 多輪返工折疊時的累計總耗時（毫秒）。
  final int? cumulativeDurationMs;

  /// 所屬返工鏈根任務 ID（供展開／收起前序輪次）。
  final String? chainRootId;

  /// 預設折疊收起的前序輪次與驗收卡（展開後按時間順序排在此卡之前）。
  final List<FlowProjectedCard> collapsedPriorCards;

  /// 在並行分叉列內緊跟此返工鏈最新輪之後的同鏈卡片（例如 `c` 右側分支的 `task:T11` 緊接 `review:22`）。
  final List<FlowProjectedCard> trailingChainCards;

  /// 若為退回驗收卡，標記為該鏈第幾次退回（1、2、3…）。
  final int? returnIndex;

  Set<String> get allNodeIds => {primary.id, if (pairedTask != null) pairedTask!.id};

  bool matchesSelection(String? selectedNodeId) => selectedNodeId != null && allNodeIds.contains(selectedNodeId);

  bool get isSynthesizedReview => primary.kind == 'review' && pairedTask != null;

  String get displayTitle => isSynthesizedReview ? pairedTask!.title : primary.title;

  String get displayStage => isSynthesizedReview ? pairedTask!.stage : primary.stage;

  String? get displayOwnerId => primary.ownerId ?? pairedTask?.ownerId;

  /// 節點卡面上主要顯示的任務編號：
  /// - 合成審查卡主要顯示被審任務編號（缺失時退回審查任務自身編號）；
  /// - 一般任務卡顯示自身 `taskCode`；
  /// - 合入、驗證、等待、未合成的獨立驗收等非任務節點為 null。
  String? get displayTaskCode {
    if (isSynthesizedReview) {
      return reviewedTaskCode ?? pairedTask?.taskCode;
    }
    if (primary.kind == 'task') return primary.taskCode;
    return null;
  }

  /// 合成審查卡配對的審查任務自身編號（當與 [displayTaskCode] 不同時，供步驟詳情一併列出）。
  String? get pairedReviewTaskCode {
    if (!isSynthesizedReview) return null;
    final code = pairedTask?.taskCode;
    if (code == null || code.isEmpty || code == displayTaskCode) return null;
    return code;
  }

  /// 查詢此卡對應的 `details`（優先精確命中選中 ID，其次主 ID，再其次配對任務 ID）。
  FlowDiagramNodeDetail? resolveDetail(Map<String, FlowDiagramNodeDetail> details, {String? selectedNodeId}) {
    if (selectedNodeId != null && allNodeIds.contains(selectedNodeId) && details.containsKey(selectedNodeId)) {
      return details[selectedNodeId];
    }
    return details[primary.id] ?? (pairedTask != null ? details[pairedTask!.id] : null);
  }
}

sealed class FlowDisplayBlock {
  const FlowDisplayBlock();
}

/// 前序連續完成階段折疊帶（如場景 `d` 前 16 個完成節點對應 4 個階段、14 項任務，並連同「起點」收成一行）。
class FlowFoldedPrefixBlock extends FlowDisplayBlock {
  const FlowFoldedPrefixBlock({
    required this.cards,
    required this.expanded,
    required this.stageCount,
    required this.taskCount,
    this.spanDurationMs,
    this.startAt,
    this.endAt,
    required this.stageSummary,
  });

  final List<FlowProjectedCard> cards;
  final bool expanded;
  final int stageCount;
  final int taskCount;
  final int? spanDurationMs;
  final int? startAt;
  final int? endAt;
  final String stageSummary;

  int get count => cards.length;
}

/// 單一列（可為一般單卡、已解決關卡膠囊、開放中的方案／返工決定卡、預設步驟列，或 2..N 項並行分組）。
class FlowRowBlock extends FlowDisplayBlock {
  const FlowRowBlock({required this.cards});

  final List<FlowProjectedCard> cards;

  bool get isParallel => cards.length >= 2;
}

/// 將 [FlowDiagramSelected] 投影為可直接渲染的視覺區塊序列。
List<FlowDisplayBlock> projectFlowDiagramBlocks(
  FlowDiagramSelected selected, {
  required int asOf,
  bool prefixExpanded = false,
  Set<String> expandedChainRoots = const {},
}) {
  final byId = selected.nodeById;
  if (byId.isEmpty || selected.rows.isEmpty) return const [];

  // 1. 建立唯一相符審查任務與驗收定案配對表：`task` (reviewOf == X, owner == R, 已完成且 <= verdict.startedAt) <-> `review` (of == X, owner == R)。
  final pairedTaskForVerdict = <String, FlowDiagramNode>{};
  final absorbedReviewTaskIds = <String>{};
  final reviewVerdicts = [
    for (final n in selected.nodes)
      if (n.kind == 'review' && n.ofNodeId != null && n.ownerId != null) n,
  ];
  for (final verdict in reviewVerdicts) {
    final candidates = [
      for (final n in selected.nodes)
        if (n.kind == 'task' &&
            !absorbedReviewTaskIds.contains(n.id) &&
            n.reviewOf == verdict.ofNodeId &&
            n.ownerId == verdict.ownerId &&
            n.state == 'done' &&
            (n.endedAt == null || verdict.startedAt == null || n.endedAt! <= verdict.startedAt!))
          n,
    ];
    if (candidates.length == 1) {
      final matched = candidates.single;
      pairedTaskForVerdict[verdict.id] = matched;
      absorbedReviewTaskIds.add(matched.id);
    }
  }

  // 2. 建立返工鏈（沿 `reworkOf` 找根任務，收集該鏈依時間順序的各輪任務與其驗收定案）。
  String chainRootOfTask(String taskId) {
    var cur = taskId;
    final visited = <String>{cur};
    while (true) {
      final node = byId[cur];
      final parent = node?.reworkOf;
      if (parent == null || !byId.containsKey(parent) || !visited.add(parent)) break;
      cur = parent;
    }
    return cur;
  }

  final chainTasksByRoot = <String, List<FlowDiagramNode>>{};
  for (final n in selected.nodes) {
    if (n.kind != 'task') continue;
    final root = chainRootOfTask(n.id);
    (chainTasksByRoot[root] ??= []).add(n);
  }
  // 僅保留真有多輪（>= 2 輪）的返工鏈。
  chainTasksByRoot.removeWhere((_, list) => list.length < 2);

  final verdictByTargetTask = <String, List<FlowDiagramNode>>{};
  for (final n in selected.nodes) {
    if (n.kind == 'review' && n.ofNodeId != null) {
      (verdictByTargetTask[n.ofNodeId!] ??= []).add(n);
    }
  }

  String? taskCodeForRef(String? refNodeId) {
    if (refNodeId == null || refNodeId.isEmpty) return null;
    return byId[refNodeId]?.taskCode;
  }

  final priorCodesByTaskId = <String, List<String>>{};
  final returnIndexByVerdictId = <String, int>{};
  for (final entry in chainTasksByRoot.entries) {
    var retIdx = 0;
    final seenCodes = <String>[];
    for (final t in entry.value) {
      if (seenCodes.isNotEmpty) {
        priorCodesByTaskId[t.id] = List<String>.unmodifiable(seenCodes);
      }
      if (t.taskCode != null && t.taskCode!.isNotEmpty) {
        seenCodes.add(t.taskCode!);
      }
      for (final v in verdictByTargetTask[t.id] ?? const <FlowDiagramNode>[]) {
        if (v.state == 'rework') {
          retIdx++;
          returnIndexByVerdictId[v.id] = retIdx;
        }
      }
    }
  }

  FlowProjectedCard makeBaseCard(FlowDiagramNode node) {
    if (node.kind == 'review') {
      final paired = pairedTaskForVerdict[node.id];
      return FlowProjectedCard(
        primary: node,
        pairedTask: paired,
        reviewedTaskCode: taskCodeForRef(node.ofNodeId ?? paired?.reviewOf),
        returnIndex: returnIndexByVerdictId[node.id],
      );
    }
    return FlowProjectedCard(
      primary: node,
      reviewedTaskCode: node.kind == 'task' ? taskCodeForRef(node.reviewOf) : null,
      priorTaskCodes: priorCodesByTaskId[node.id] ?? const [],
      reworkRoundCount: node.round ?? 1,
    );
  }

  // 標記在折疊態下被收進最新輪代表卡、或附掛到並行鏈分支尾端的節點 ID。
  final hiddenByChainCollapse = <String>{};
  final collapsedReplacementAtRoot = <String, FlowProjectedCard>{};

  for (final entry in chainTasksByRoot.entries) {
    final rootId = entry.key;
    final chainTasks = entry.value;
    final latestTask = chainTasks.last;
    final isExpanded = expandedChainRoots.contains(rootId);

    // 檢查根任務是否位於並行分叉列（例如場景 `c` 的 `["task:T6", "task:T7"]`）。
    final rootInParallelRow = selected.rows.any((r) => r.length >= 2 && r.contains(rootId));

    int totalDur = 0;
    var hasDur = false;
    var totalReturns = 0;
    for (final t in chainTasks) {
      final d = flowNodeElapsedMs(t, asOf: asOf);
      if (d != null) {
        totalDur += d;
        hasDur = true;
      }
      for (final v in verdictByTargetTask[t.id] ?? const <FlowDiagramNode>[]) {
        if (v.state == 'rework') totalReturns++;
      }
    }

    if (!isExpanded) {
      final priorCards = <FlowProjectedCard>[];
      for (var i = 0; i < chainTasks.length - 1; i++) {
        final t = chainTasks[i];
        priorCards.add(makeBaseCard(t));
        hiddenByChainCollapse.add(t.id);
        for (final v in verdictByTargetTask[t.id] ?? const <FlowDiagramNode>[]) {
          priorCards.add(makeBaseCard(v));
          hiddenByChainCollapse.add(v.id);
        }
      }
      final latestVerdicts = [
        for (final v in verdictByTargetTask[latestTask.id] ?? const <FlowDiagramNode>[]) makeBaseCard(v),
      ];
      if (rootInParallelRow) {
        // 根任務位於並行分叉列：將最新輪代表卡（連同其最新驗收卡作為同分支後續）替換到根任務原槽位，讓並行額度卡留在左欄。
        hiddenByChainCollapse.add(latestTask.id);
        for (final vc in latestVerdicts) {
          hiddenByChainCollapse.add(vc.primary.id);
        }
        collapsedReplacementAtRoot[rootId] = FlowProjectedCard(
          primary: latestTask,
          reviewedTaskCode: taskCodeForRef(latestTask.reviewOf),
          priorTaskCodes: priorCodesByTaskId[latestTask.id] ?? const [],
          reworkRoundCount: latestTask.round ?? chainTasks.length,
          reworkReturnCount: totalReturns,
          cumulativeDurationMs: hasDur ? totalDur : null,
          chainRootId: rootId,
          collapsedPriorCards: priorCards,
          trailingChainCards: latestVerdicts,
        );
      } else {
        // 單線返工鏈（如場景 `e`）：前序輪次隱藏，最新輪留在原位並攜帶折疊歷史與累計耗時。
        collapsedReplacementAtRoot[latestTask.id] = FlowProjectedCard(
          primary: latestTask,
          reviewedTaskCode: taskCodeForRef(latestTask.reviewOf),
          priorTaskCodes: priorCodesByTaskId[latestTask.id] ?? const [],
          reworkRoundCount: latestTask.round ?? chainTasks.length,
          reworkReturnCount: totalReturns,
          cumulativeDurationMs: hasDur ? totalDur : null,
          chainRootId: rootId,
          collapsedPriorCards: priorCards,
        );
      }
    } else if (rootInParallelRow) {
      // 並行分叉列展開歷史時：整條返工鏈各輪與驗收依序掛在該並行分支下，保持左側額度卡並排。
      final trailing = <FlowProjectedCard>[];
      for (final v in verdictByTargetTask[chainTasks.first.id] ?? const <FlowDiagramNode>[]) {
        trailing.add(makeBaseCard(v));
        hiddenByChainCollapse.add(v.id);
      }
      for (var i = 1; i < chainTasks.length; i++) {
        final t = chainTasks[i];
        trailing.add(
          FlowProjectedCard(
            primary: t,
            reviewedTaskCode: taskCodeForRef(t.reviewOf),
            priorTaskCodes: priorCodesByTaskId[t.id] ?? const [],
            reworkRoundCount: t.round ?? (i + 1),
            reworkReturnCount: totalReturns,
            chainRootId: rootId,
          ),
        );
        hiddenByChainCollapse.add(t.id);
        for (final v in verdictByTargetTask[t.id] ?? const <FlowDiagramNode>[]) {
          trailing.add(makeBaseCard(v));
          hiddenByChainCollapse.add(v.id);
        }
      }
      collapsedReplacementAtRoot[rootId] = FlowProjectedCard(
        primary: chainTasks.first,
        reviewedTaskCode: taskCodeForRef(chainTasks.first.reviewOf),
        priorTaskCodes: priorCodesByTaskId[chainTasks.first.id] ?? const [],
        reworkRoundCount: chainTasks.first.round ?? 1,
        reworkReturnCount: totalReturns,
        chainRootId: rootId,
        trailingChainCards: trailing,
      );
    }
  }

  // 3. 依 `selected.rows` 組出過濾後的列清單。
  final projectedRows = <FlowRowBlock>[];
  for (final rawRow in selected.rows) {
    final rowCards = <FlowProjectedCard>[];
    for (final nid in rawRow) {
      if (absorbedReviewTaskIds.contains(nid)) continue;
      if (collapsedReplacementAtRoot.containsKey(nid)) {
        rowCards.add(collapsedReplacementAtRoot[nid]!);
        continue;
      }
      if (hiddenByChainCollapse.contains(nid)) continue;
      final node = byId[nid];
      if (node == null) continue;
      rowCards.add(makeBaseCard(node));
    }
    if (rowCards.isNotEmpty) {
      projectedRows.add(FlowRowBlock(cards: rowCards));
    }
  }

  // 4. 檢查前序連續已完成且無未解退回、無待決、無額度等待的單節點前綴（>= 6 項時折疊為一行，如場景 `d` 前 16 項）。
  var prefixRowCount = 0;
  final prefixCards = <FlowProjectedCard>[];
  for (final row in projectedRows) {
    if (row.cards.length != 1) break;
    final card = row.cards.single;
    final n = card.primary;
    if (!n.isCompletedCleanly ||
        n.isOpenWait ||
        n.isQuota ||
        card.reworkReturnCount > 0 ||
        card.trailingChainCards.isNotEmpty) {
      break;
    }
    prefixRowCount++;
    prefixCards.add(card);
  }

  if (prefixCards.length >= 6) {
    int? minStart;
    int? maxEnd;
    for (final c in prefixCards) {
      final s = c.primary.startedAt;
      final e = c.primary.endedAt ?? c.primary.startedAt;
      if (s != null && (minStart == null || s < minStart)) minStart = s;
      if (e != null && (maxEnd == null || e > maxEnd)) maxEnd = e;
    }
    final spanMs = (minStart != null && maxEnd != null && maxEnd >= minStart) ? (maxEnd - minStart) : null;
    final foldedMeta = _summarizeFoldedStages(prefixCards);
    return [
      FlowFoldedPrefixBlock(
        cards: prefixCards,
        expanded: prefixExpanded,
        stageCount: foldedMeta.stageCount,
        taskCount: foldedMeta.taskCount,
        spanDurationMs: spanMs,
        startAt: minStart,
        endAt: maxEnd,
        stageSummary: foldedMeta.summary,
      ),
      ...projectedRows.sublist(prefixRowCount),
    ];
  }

  return projectedRows;
}

({int stageCount, int taskCount, String summary}) _summarizeFoldedStages(List<FlowProjectedCard> cards) {
  final groups = <({String label, int count})>[];
  var taskCount = 0;
  for (final card in cards) {
    final n = card.primary;
    if (n.kind == 'task') taskCount++;
    final label = switch (n.kind) {
      'verify' => n.title.isNotEmpty ? n.title : '整合验证',
      'merge' => n.title.isNotEmpty ? n.title : '批次合入',
      'wait' => '方案确认',
      _ => flowStageLabel(n.stage),
    };
    if (groups.isNotEmpty && groups.last.label == label && n.kind == 'task') {
      final prev = groups.removeLast();
      groups.add((label: prev.label, count: prev.count + 1));
    } else {
      groups.add((label: label, count: 1));
    }
  }
  final summary = ['起点', for (final g in groups) g.count > 1 ? '${g.label} ${g.count} 项' : g.label].join(' → ');
  return (stageCount: groups.length, taskCount: taskCount, summary: summary);
}

class FlowReturnLoopAnnotation {
  const FlowReturnLoopAnnotation({required this.returnCount, required this.resolved});

  final int returnCount;
  final bool resolved;
}

/// 判斷相鄰兩列單卡區塊（`upper` 在上、`lower` 在下）之間是否存在由 `selected.edges`（`kind == 'return'`）表示的退回回路：
/// - 折疊返工鏈（如場景 `e`）：上方為最新輪已完成返工任務（如 `开发 · 第 2 轮`），其折疊歷史含 `return` 邊端點，下方為複審／驗收卡
///   → 標「退回 N 次」「已修复」（次要文字色，不用紅色）；
/// - 展開態或尚未重做完的單列退回：下方為 `return` 邊的 `source`（退回審查卡）、上方為 `target`（被退回任務卡）。
FlowReturnLoopAnnotation? matchSingleColumnReturnLoop(
  FlowDiagramSelected selected,
  FlowProjectedCard upper,
  FlowProjectedCard lower,
) {
  final returnEdges = selected.edges.where((e) => e.kind == 'return').toList();
  if (returnEdges.isEmpty) return null;

  final upperDirectIds = upper.allNodeIds;
  final lowerDirectIds = lower.allNodeIds;
  final directMatches = returnEdges
      .where((e) => lowerDirectIds.contains(e.source) && upperDirectIds.contains(e.target))
      .toList();
  if (directMatches.isNotEmpty) {
    final hasLaterDoneFix = selected.nodes.any(
      (n) => n.kind == 'task' && n.reworkOf != null && upperDirectIds.contains(n.reworkOf) && n.isCompletedCleanly,
    );
    return FlowReturnLoopAnnotation(returnCount: directMatches.length, resolved: hasLaterDoneFix);
  }

  if (upper.collapsedPriorCards.isNotEmpty) {
    final chainIds = <String>{...upper.allNodeIds, for (final p in upper.collapsedPriorCards) ...p.allNodeIds};
    final chainReturnEdges = returnEdges
        .where((e) => chainIds.contains(e.source) || chainIds.contains(e.target))
        .toList();
    if (chainReturnEdges.isNotEmpty) {
      final lowerRefTarget = lower.primary.reviewOf ?? lower.pairedTask?.reviewOf ?? lower.primary.ofNodeId;
      final isFollowUpReview =
          (lowerRefTarget != null && upper.allNodeIds.contains(lowerRefTarget)) ||
          lower.displayStage == 'review' ||
          lower.primary.kind == 'review';
      if (isFollowUpReview) {
        final count = upper.reworkReturnCount > 0 ? upper.reworkReturnCount : chainReturnEdges.length;
        return FlowReturnLoopAnnotation(returnCount: count, resolved: upper.primary.isCompletedCleanly);
      }
    }
  }

  return null;
}

/// 將後端 `selected.next`（例如 `"审查：合并前核对与视觉校对"`）整理為標題下方副標文字
/// `"下一步 · 合并前核对与视觉校对"`，去除前導階段前綴與雙重冒號。
String? formatFlowNextSubtitle(String? raw) {
  if (raw == null) return null;
  var s = raw.trim();
  if (s.isEmpty) return null;
  s = s.replaceFirst(RegExp(r'^下一步\s*[：:·]\s*'), '').trim();
  final fwIdx = s.indexOf('：');
  final hwIdx = s.indexOf(':');
  final colonIdx = fwIdx >= 0 ? fwIdx : hwIdx;
  if (colonIdx > 0 && colonIdx <= 6) {
    s = s.substring(colonIdx + 1).trim();
  }
  if (s.isEmpty) return null;
  return '下一步 · $s';
}

// ── 右欄「本需求摘要」（由新到舊，不含無記錄的「统筹关键结论」） ──

enum FlowSummaryItemTone { running, success, warning, danger, quota, neutral }

class FlowRequirementSummaryItem {
  const FlowRequirementSummaryItem({
    required this.nodeId,
    this.taskCode,
    required this.at,
    required this.title,
    this.detail,
    this.durationText,
    this.changes,
    required this.tone,
  });

  final String nodeId;
  final String? taskCode;
  final int at;
  final String title;
  final String? detail;
  final String? durationText;
  final FlowNodeChanges? changes;
  final FlowSummaryItemTone tone;
}

/// 依 `flow-impl.md` §1 產生「本需求摘要」條目：取進行中狀態、非空 `result`、驗收、關卡、驗證及合入，按**由新到舊**排列。
/// 當大需求有連續多項同批次同狀態條目（如 `d` 的 10 項並行或 13 項已完成開發）時聚合為一行摘要，避免刷屏。
List<FlowRequirementSummaryItem> buildRequirementSummaryItems(
  FlowDiagramSnapshot snapshot, {
  FlowDiagramSelected? selectedOverride,
}) {
  final selected = selectedOverride ?? snapshot.selected;
  if (selected == null) return const [];
  final memberMap = snapshot.memberById;
  final asOf = snapshot.asOf;

  // 先對同批次連續 `running` 任務（>= 3 項，如 `d` 的 10 項同時進行）與同批次連續 `done` 任務（>= 4 項）聚合，其餘逐筆列出。
  final items = <FlowRequirementSummaryItem>[];
  final groupedIds = <String>{};

  for (final row in selected.rows) {
    if (row.length >= 3) {
      final rowNodes = [for (final id in row) ?selected.nodeById[id]];
      final runningNodes = rowNodes.where((n) => n.isRunning).toList();
      if (runningNodes.length >= 3) {
        for (final n in runningNodes) {
          groupedIds.add(n.id);
        }
        final owners = {
          for (final n in runningNodes)
            if (n.ownerId != null) n.ownerId!,
        };
        final latestStart = runningNodes
            .map((n) => n.startedAt ?? 0)
            .fold<int>(0, (prev, cur) => cur > prev ? cur : prev);
        items.add(
          FlowRequirementSummaryItem(
            nodeId: runningNodes.first.id,
            at: latestStart,
            title: '${flowStageLabel(runningNodes.first.stage)}：同时进行 ${runningNodes.length} 项',
            detail: owners.isNotEmpty ? '${owners.length} 位成员并行执行中' : null,
            tone: FlowSummaryItemTone.running,
          ),
        );
      }
    }
  }

  // 同批次連續已完成且 `result` 相同的開發任務（>= 4 項，如 `d` 第 1 批 14 項）聚合為一筆批次交付記錄。
  final doneBatchBuckets = <String, List<FlowDiagramNode>>{};
  for (final n in selected.nodes) {
    if (groupedIds.contains(n.id)) continue;
    if (n.kind == 'task' && n.state == 'done' && n.batchId != null) {
      (doneBatchBuckets['${n.batchId}:${n.stage}'] ??= []).add(n);
    }
  }
  for (final bucket in doneBatchBuckets.values) {
    if (bucket.length >= 4) {
      for (final n in bucket) {
        groupedIds.add(n.id);
      }
      final latestEnd = bucket.map((n) => n.endedAt ?? n.startedAt ?? 0).fold<int>(0, math.max);
      final earliestStart = bucket
          .map((n) => n.startedAt)
          .whereType<int>()
          .fold<int?>(null, (p, c) => p == null ? c : math.min(p, c));
      final durText = (earliestStart != null && latestEnd >= earliestStart)
          ? formatFlowDuration(latestEnd - earliestStart)
          : null;
      items.add(
        FlowRequirementSummaryItem(
          nodeId: bucket.last.id,
          at: latestEnd,
          title: '${flowStageLabel(bucket.first.stage)}：已完成 ${bucket.length} 项',
          detail: _cleanOptionalInline(bucket.last.result),
          durationText: durText,
          tone: FlowSummaryItemTone.success,
        ),
      );
    }
  }

  var reworkSeq = 0;
  for (final n in selected.nodes) {
    if (groupedIds.contains(n.id)) continue;
    final ownerName = n.ownerId != null ? memberMap[n.ownerId!]?.name : null;
    final at = n.endedAt ?? n.startedAt ?? 0;
    final durMs = flowNodeElapsedMs(n, asOf: asOf);
    final durText = durMs != null ? formatFlowDuration(durMs) : null;

    switch (n.kind) {
      case 'task':
        if (n.reviewOf != null && n.state == 'done') {
          // 已完成且後面緊跟 review 定案的審查任務，由 review 定案統一呈現，避免重複兩行。
          final hasVerdict = selected.nodes.any((v) => v.kind == 'review' && v.ofNodeId == n.reviewOf);
          if (hasVerdict) continue;
        }
        if (n.isRunning) {
          items.add(
            FlowRequirementSummaryItem(
              nodeId: n.id,
              taskCode: n.taskCode,
              at: at,
              title: '${flowStageLabel(n.stage)}进行中：${cleanFlowInlineText(n.title)}',
              detail: ownerName,
              durationText: durText,
              tone: FlowSummaryItemTone.running,
            ),
          );
        } else if (n.isQueued) {
          final waitHint = n.waitingForTask != null ? '等待 ${n.waitingForTask} 完成' : null;
          final parts = [?ownerName, ?waitHint];
          items.add(
            FlowRequirementSummaryItem(
              nodeId: n.id,
              taskCode: n.taskCode,
              at: 0,
              title: '${flowStageLabel(n.stage)}排队中：${cleanFlowInlineText(n.title)}',
              detail: parts.isEmpty ? null : parts.join(' · '),
              tone: FlowSummaryItemTone.neutral,
            ),
          );
        } else if (n.isQuota) {
          final reset = n.quota?.resetsAt != null ? '预计 ${formatFlowClock(n.quota!.resetsAt!)} 重置' : null;
          items.add(
            FlowRequirementSummaryItem(
              nodeId: n.id,
              taskCode: n.taskCode,
              at: at,
              title: '额度已用尽：${cleanFlowInlineText(n.title)}',
              detail: [?ownerName, ?reset].isEmpty ? null : [?ownerName, ?reset].join(' · '),
              tone: FlowSummaryItemTone.quota,
            ),
          );
        } else if (n.state == 'failed' || n.state == 'blocked' || n.state == 'interrupted') {
          items.add(
            FlowRequirementSummaryItem(
              nodeId: n.id,
              taskCode: n.taskCode,
              at: at,
              title: '${flowStageLabel(n.stage)}异常：${cleanFlowInlineText(n.title)}',
              detail: _cleanOptionalInline(n.result) ?? ownerName,
              durationText: durText,
              tone: FlowSummaryItemTone.danger,
            ),
          );
        } else if (n.state == 'done' && n.result != null) {
          final roundLabel = (n.round != null && n.round! > 1) ? ' · 第 ${n.round} 轮' : '';
          final cleanedResult = _cleanOptionalInline(n.result) ?? cleanFlowInlineText(n.title);
          items.add(
            FlowRequirementSummaryItem(
              nodeId: n.id,
              taskCode: n.taskCode,
              at: at,
              title: '${flowStageLabel(n.stage)}$roundLabel：$cleanedResult',
              detail: ownerName,
              durationText: durText,
              changes: n.changes,
              tone: FlowSummaryItemTone.success,
            ),
          );
        }
      case 'review':
        final reviewedCode = n.ofNodeId != null ? selected.nodeById[n.ofNodeId!]?.taskCode : null;
        if (n.state == 'rework') {
          reworkSeq++;
          final must = n.counts?.must ?? 0;
          final cleanReason = _cleanOptionalInline(n.reason);
          final parts = <String>[if (must > 0) '必改 $must 项', ?cleanReason];
          items.add(
            FlowRequirementSummaryItem(
              nodeId: n.id,
              taskCode: reviewedCode,
              at: at,
              title: '第 $reworkSeq 次退回',
              detail: parts.isEmpty ? ownerName : parts.join(' · '),
              tone: FlowSummaryItemTone.danger,
            ),
          );
        } else if (n.state == 'pass') {
          items.add(
            FlowRequirementSummaryItem(
              nodeId: n.id,
              taskCode: reviewedCode,
              at: at,
              title: '审查通过',
              detail: _cleanOptionalInline(n.reason) ?? ownerName,
              tone: FlowSummaryItemTone.success,
            ),
          );
        }
      case 'wait':
        if (n.state == 'open') {
          final cleanWaitTitle = cleanFlowInlineText(n.title);
          items.add(
            FlowRequirementSummaryItem(
              nodeId: n.id,
              at: at,
              title: n.gateType == 'plan'
                  ? '方案确认：$cleanWaitTitle'
                  : n.gateType == 'rework'
                  ? cleanWaitTitle
                  : '待确认：$cleanWaitTitle',
              detail: durMs != null ? formatFlowWaitElapsed(durMs) : '等你处理',
              tone: FlowSummaryItemTone.warning,
            ),
          );
        } else if (n.state == 'resolved' && n.resolution != null) {
          items.add(
            FlowRequirementSummaryItem(
              nodeId: n.id,
              at: at,
              title: '${cleanFlowInlineText(n.title)}：${cleanFlowInlineText(n.resolution!.label)}',
              detail: _cleanOptionalInline(n.resolution!.comment),
              tone: FlowSummaryItemTone.success,
            ),
          );
        }
      case 'verify':
        final failed = n.state == 'failed';
        final cleanVerifyTitle = cleanFlowInlineText(n.title);
        items.add(
          FlowRequirementSummaryItem(
            nodeId: n.id,
            at: at,
            title: failed ? '$cleanVerifyTitle未通过' : '$cleanVerifyTitle通过',
            detail: _cleanOptionalInline(n.result),
            durationText: durText,
            tone: failed ? FlowSummaryItemTone.danger : FlowSummaryItemTone.success,
          ),
        );
      case 'merge':
        if (n.state == 'done') {
          items.add(
            FlowRequirementSummaryItem(
              nodeId: n.id,
              at: at,
              title: cleanFlowInlineText(n.title),
              detail: n.mergedCommit != null ? '提交 ${n.mergedCommit}' : _cleanOptionalInline(n.result),
              tone: FlowSummaryItemTone.success,
            ),
          );
        }
    }
  }

  // 按時刻由新到舊排序（同毫秒時後發生的步驟排在前面）。
  final indexed = [for (var i = 0; i < items.length; i++) (idx: i, item: items[i])];
  indexed.sort((a, b) {
    final cmp = b.item.at.compareTo(a.item.at);
    if (cmp != 0) return cmp;
    return b.idx.compareTo(a.idx);
  });
  return [for (final entry in indexed) entry.item];
}
