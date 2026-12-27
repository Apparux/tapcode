// 團隊流程頁「按时间」視圖的資料模型與純函式：
// - 解析 GET /api/v1/teams/{id}/timeline 回傳的結構化快照；
// - 能力判斷 teamTimelineSupported(capabilities) 與時間範圍枚舉；
// - 依（成員、任務）彙總全部段落：進行中（含兩輪之間暫時停下）一律留在「正在进行」，已結束任務只列一筆於「最近完成与节点」；
// - 順序固定為：在等你 → 正在進行 → 按最後結束時刻倒序的分時段完成與節點流（含團隊空檔折疊、跨日日期標示）；
// - paused 視為灰色「已暂停」而非失敗；忙碌時段自動收合超出上限的一般項目，失敗／受阻任務與失敗驗證永不收合；
// - 單項展開僅讀取接口實際記錄的派工、續派與回報事件，不自行推測未記錄欄位。
import 'dart:math' as math;

import 'member_color.dart';

/// 判斷後端 `/info` 的 `capabilities` 是否宣告支援團隊時間線（`teamTimeline >= 1` 或 `true`）。
bool teamTimelineSupported(Map<String, Object?> capabilities) => switch (capabilities['teamTimeline']) {
  final num v => v >= 1,
  true => true,
  _ => false,
};

/// 流程分頁頂部的兩種檢視模式（預設 `byRequirement`，依伺服器與團隊記憶）。
enum TeamFlowMode {
  byRequirement,
  byTime;

  String get label => switch (this) {
    TeamFlowMode.byRequirement => '按需求',
    TeamFlowMode.byTime => '按时间',
  };
}

TeamFlowMode teamFlowModeFromName(String? raw) =>
    raw == TeamFlowMode.byTime.name ? TeamFlowMode.byTime : TeamFlowMode.byRequirement;

/// 時間線支援的四種查詢時間範圍（預設近 24 小時）。
enum TimelineRange {
  hours6('6h', '近 6 小时', 6 * 3600 * 1000),
  hours24('24h', '近 24 小时', 24 * 3600 * 1000),
  days3('3d', '近 3 天', 3 * 24 * 3600 * 1000),
  days7('7d', '近 7 天', 7 * 24 * 3600 * 1000);

  const TimelineRange(this.id, this.label, this.durationMs);

  final String id;
  final String label;
  final int durationMs;
}

TimelineRange timelineRangeFromId(String? raw) {
  for (final item in TimelineRange.values) {
    if (item.id == raw || item.name == raw) return item;
  }
  return TimelineRange.hours24;
}

int _int(Object? v, [int fallback = 0]) => switch (v) {
  final int n => n,
  final num n => n.toInt(),
  final String s => int.tryParse(s) ?? fallback,
  _ => fallback,
};

int? _optInt(Object? v) => switch (v) {
  final int n => n,
  final num n => n.toInt(),
  final String s => int.tryParse(s),
  _ => null,
};

String _str(Object? v, [String fallback = '']) => v is String ? v : fallback;

String? _optStr(Object? v) => v is String && v.isNotEmpty ? v : null;

bool _bool(Object? v, [bool fallback = false]) => v is bool ? v : fallback;

/// 時間線快照中的一位成員（現任或範圍內有紀錄的已離開成員）。
class TimelineMember {
  const TimelineMember({
    required this.sessionId,
    required this.name,
    required this.role,
    required this.agent,
    this.colorIndex,
    this.left = false,
  });

  factory TimelineMember.fromJson(Map<String, dynamic> json) => TimelineMember(
    sessionId: _str(json['sessionId']),
    name: _str(json['name'], '成员'),
    role: _str(json['role'], 'member'),
    agent: _str(json['agent']),
    colorIndex: _optInt(json['colorIndex']),
    left: _bool(json['left']),
  );

  final String sessionId;
  final String name;
  final String role;
  final String agent;
  final int? colorIndex;
  final bool left;

  bool get isLeader => role == 'leader' || role == 'acting_leader';
}

/// 成員的一段任務工作時段（原始 attempt 紀錄）。
class TimelineSegment {
  const TimelineSegment({
    required this.id,
    required this.sessionId,
    required this.taskId,
    required this.taskCode,
    required this.title,
    this.stage,
    this.reworkOf,
    required this.start,
    this.end,
    required this.open,
    required this.taskStatus,
  });

  factory TimelineSegment.fromJson(Map<String, dynamic> json) => TimelineSegment(
    id: _str(json['id']),
    sessionId: _str(json['sessionId']),
    taskId: _str(json['taskId']),
    taskCode: _str(json['taskCode']),
    title: _str(json['title']),
    stage: _optStr(json['stage']),
    reworkOf: _optStr(json['reworkOf']),
    start: _int(json['start']),
    end: _optInt(json['end']),
    open: _bool(json['open']),
    taskStatus: _str(json['taskStatus']),
  );

  final String id;
  final String sessionId;
  final String taskId;
  final String taskCode;
  final String title;
  final String? stage;
  final String? reworkOf;
  final int start;
  final int? end;
  final bool open;
  final String taskStatus;

  /// 僅 `failed` 與 `blocked` 屬於失敗／受阻（危險紅）；`paused` 為一般暫停（灰色），不算失敗。
  bool get isFailedOrBlocked => taskStatus == 'failed' || taskStatus == 'blocked';

  /// 用於判斷是否屬於同一件任務的穩定鍵（優先使用 `taskId`，無 `taskId` 時退回 `taskCode`）。
  String get taskKey => taskId.isNotEmpty ? 'id:$taskId' : (taskCode.isNotEmpty ? 'code:$taskCode' : '');

  int visualEnd(int nowMs) => end ?? (open ? math.max(start, nowMs) : start);
}

/// 成員之間的單筆事件（派工 `dispatch`、回報 `report`、使用者訊息 `user`）。
class TimelineLink {
  const TimelineLink({
    required this.seq,
    required this.kind,
    required this.from,
    required this.to,
    required this.at,
    this.taskCode,
    required this.text,
  });

  factory TimelineLink.fromJson(Map<String, dynamic> json) => TimelineLink(
    seq: _int(json['seq']),
    kind: _str(json['kind']),
    from: _str(json['from']),
    to: _str(json['to']),
    at: _int(json['at']),
    taskCode: _optStr(json['taskCode']),
    text: _str(json['text']),
  );

  final int seq;
  final String kind;
  final String from;
  final String to;
  final int at;
  final String? taskCode;
  final String text;
}

/// 等使用者批准、回答或決定的等待區段。
class TimelineWait {
  const TimelineWait({
    required this.id,
    required this.kind,
    required this.sessionId,
    required this.start,
    this.end,
    required this.open,
    required this.summary,
  });

  factory TimelineWait.fromJson(Map<String, dynamic> json) => TimelineWait(
    id: _str(json['id']),
    kind: _str(json['kind'], 'approval'),
    sessionId: _str(json['sessionId']),
    start: _int(json['start']),
    end: _optInt(json['end']),
    open: _bool(json['open']),
    summary: _str(json['summary']),
  );

  final String id;
  final String kind;
  final String sessionId;
  final int start;
  final int? end;
  final bool open;
  final String summary;

  String get kindLabel => switch (kind) {
    'question' => '等待回答',
    'decision' => '等待决定',
    _ => '等待批准',
  };

  int visualEnd(int nowMs) => end ?? (open ? math.max(start, nowMs) : start);

  int? durationMs(int nowMs) {
    if (end != null) return math.max(0, end! - start);
    if (open) return math.max(0, nowMs - start);
    return null;
  }
}

/// 團隊驗證工作紀錄。
class TimelineVerify {
  const TimelineVerify({required this.id, required this.name, required this.status, required this.start, this.end});

  factory TimelineVerify.fromJson(Map<String, dynamic> json) => TimelineVerify(
    id: _str(json['id']),
    name: _str(json['name'], '验证'),
    status: _str(json['status']),
    start: _int(json['start']),
    end: _optInt(json['end']),
  );

  final String id;
  final String name;
  final String status;
  final int start;
  final int? end;

  bool get isPassed => status == 'passed' || status == 'done' || status == 'succeeded';
  bool get isFailed => status == 'failed' || status == 'error' || status == 'timed_out';
  bool get isRunning => status == 'running' || status == 'queued' || (end == null && !isPassed && !isFailed);

  String get statusLabel => isPassed
      ? '验证通过'
      : isFailed
      ? '验证失败'
      : '验证进行中';

  int visualEnd(int nowMs) => end ?? (isRunning ? math.max(start, nowMs) : start);

  int? durationMs(int nowMs) {
    if (end != null) return math.max(0, end! - start);
    if (isRunning) return math.max(0, nowMs - start);
    return null;
  }
}

/// 批次或需求里程碑標記。
class TimelineMark {
  const TimelineMark({required this.kind, required this.ref, required this.title, required this.at});

  factory TimelineMark.fromJson(Map<String, dynamic> json) =>
      TimelineMark(kind: _str(json['kind']), ref: _str(json['ref']), title: _str(json['title']), at: _int(json['at']));

  final String kind;
  final String ref;
  final String title;
  final int at;

  String get kindLabel => switch (kind) {
    'batchStarted' => '批次开始',
    'batchMerged' => '批次已合入',
    'requirementDone' => '需求已完成',
    _ => kind,
  };

  /// 單行顯示標題：優先使用後端記錄的 `title`，並附上未包含的 `ref` 與狀態標籤。
  String get displayTitle {
    final label = switch (kind) {
      'batchMerged' => ref.isNotEmpty ? '批次 $ref 已合入' : '批次已合入',
      'batchStarted' => ref.isNotEmpty ? '批次 $ref 开始' : '批次开始',
      'requirementDone' => ref.isNotEmpty ? '需求 $ref 已完成' : '需求已完成',
      _ => ref.isNotEmpty ? '$ref $kindLabel' : kindLabel,
    };
    if (title.isEmpty || title == label || title == ref) return label;
    if (ref.isNotEmpty && title.contains(ref)) return title;
    return '$label · $title';
  }
}

/// `GET /api/v1/teams/{id}/timeline` 完整快照。
class TimelineSnapshot {
  const TimelineSnapshot({
    required this.schema,
    required this.teamId,
    required this.asOf,
    required this.revision,
    required this.lastSeq,
    required this.digest,
    required this.from,
    required this.to,
    this.earliest,
    required this.truncated,
    required this.members,
    required this.segments,
    required this.links,
    required this.waits,
    required this.verifies,
    required this.marks,
  });

  factory TimelineSnapshot.fromJson(Map<String, dynamic> json) {
    List<T> parseList<T>(Object? raw, T Function(Map<String, dynamic>) fn) {
      if (raw is! List) return const [];
      return [
        for (final item in raw)
          if (item is Map) fn(item.cast<String, dynamic>()),
      ];
    }

    final asOf = _int(json['asOf']);
    return TimelineSnapshot(
      schema: _int(json['schema'], 1),
      teamId: _str(json['teamId']),
      asOf: asOf,
      revision: _int(json['revision']),
      lastSeq: _int(json['lastSeq']),
      digest: _str(json['digest']),
      from: _int(json['from']),
      to: _int(json['to'], asOf),
      earliest: _optInt(json['earliest']),
      truncated: _bool(json['truncated']),
      members: parseList(json['members'], TimelineMember.fromJson),
      segments: parseList(json['segments'], TimelineSegment.fromJson),
      links: parseList(json['links'], TimelineLink.fromJson),
      waits: parseList(json['waits'], TimelineWait.fromJson),
      verifies: parseList(json['verifies'], TimelineVerify.fromJson),
      marks: parseList(json['marks'], TimelineMark.fromJson),
    );
  }

  final int schema;
  final String teamId;
  final int asOf;
  final int revision;
  final int lastSeq;
  final String digest;
  final int from;
  final int to;
  final int? earliest;
  final bool truncated;
  final List<TimelineMember> members;
  final List<TimelineSegment> segments;
  final List<TimelineLink> links;
  final List<TimelineWait> waits;
  final List<TimelineVerify> verifies;
  final List<TimelineMark> marks;

  bool get isEmpty => segments.isEmpty && links.isEmpty && waits.isEmpty && verifies.isEmpty && marks.isEmpty;

  TimelineMember? memberBySession(String sessionId) {
    for (final m in members) {
      if (m.sessionId == sessionId) return m;
    }
    return null;
  }

  /// 依成員順序建立非統籌、未離隊成員的色號查表（已離開成員不補色號且不影響現任成員補號）。
  Map<String, int> memberColorMap() => memberColorIndicesOf(
    members.where((m) => !m.left),
    idOf: (m) => m.sessionId,
    isLeaderOf: (m) => m.isLeader,
    colorIndexOf: (m) => m.colorIndex,
  );
}

/// 同一成員在同一件任務上的全部工作段落彙總項目：
/// - 同一成員同一任務只產生一筆（中間插做別的任務也不拆成兩筆）；
/// - 中途轉派時，不同成員各自持有一筆；
/// - [inProgress] 為真時（包含 `hasOpenSegment`，或任務狀態仍為進行中且目前歸屬該成員但兩輪之間暫時停下）一律置於「正在进行」，絕不落入完成區。
class TimelineTaskRun {
  const TimelineTaskRun({
    required this.id,
    required this.sessionId,
    required this.taskId,
    required this.taskCode,
    required this.title,
    this.stage,
    this.reworkOf,
    required this.start,
    this.lastEnd,
    required this.hasOpenSegment,
    required this.inProgress,
    required this.taskStatus,
    required this.rounds,
  });

  final String id;
  final String sessionId;
  final String taskId;
  final String taskCode;
  final String title;
  final String? stage;
  final String? reworkOf;

  /// 首段開始時間。
  final int start;

  /// 已結束段落中的最後結束時刻（所有段落都未記錄 end 時為 null）。
  final int? lastEnd;

  /// 目前是否有正在執行的開放段落（`seg.open == true`）。
  final bool hasOpenSegment;

  /// 任務是否仍處於「正在进行」（含正在執行，或任務尚未結束而在兩輪之間停下）。
  final bool inProgress;

  final String taskStatus;
  final List<TimelineSegment> rounds;

  int get roundCount => rounds.length;

  String get taskKey => rounds.first.taskKey;

  /// 任務仍在進行中，但該成員上一輪已結束、尚未進入下一輪（不含已明確暫停的任務；顯示灰點與「已停下 …」）。
  bool get isStoppedBetweenRounds => inProgress && !hasOpenSegment && !isPaused;

  /// 僅 `failed` 與 `blocked` 為失敗／受阻（危險紅）；`paused` 屬於進行中暫停，不算失敗。
  bool get isFailed => taskStatus == 'failed' || taskStatus == 'blocked';

  bool get isPaused => taskStatus == 'paused';

  bool get isCancelled => taskStatus == 'cancelled';

  /// 已結束任務的非正常完成狀態標籤（`cancelled` 為灰色說明標籤，`failed`／`blocked` 為危險紅標籤）。
  String? get statusBadgeLabel => switch (taskStatus) {
    'failed' => '失败',
    'blocked' => '受阻',
    'cancelled' => '已取消',
    _ => null,
  };

  /// 顯示用主標題：無任務名稱時退回任務編號或「未命名任务」。
  String get displayTitle {
    if (title.isNotEmpty) return title;
    if (taskCode.isNotEmpty) return taskCode;
    return '未命名任务';
  }

  /// 已結束項目在完成流中的排列時刻（最後結束的時刻，缺省退回最後一段起點）。
  int get completedAt => lastEnd ?? rounds.last.start;

  /// 兩輪之間停下的持續毫秒數。
  int stoppedDurationMs(int nowMs) {
    final anchor = lastEnd ?? rounds.last.start;
    return math.max(0, nowMs - anchor);
  }

  /// 全部段落的累計實際工作時長（合併重疊區間後加總，不把中間插做別項任務或長空檔灌入用時）。
  int totalDurationMs(int nowMs) {
    if (rounds.isEmpty) return 0;
    final ivs = <({int start, int end})>[
      for (final r in rounds) (start: r.start, end: math.max(r.start, r.visualEnd(nowMs))),
    ]..sort((a, b) => a.start.compareTo(b.start));

    var total = 0;
    var curStart = ivs.first.start;
    var curEnd = ivs.first.end;
    for (var i = 1; i < ivs.length; i++) {
      final next = ivs[i];
      if (next.start <= curEnd) {
        if (next.end > curEnd) curEnd = next.end;
      } else {
        total += curEnd - curStart;
        curStart = next.start;
        curEnd = next.end;
      }
    }
    total += curEnd - curStart;
    return math.max(0, total);
  }
}

bool _isTaskStatusInProgress(String status) =>
    status == 'running' ||
    status == 'waiting_approval' ||
    status == 'queued' ||
    status == 'pending' ||
    status == 'paused';

/// 將原始段落依 `(sessionId, taskKey)` 彙總為任務項目：
/// - 同一成員同一任務不論中間是否穿插其他任務，一律合併為單一 [TimelineTaskRun]；
/// - 中途轉派時，不同 `sessionId` 各自保留一筆，只有最後接手的成員在任務仍進行中時標為 [TimelineTaskRun.inProgress]；
/// - 任務仍處於進行中但目前沒有 `open` 段落時，保留 `inProgress: true, hasOpenSegment: false`（供畫面顯示灰點與「已停下 …」）。
List<TimelineTaskRun> mergeTimelineTaskRuns(List<TimelineSegment> segments) {
  if (segments.isEmpty) return const [];
  final sorted = [...segments]
    ..sort((a, b) {
      final byStart = a.start.compareTo(b.start);
      if (byStart != 0) return byStart;
      if (a.open != b.open) return a.open ? 1 : -1;
      final byEnd = (a.end ?? a.start).compareTo(b.end ?? b.start);
      if (byEnd != 0) return byEnd;
      return a.id.compareTo(b.id);
    });

  // 記錄每個 taskKey 最後一段是由哪位成員執行，確保中途轉派的進行中任務不會在舊成員與新成員同時列為進行中。
  final latestOwnerByTask = <String, String>{};
  for (final seg in sorted) {
    final key = seg.taskKey;
    if (key.isNotEmpty) {
      latestOwnerByTask[key] = seg.sessionId;
    }
  }

  final grouped = <String, List<TimelineSegment>>{};
  final orderKeys = <String>[];
  for (final seg in sorted) {
    final tKey = seg.taskKey.isNotEmpty ? seg.taskKey : 'seg:${seg.id}';
    final groupKey = '${seg.sessionId}::$tKey';
    final bucket = grouped[groupKey];
    if (bucket == null) {
      grouped[groupKey] = [seg];
      orderKeys.add(groupKey);
    } else {
      bucket.add(seg);
    }
  }

  final result = <TimelineTaskRun>[];
  for (final groupKey in orderKeys) {
    final rounds = grouped[groupKey]!;
    final first = rounds.first;
    final last = rounds.last;
    final hasOpen = rounds.any((r) => r.open);
    int? maxEnd;
    for (final r in rounds) {
      if (r.end != null && (maxEnd == null || r.end! > maxEnd)) {
        maxEnd = r.end!;
      }
    }
    var bestTitle = '';
    for (final r in rounds.reversed) {
      if (r.title.isNotEmpty) {
        bestTitle = r.title;
        break;
      }
    }
    final tKey = first.taskKey;
    final isLatestOwner = tKey.isEmpty || latestOwnerByTask[tKey] == first.sessionId;
    final inProgress = hasOpen || (_isTaskStatusInProgress(last.taskStatus) && isLatestOwner);

    result.add(
      TimelineTaskRun(
        id: 'run:${first.sessionId}:${tKey.isNotEmpty ? tKey : first.id}',
        sessionId: first.sessionId,
        taskId: last.taskId.isNotEmpty ? last.taskId : first.taskId,
        taskCode: last.taskCode.isNotEmpty ? last.taskCode : first.taskCode,
        title: bestTitle,
        stage: last.stage ?? first.stage,
        reworkOf: last.reworkOf ?? first.reworkOf,
        start: first.start,
        lastEnd: maxEnd,
        hasOpenSegment: hasOpen,
        inProgress: inProgress,
        taskStatus: last.taskStatus,
        rounds: List.unmodifiable(rounds),
      ),
    );
  }
  return result;
}

/// 任務展開區內的一筆已記錄過程事件（僅取自 `/timeline` 的 `links`，不推測未記錄資訊）。
enum TimelineProcessKind {
  dispatch('派工'),
  followup('续派'),
  report('回报');

  const TimelineProcessKind(this.label);
  final String label;
}

class TimelineProcessStep {
  const TimelineProcessStep({required this.seq, required this.kind, required this.at, required this.text});

  final int seq;
  final TimelineProcessKind kind;
  final int at;
  final String text;
}

/// 從快照的 `links` 提取屬於指定 [run]（該成員在該任務上）的派工、續派與回報紀錄。
List<TimelineProcessStep> buildTaskProcessSteps(TimelineTaskRun run, List<TimelineLink> allLinks) {
  if (run.taskCode.isEmpty || allLinks.isEmpty) return const [];

  final matched = <TimelineLink>[];
  for (final link in allLinks) {
    if (link.taskCode != run.taskCode) continue;
    final isDispatchToMember = link.kind == 'dispatch' && link.to == run.sessionId;
    final isReportFromMember = link.kind == 'report' && link.from == run.sessionId;
    if (!isDispatchToMember && !isReportFromMember) continue;
    matched.add(link);
  }
  if (matched.isEmpty) return const [];

  matched.sort((a, b) {
    final byAt = a.at.compareTo(b.at);
    if (byAt != 0) return byAt;
    return a.seq.compareTo(b.seq);
  });

  var seenDispatch = false;
  final steps = <TimelineProcessStep>[];
  for (final link in matched) {
    final TimelineProcessKind kind;
    if (link.kind == 'dispatch') {
      kind = seenDispatch ? TimelineProcessKind.followup : TimelineProcessKind.dispatch;
      seenDispatch = true;
    } else {
      kind = TimelineProcessKind.report;
    }
    steps.add(TimelineProcessStep(seq: link.seq, kind: kind, at: link.at, text: link.text.trim()));
  }
  return steps;
}

/// 完成與節點流中的單筆記錄（已結束任務、驗證結果、批次／需求里程碑）。
sealed class TimelineStreamEntry {
  const TimelineStreamEntry();

  String get entryKey;
  int get eventAt;
  bool get isCritical;
}

class TimelineStreamTask extends TimelineStreamEntry {
  const TimelineStreamTask(this.run);

  final TimelineTaskRun run;

  @override
  String get entryKey => run.id;

  @override
  int get eventAt => run.completedAt;

  @override
  bool get isCritical => run.isFailed;
}

class TimelineStreamVerify extends TimelineStreamEntry {
  const TimelineStreamVerify(this.verify);

  final TimelineVerify verify;

  @override
  String get entryKey => 'verify:${verify.id}';

  @override
  int get eventAt => verify.end ?? verify.start;

  @override
  bool get isCritical => verify.isFailed;
}

class TimelineStreamMark extends TimelineStreamEntry {
  const TimelineStreamMark(this.mark);

  final TimelineMark mark;

  @override
  String get entryKey => 'mark:${mark.kind}:${mark.ref}:${mark.at}';

  @override
  int get eventAt => mark.at;

  @override
  bool get isCritical => false;
}

/// 分時段區塊或團隊空檔分隔區塊。
sealed class TimelineStreamBlock {
  const TimelineStreamBlock();
}

class TimelineIdleGapBlock extends TimelineStreamBlock {
  const TimelineIdleGapBlock({required this.startMs, required this.endMs}) : durationMs = endMs - startMs;

  final int startMs;
  final int endMs;
  final int durationMs;
}

class TimelineBucketBlock extends TimelineStreamBlock {
  const TimelineBucketBlock({
    required this.id,
    required this.startMs,
    required this.endMs,
    required this.headerTitle,
    required this.headerSummary,
    required this.allEntries,
    required this.visibleEntries,
    required this.foldedEntries,
  });

  final String id;
  final int startMs;
  final int endMs;
  final String headerTitle;
  final String headerSummary;
  final List<TimelineStreamEntry> allEntries;

  /// 預設展開顯示的項目（含所有失敗／受阻任務與失敗驗證，絕不被收合）。
  final List<TimelineStreamEntry> visibleEntries;

  /// 忙碌時收進「展开本时段其余 N 项」的一般項目（皆為非失敗項）。
  final List<TimelineStreamEntry> foldedEntries;
}

/// 將單一時段內的項目切分為預設可見與收合清單：
/// - 前 [maxVisible] 筆保留可見；
/// - 超過上限的部分中，凡 `isCritical == true`（失敗／受阻任務、失敗驗證）一律留在 [visible] 原位；
/// - 僅當可收合的一般項目不少於 2 筆時才收合。
({List<TimelineStreamEntry> visible, List<TimelineStreamEntry> folded}) partitionBucketEntries(
  List<TimelineStreamEntry> entries, {
  int maxVisible = 5,
}) {
  if (entries.length <= maxVisible) {
    return (visible: entries, folded: const []);
  }
  final candidateFolded = <TimelineStreamEntry>[];
  for (var i = maxVisible; i < entries.length; i++) {
    if (!entries[i].isCritical) {
      candidateFolded.add(entries[i]);
    }
  }
  if (candidateFolded.length < 2) {
    return (visible: entries, folded: const []);
  }
  final visible = <TimelineStreamEntry>[
    for (var i = 0; i < entries.length; i++)
      if (i < maxVisible || entries[i].isCritical) entries[i],
  ];
  return (visible: visible, folded: candidateFolded);
}

/// 時間線視圖的完整純函式投影結果。
class TimelineViewModel {
  const TimelineViewModel({
    required this.openWaits,
    required this.runningTasks,
    required this.allRuns,
    required this.blocks,
    required this.endedTaskCount,
    required this.inactiveMemberCount,
    required this.filterableMembers,
  });

  final List<TimelineWait> openWaits;
  final List<TimelineTaskRun> runningTasks;
  final List<TimelineTaskRun> allRuns;
  final List<TimelineStreamBlock> blocks;

  /// 已結束任務筆數（按任務彙總計數，不按原始段落數）。
  final int endedTaskCount;
  final int inactiveMemberCount;
  final List<TimelineMember> filterableMembers;

  bool get hasAnyVisibleContent => openWaits.isNotEmpty || runningTasks.isNotEmpty || blocks.isNotEmpty;
}

/// 由 [TimelineSnapshot] 計算時間線視圖的顯示模型（純函式）。
TimelineViewModel buildTimelineViewModel(
  TimelineSnapshot snapshot, {
  required int nowMs,
  required int tzOffsetMinutes,
  String? memberSessionId,
  int defaultBucketVisible = 5,
  int idleGapThresholdMs = 30 * 60 * 1000,
  int bucketHours = 3,
}) {
  final allRuns = mergeTimelineTaskRuns(snapshot.segments);
  final filterMember = (memberSessionId != null && memberSessionId.isNotEmpty) ? memberSessionId : null;

  // 1. 開放中的等待（按等待起始時間由早到晚排列，等最久的在最前）。
  final openWaits = [
    for (final w in snapshot.waits)
      if (w.open && (filterMember == null || w.sessionId.isEmpty || w.sessionId == filterMember)) w,
  ]..sort((a, b) => a.start.compareTo(b.start));

  // 2. 正在進行的任務（正在執行排前，兩輪之間停下的排中，已暫停的排後；同類按開始時間排序）。
  int runningRank(TimelineTaskRun r) {
    if (r.hasOpenSegment && !r.isPaused) return 0;
    if (r.isPaused) return 2;
    return 1;
  }

  final runningTasks =
      [
        for (final r in allRuns)
          if (r.inProgress && (filterMember == null || r.sessionId == filterMember)) r,
      ]..sort((a, b) {
        final byRank = runningRank(a).compareTo(runningRank(b));
        if (byRank != 0) return byRank;
        return a.start.compareTo(b.start);
      });

  // 3. 已結束的任務（完成、取消、失敗、受阻），絕不包含仍在進行中或已暫停的任務。
  final endedRuns = [
    for (final r in allRuns)
      if (!r.inProgress && (filterMember == null || r.sessionId == filterMember)) r,
  ];

  final streamEntries = <TimelineStreamEntry>[
    for (final r in endedRuns) TimelineStreamTask(r),
    if (filterMember == null)
      for (final v in snapshot.verifies) TimelineStreamVerify(v),
    if (filterMember == null)
      for (final m in snapshot.marks) TimelineStreamMark(m),
  ];

  int kindOrder(TimelineStreamEntry e) => switch (e) {
    TimelineStreamMark() => 0,
    TimelineStreamVerify() => 1,
    TimelineStreamTask() => 2,
  };

  streamEntries.sort((a, b) {
    final byTime = b.eventAt.compareTo(a.eventAt);
    if (byTime != 0) return byTime;
    return kindOrder(a).compareTo(kindOrder(b));
  });

  // 4. 計算團隊（或所選成員）大於 30 分鐘的共同空檔區間（以各原始段落、等待與驗證真實時段為準）。
  final activityIntervals = <({int start, int end})>[
    for (final s in snapshot.segments)
      if (filterMember == null || s.sessionId == filterMember) (start: s.start, end: s.visualEnd(nowMs)),
    for (final w in snapshot.waits)
      if (filterMember == null || w.sessionId == filterMember) (start: w.start, end: w.visualEnd(nowMs)),
    if (filterMember == null)
      for (final v in snapshot.verifies) (start: v.start, end: v.visualEnd(nowMs)),
    if (filterMember == null)
      for (final m in snapshot.marks) (start: m.at, end: m.at),
  ];

  final idleGaps = _computeIdleGaps(activityIntervals, thresholdMs: idleGapThresholdMs);

  // 5. 將倒序的 streamEntries 依空檔與本地時間分段切為區塊。
  final blocks = <TimelineStreamBlock>[];
  if (streamEntries.isNotEmpty) {
    final tzMs = tzOffsetMinutes * 60 * 1000;
    final bucketSpanMs = math.max(1, bucketHours) * 3600 * 1000;

    final newestEntryAt = streamEntries.first.eventAt;
    for (final gap in idleGaps.reversed) {
      if (gap.start >= newestEntryAt && (runningTasks.isNotEmpty || openWaits.isNotEmpty)) {
        blocks.add(TimelineIdleGapBlock(startMs: gap.start, endMs: gap.end));
        break;
      }
    }

    var clusterStart = 0;
    while (clusterStart < streamEntries.length) {
      var clusterEnd = streamEntries.length;
      ({int start, int end})? gapAfterCluster;
      for (var i = clusterStart; i + 1 < streamEntries.length; i++) {
        final newerAt = streamEntries[i].eventAt;
        final olderAt = streamEntries[i + 1].eventAt;
        final between = _findGapBetween(idleGaps, olderAt: olderAt, newerAt: newerAt);
        if (between != null) {
          clusterEnd = i + 1;
          gapAfterCluster = between;
          break;
        }
      }

      final cluster = streamEntries.sublist(clusterStart, clusterEnd);
      blocks.addAll(
        _sliceClusterIntoBuckets(
          cluster,
          nowMs: nowMs,
          tzMs: tzMs,
          bucketSpanMs: bucketSpanMs,
          defaultBucketVisible: defaultBucketVisible,
        ),
      );

      if (gapAfterCluster != null) {
        blocks.add(TimelineIdleGapBlock(startMs: gapAfterCluster.start, endMs: gapAfterCluster.end));
      }
      clusterStart = clusterEnd;
    }
  }

  // 6. 可篩選成員清單與無活動成員計數。
  final activeSessions = <String>{
    for (final s in snapshot.segments) s.sessionId,
    for (final w in snapshot.waits)
      if (w.sessionId.isNotEmpty) w.sessionId,
  };
  final filterableMembers = <TimelineMember>[
    for (final m in snapshot.members)
      if (!m.left || activeSessions.contains(m.sessionId)) m,
  ];
  final inactiveMemberCount = filterMember == null
      ? snapshot.members.where((m) => !m.left && !m.isLeader && !activeSessions.contains(m.sessionId)).length
      : 0;

  return TimelineViewModel(
    openWaits: openWaits,
    runningTasks: runningTasks,
    allRuns: allRuns,
    blocks: blocks,
    endedTaskCount: endedRuns.length,
    inactiveMemberCount: inactiveMemberCount,
    filterableMembers: filterableMembers,
  );
}

List<({int start, int end})> _computeIdleGaps(List<({int start, int end})> intervals, {required int thresholdMs}) {
  if (intervals.length < 2) return const [];
  final sorted = [for (final iv in intervals) (start: math.min(iv.start, iv.end), end: math.max(iv.start, iv.end))]
    ..sort((a, b) => a.start.compareTo(b.start));

  final merged = <({int start, int end})>[];
  for (final iv in sorted) {
    if (merged.isEmpty || iv.start > merged.last.end) {
      merged.add(iv);
    } else if (iv.end > merged.last.end) {
      merged[merged.length - 1] = (start: merged.last.start, end: iv.end);
    }
  }

  final gaps = <({int start, int end})>[];
  for (var i = 0; i + 1 < merged.length; i++) {
    final gapStart = merged[i].end;
    final gapEnd = merged[i + 1].start;
    if (gapEnd - gapStart > thresholdMs) {
      gaps.add((start: gapStart, end: gapEnd));
    }
  }
  return gaps;
}

({int start, int end})? _findGapBetween(
  List<({int start, int end})> gaps, {
  required int olderAt,
  required int newerAt,
}) {
  for (var i = gaps.length - 1; i >= 0; i--) {
    final g = gaps[i];
    if (g.start >= olderAt && g.end <= newerAt) return g;
  }
  return null;
}

List<TimelineBucketBlock> _sliceClusterIntoBuckets(
  List<TimelineStreamEntry> clusterDesc, {
  required int nowMs,
  required int tzMs,
  required int bucketSpanMs,
  required int defaultBucketVisible,
}) {
  if (clusterDesc.isEmpty) return const [];

  int bucketSlotOf(int utcMs) => (utcMs + tzMs) ~/ bucketSpanMs;

  final groups = <(int, List<TimelineStreamEntry>)>[];
  for (final entry in clusterDesc) {
    final slot = bucketSlotOf(entry.eventAt);
    if (groups.isNotEmpty && groups.last.$1 == slot) {
      groups.last.$2.add(entry);
    } else {
      groups.add((slot, [entry]));
    }
  }

  final nowSlot = bucketSlotOf(nowMs);
  final out = <TimelineBucketBlock>[];

  for (final (slot, entries) in groups) {
    final slotStartUtc = slot * bucketSpanMs - tzMs;
    final slotEndUtc = (slot + 1) * bucketSpanMs - tzMs;
    final reachesNow = slot == nowSlot || slotEndUtc >= nowMs;
    final displayEndUtc = reachesNow ? nowMs : slotEndUtc;

    final title = formatTimelineBucketTitle(
      startMs: slotStartUtc,
      endMs: displayEndUtc,
      nowMs: nowMs,
      tzMs: tzMs,
      reachesNow: reachesNow,
    );

    var doneTasks = 0;
    var failedCount = 0;
    var cancelledCount = 0;
    var mergedBatches = 0;
    for (final e in entries) {
      switch (e) {
        case TimelineStreamTask(:final run):
          if (run.isFailed) {
            failedCount++;
          } else if (run.isCancelled) {
            cancelledCount++;
          } else {
            doneTasks++;
          }
        case TimelineStreamVerify(:final verify):
          if (verify.isFailed) failedCount++;
        case TimelineStreamMark(:final mark):
          if (mark.kind == 'batchMerged') mergedBatches++;
      }
    }
    final summaryParts = <String>[
      if (doneTasks > 0) '$doneTasks 项完成',
      if (cancelledCount > 0) '$cancelledCount 项已取消',
      if (mergedBatches > 0) '$mergedBatches 个批次合入',
      if (failedCount > 0) '$failedCount 项异常',
    ];
    final partitioned = partitionBucketEntries(entries, maxVisible: defaultBucketVisible);

    out.add(
      TimelineBucketBlock(
        id: 'bucket:$slot:${entries.first.eventAt}',
        startMs: slotStartUtc,
        endMs: displayEndUtc,
        headerTitle: title,
        headerSummary: summaryParts.join(' · '),
        allEntries: entries,
        visibleEntries: partitioned.visible,
        foldedEntries: partitioned.folded,
      ),
    );
  }
  return out;
}

int _localDayIndex(int utcMs, int tzMs) => (utcMs + tzMs) ~/ (24 * 3600 * 1000);

String _dayPrefix(int utcMs, {required int nowMs, required int tzMs}) {
  final dayDiff = _localDayIndex(nowMs, tzMs) - _localDayIndex(utcMs, tzMs);
  if (dayDiff == 0) return '今天';
  if (dayDiff == 1) return '昨天';
  final dt = DateTime.fromMillisecondsSinceEpoch(utcMs + tzMs, isUtc: true);
  return '${dt.month}/${dt.day}';
}

/// 格式化分時段標題（例如「今天 15:00 – 现在」「昨天 21:00 – 24:00」「12/18 09:00 – 12:00」）。
String formatTimelineBucketTitle({
  required int startMs,
  required int endMs,
  required int nowMs,
  required int tzMs,
  bool reachesNow = false,
}) {
  final prefix = _dayPrefix(startMs, nowMs: nowMs, tzMs: tzMs);
  final startDt = DateTime.fromMillisecondsSinceEpoch(startMs + tzMs, isUtc: true);
  final startStr = '${startDt.hour.toString().padLeft(2, '0')}:${startDt.minute.toString().padLeft(2, '0')}';
  if (reachesNow) {
    return '$prefix $startStr – 现在';
  }
  final endDt = DateTime.fromMillisecondsSinceEpoch(endMs + tzMs, isUtc: true);
  final sameDayEnd = _localDayIndex(endMs - 1, tzMs) == _localDayIndex(startMs, tzMs);
  final endStr = (sameDayEnd && endDt.hour == 0 && endDt.minute == 0)
      ? '24:00'
      : '${endDt.hour.toString().padLeft(2, '0')}:${endDt.minute.toString().padLeft(2, '0')}';
  return '$prefix $startStr – $endStr';
}

/// 格式化時間點：與 [nowMs] 同日寫 `HH:mm`，跨日且 [showCrossDayDate] 為真時寫 `昨天 HH:mm` 或 `M/d HH:mm`。
String formatTimelineClock(int ms, {required int tzOffsetMinutes, int? nowMs, bool showCrossDayDate = false}) {
  final tzMs = tzOffsetMinutes * 60 * 1000;
  final dt = DateTime.fromMillisecondsSinceEpoch(ms + tzMs, isUtc: true);
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  if (!showCrossDayDate || nowMs == null) return '$hh:$mm';
  final dayDiff = _localDayIndex(nowMs, tzMs) - _localDayIndex(ms, tzMs);
  if (dayDiff == 0) return '$hh:$mm';
  if (dayDiff == 1) return '昨天 $hh:$mm';
  return '${dt.month}/${dt.day} $hh:$mm';
}

/// 格式化團隊空檔文字（例如「团队空闲 45 分钟」「团队空闲 6 小时 30 分」）。
String formatIdleGap(int durationMs) {
  final mins = math.max(1, (durationMs / 60000).round());
  if (mins < 60) return '团队空闲 $mins 分钟';
  final hours = mins ~/ 60;
  final remMins = mins % 60;
  if (hours >= 24) {
    final days = hours ~/ 24;
    final remHours = hours % 24;
    return remHours == 0 ? '团队空闲 $days 天' : '团队空闲 $days 天 $remHours 小时';
  }
  if (remMins == 0) return '团队空闲 $hours 小时';
  return '团队空闲 $hours 小时 $remMins 分';
}

/// 格式化持續時間（例如「42 秒」「18 分钟」「1 小时 36 分」）。
String formatTimelineDuration(int? durationMs) {
  if (durationMs == null) return '—';
  final secs = math.max(0, (durationMs / 1000).round());
  if (secs < 60) return '${math.max(1, secs)} 秒';
  final mins = secs ~/ 60;
  if (mins < 60) return '$mins 分钟';
  final hours = mins ~/ 60;
  final remMins = mins % 60;
  return remMins == 0 ? '$hours 小时' : '$hours 小时 $remMins 分';
}
