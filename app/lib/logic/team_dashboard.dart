// 團隊「面板」的資料與純函式：解析 `GET /teams/{id}/dashboard`
// 的回應（缺欄位、舊後端都照空的處理；後端照舊回傳的 `gantt` 不再解析）、面板的分頁、時長與變化的寫法、需求與批次的分組、
// 「需要处理」與「进行中」的分段。畫面在 pages/team/team_dashboard.dart；資料的讀取與重讀在 state/team_dashboard.dart。
//
// 給接著做其餘區塊的成員：品質（`quality`）、效率與資源（`efficiency`）、成員（`members`）先以原始 JSON 放在
// [TeamDashboard] 上，各區塊在這個檔案底下加自己的解析類別與測試即可，不必改既有的類別。
import 'dart:math' as math;

import 'chart_scale.dart' show ChartBucket;
import 'team.dart' show teamCriticalAttentionKinds, teamWaitingAttentionKinds;

export 'chart_scale.dart' show ChartBucket, ChartPoint, bucketInWindow, bucketLabel, bucketLabels, windowSeries;

typedef Json = Map<String, dynamic>;

T? _as<T>(Object? value) => value is T ? value : null;
int? _int(Object? value) => value is num ? value.toInt() : null;
double? _double(Object? value) => value is num ? value.toDouble() : null;
List<Json> _list(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is Map) item.cast<String, dynamic>(),
];
Json _map(Object? value) => value is Map ? value.cast<String, dynamic>() : const {};

/// 篩選的時間窗（1.0）：值照接口的 `range`。
enum DashboardRange {
  day('24h', '近 24 小时', '较上 24 小时'),
  week('7d', '近 7 天', '较上 7 天'),
  month('30d', '近 30 天', '较上 30 天'),
  all('all', '全部', null);

  const DashboardRange(this.query, this.label, this.previousLabel);

  final String query;
  final String label;

  /// 指標卡變化的比較對象；「全部」沒有前一窗，是 null。
  final String? previousLabel;

  static DashboardRange parse(String? value) =>
      DashboardRange.values.where((range) => range.query == value).firstOrNull ?? DashboardRange.week;
}

/// 一張指標卡的數字（`headline` 的一項）：[series] 是每桶的值，沒有資料的桶是 null（不補 0）。
class DashboardMetric {
  const DashboardMetric({this.value, this.previous, this.p90, this.series = const []});

  factory DashboardMetric.fromJson(Object? json) {
    final map = _map(json);
    return DashboardMetric(
      value: _double(map['value']),
      previous: _double(map['previous']),
      p90: _double(map['p90']),
      series: [for (final item in map['series'] is List ? map['series'] as List : const []) _double(item)],
    );
  }

  final double? value;
  final double? previous;
  final double? p90;
  final List<double?> series;
}

class DashboardHeadline {
  const DashboardHeadline({
    this.tasksDone = const DashboardMetric(),
    this.verifyFirstPassRate = const DashboardMetric(),
    this.reworkRate = const DashboardMetric(),
    this.taskWorkP50 = const DashboardMetric(),
  });

  factory DashboardHeadline.fromJson(Object? json) {
    final map = _map(json);
    return DashboardHeadline(
      tasksDone: DashboardMetric.fromJson(map['tasksDone']),
      verifyFirstPassRate: DashboardMetric.fromJson(map['verifyFirstPassRate']),
      reworkRate: DashboardMetric.fromJson(map['reworkRate']),
      taskWorkP50: DashboardMetric.fromJson(map['taskWorkP50']),
    );
  }

  final DashboardMetric tasksDone;
  final DashboardMetric verifyFirstPassRate;
  final DashboardMetric reworkRate;
  final DashboardMetric taskWorkP50;
}

/// 一組任務的計數（需求、批次、未归类）。
class TaskCounts {
  const TaskCounts({this.total = 0, this.done = 0, this.cancelled = 0, this.open = 0, this.stuck = 0});

  factory TaskCounts.fromJson(Object? json) {
    final map = _map(json);
    return TaskCounts(
      total: _int(map['total']) ?? 0,
      done: _int(map['done']) ?? 0,
      cancelled: _int(map['cancelled']) ?? 0,
      open: _int(map['open']) ?? 0,
      stuck: _int(map['stuck']) ?? 0,
    );
  }

  final int total;
  final int done;
  final int cancelled;
  final int open;
  final int stuck;

  /// 進度的分母：取消的不算（1.1.1）。
  int get planned => math.max(0, total - cancelled);

  /// 進度 0–1；沒有要做的任務時是 null。
  double? get share => planned == 0 ? null : (done / planned).clamp(0.0, 1.0);
}

/// 需求（R3）的狀態文字，照後端 `requirement_status_text`。
String requirementStatusText(String status) => switch (status) {
  'open' => '开放',
  'done' => '已完成',
  'cancelled' => '已取消',
  _ => status,
};

/// 批次（B7）的狀態文字，照後端 `batch_status_text`。
String batchStatusText(String status) => switch (status) {
  'running' => '进行中',
  'integrating' => '整合中',
  'merged' => '已合入',
  'cancelled' => '已取消',
  _ => status,
};

class DashboardRequirement {
  const DashboardRequirement({
    required this.id,
    required this.title,
    this.quote,
    required this.status,
    this.createdAt,
    this.finishedAt,
    this.tasks = const TaskCounts(),
  });

  factory DashboardRequirement.fromJson(Json json) => DashboardRequirement(
    id: _as<String>(json['id']) ?? '',
    title: _as<String>(json['title']) ?? '',
    quote: _as<String>(json['quote']),
    status: _as<String>(json['status']) ?? 'open',
    createdAt: _int(json['createdAt']),
    finishedAt: _int(json['finishedAt']),
    tasks: TaskCounts.fromJson(json['tasks']),
  );

  final String id;
  final String title;

  /// 使用者原話（展開時才顯示）。
  final String? quote;
  final String status;
  final int? createdAt;
  final int? finishedAt;
  final TaskCounts tasks;

  bool get done => status == 'done';

  /// 交付時長（已完成的需求）。
  int? get deliveredIn => done && createdAt != null && finishedAt != null ? finishedAt! - createdAt! : null;
}

class DashboardBatch {
  const DashboardBatch({
    required this.id,
    this.requirementId,
    required this.title,
    required this.status,
    this.mergedCommit,
    this.startedAt,
    this.endedAt,
    this.tasks = const TaskCounts(),
  });

  factory DashboardBatch.fromJson(Json json) => DashboardBatch(
    id: _as<String>(json['id']) ?? '',
    requirementId: _as<String>(json['requirementId']),
    title: _as<String>(json['title']) ?? '',
    status: _as<String>(json['status']) ?? 'running',
    mergedCommit: _as<String>(json['mergedCommit']),
    startedAt: _int(json['startedAt']),
    endedAt: _int(json['endedAt']),
    tasks: TaskCounts.fromJson(json['tasks']),
  );

  final String id;

  /// 是 null 時是「跨需求」的批次。
  final String? requirementId;
  final String title;
  final String status;
  final String? mergedCommit;
  final int? startedAt;
  final int? endedAt;
  final TaskCounts tasks;

  /// 已合入的提交編號取前 7 碼。
  String? get shortCommit => mergedCommit == null || mergedCommit!.isEmpty
      ? null
      : mergedCommit!.substring(0, math.min(7, mergedCommit!.length));
}

/// 未解除的看守事故（1.1.3）。
class DashboardIncident {
  const DashboardIncident({required this.id, required this.kind, this.since, required this.reason});

  factory DashboardIncident.fromJson(Json json) => DashboardIncident(
    id: _as<String>(json['id']) ?? '',
    kind: _as<String>(json['kind']) ?? '',
    since: _int(json['since']),
    reason: _as<String>(json['reason']) ?? '',
  );

  final String id;
  final String kind;
  final int? since;

  /// 原因文字（後端照看守的檔位寫好，例如「15 分钟无进展」）。
  final String reason;

  /// 嚴重的那幾種（照 `Attention.isCritical`）：畫危險色；其他的用一般的提醒圖示。
  /// 嚴重（危險紅）：與團隊頁的 `TeamAttention.isCritical` 同一份清單。
  bool get critical => teamCriticalAttentionKinds.contains(kind);

  /// 等你批准或回答（`awaitingApproval`、`awaitingAnswer` 歸「等你」，不算卡住；琥珀色）。
  bool get waiting => teamWaitingAttentionKinds.contains(kind);
}

/// 進行中與卡住的任務（`progress.open` 的一項）。
class OpenTask {
  const OpenTask({
    required this.taskId,
    required this.code,
    required this.title,
    this.assignee,
    this.requirementId,
    this.batchId,
    required this.status,
    this.delivered,
    this.incidents = const [],
    this.blockedSince,
    this.waitingApproval = false,
    this.approvals = 0,
  });

  factory OpenTask.fromJson(Json json) => OpenTask(
    taskId: _as<String>(json['taskId']) ?? '',
    code: _as<String>(json['code']) ?? '',
    title: _as<String>(json['title']) ?? '',
    assignee: _as<String>(json['assignee']),
    requirementId: _as<String>(json['requirementId']),
    batchId: _as<String>(json['batchId']),
    status: _as<String>(json['status']) ?? 'running',
    delivered: _int(json['delivered']),
    incidents: [for (final item in _list(json['incidents'])) DashboardIncident.fromJson(item)],
    blockedSince: _int(json['blockedSince']),
    waitingApproval: json['waitingApproval'] == true,
  );

  final String taskId;
  final String code;
  final String title;
  final String? assignee;

  /// 所屬需求與批次 ID（舊後端沒有時為 null）。
  final String? requirementId;
  final String? batchId;
  final String status;
  final int? delivered;
  final List<DashboardIncident> incidents;
  final int? blockedSince;
  final bool waitingApproval;

  /// 成員未處理的審批有幾件：不在接口裡，由頁面照團隊時間線算好（`teamPendingParts`）再補上，見 [withApprovals]。
  final int approvals;

  /// 補上時間線算出的審批件數。
  OpenTask withApprovals(int count) => OpenTask(
    taskId: taskId,
    code: code,
    title: title,
    assignee: assignee,
    requirementId: requirementId,
    batchId: batchId,
    status: status,
    delivered: delivered,
    incidents: incidents,
    blockedSince: blockedSince,
    waitingApproval: waitingApproval,
    approvals: count,
  );

  /// 等你批准：接口的狀態或事故（`waitingApproval`），或時間線上還有未處理的審批（看守尚未建事故時只有這一項）。
  bool get awaitingYou => waitingApproval || approvals > 0;

  /// 另寫一條「等待你批准」：等你的事故已經寫了原因時不重複。
  bool get showsApprovalLine => awaitingYou && !incidents.any((incident) => incident.waiting);

  bool get blocked => status == 'blocked';

  /// 卡住（統籌的決定）：任一件未解除的看守事故（等你批准或回答的除外，那是「等你」），或已暫停。
  bool get stuck => incidents.any((incident) => !incident.waiting) || blocked;

  /// 卡住的起點：最早一件（不是等你的）事故的 since；暫停時用暫停起點。
  int? get stuckSince {
    final times = [
      for (final incident in incidents)
        if (!incident.waiting) ?incident.since,
      if (blocked) ?blockedSince,
    ];
    return times.isEmpty ? null : times.reduce(math.min);
  }
}

class DashboardProgress {
  const DashboardProgress({
    this.requirements = const [],
    this.batches = const [],
    this.unclassified = const TaskCounts(),
    this.open = const [],
  });

  factory DashboardProgress.fromJson(Object? json) {
    final map = _map(json);
    return DashboardProgress(
      requirements: [for (final item in _list(map['requirements'])) DashboardRequirement.fromJson(item)],
      batches: [for (final item in _list(map['batches'])) DashboardBatch.fromJson(item)],
      unclassified: TaskCounts.fromJson(map['unclassified']),
      open: [for (final item in _list(map['open'])) OpenTask.fromJson(item)],
    );
  }

  final List<DashboardRequirement> requirements;
  final List<DashboardBatch> batches;
  final TaskCounts unclassified;
  final List<OpenTask> open;
}

/// 面板的時間窗（`window`）。
class DashboardWindow {
  const DashboardWindow({required this.from, required this.to, required this.range, this.bucket = '', this.tz});

  factory DashboardWindow.fromJson(Object? json, {required int fallbackTo}) {
    final map = _map(json);
    final to = _int(map['to']) ?? fallbackTo;
    return DashboardWindow(
      from: _int(map['from']) ?? to - const Duration(days: 7).inMilliseconds,
      to: to,
      range: DashboardRange.parse(_as<String>(map['range'])),
      bucket: _as<String>(map['bucket']) ?? '',
      tz: _int(map['tz']),
    );
  }

  final int from;
  final int to;
  final DashboardRange range;

  /// `hour`、`day`、`week`（原字）；畫圖照 [bucketKind]。
  final String bucket;
  final int? tz;

  /// 分桶的寬度：照回應的 `bucket`，舊後端沒有時照跨度推（見 [ChartBucket.parse]）。
  ChartBucket get bucketKind => ChartBucket.parse(bucket, span: to - from);
}

/// `GET /teams/{id}/dashboard` 的回應。
class TeamDashboard {
  const TeamDashboard({
    required this.generatedAt,
    this.revision,
    this.stale = false,
    required this.window,
    this.coverageTasks = 0,
    this.coverageClassified = 0,
    this.headline = const DashboardHeadline(),
    this.progress = const DashboardProgress(),
    this.quality = const {},
    this.efficiency = const {},
    this.members = const [],
  });

  factory TeamDashboard.fromJson(Json json) {
    final generated = _int(json['generatedAt']) ?? 0;
    final coverage = _map(json['coverage']);
    return TeamDashboard(
      generatedAt: generated,
      revision: _int(json['revision']),
      stale: json['stale'] == true,
      window: DashboardWindow.fromJson(json['window'], fallbackTo: generated),
      coverageTasks: _int(coverage['tasks']) ?? 0,
      coverageClassified: _int(coverage['classified']) ?? 0,
      headline: DashboardHeadline.fromJson(json['headline']),
      progress: DashboardProgress.fromJson(json['progress']),
      quality: _map(json['quality']),
      efficiency: _map(json['efficiency']),
      members: _list(json['members']),
    );
  }

  final int generatedAt;
  final int? revision;

  /// 後端回的是 10 秒內算過的舊份（2.2）。
  final bool stale;
  final DashboardWindow window;

  /// 窗內任務總數與已歸類的數（返工、審查區塊旁寫「仅统计 N 项已归类的任务」）。
  final int coverageTasks;
  final int coverageClassified;
  final DashboardHeadline headline;
  final DashboardProgress progress;

  /// 品質、效率與資源、成員：原始 JSON，各區塊自己解析（見檔案開頭）。
  final Json quality;
  final Json efficiency;
  final List<Json> members;

  /// 平均返工輪數（`quality.rework.avgRounds`，與返工率同口徑、同時間窗；沒有完成的返工鏈或舊後端時是 null）。不用
  /// `reworkTasks ÷ chainsDone` 代替（兩者的時間窗口徑不同）。
  double? get reworkAvgRounds => _double(_map(quality['rework'])['avgRounds']);
}

/// 面板的分頁：將指標拆為四個主題分頁，保持畫面聚焦清晰。
enum DashboardTab {
  overview('概览'),
  quality('质量'),
  efficiency('效率与资源'),
  members('成员');

  const DashboardTab(this.label);

  final String label;
}

// ---- 寫法 ----

/// 時長（毫秒）：「1.7 秒」「29 分钟」「6.5 小时」「2 天 4 小时」。分布極度偏斜，一律照中位數或單筆寫。
String dashboardDuration(num ms) {
  final value = ms.toDouble().abs();
  String decimal(double x) {
    final text = x.toStringAsFixed(1);
    return text.endsWith('.0') ? text.substring(0, text.length - 2) : text;
  }

  if (value < 60 * 1000) return '${decimal(value / 1000)} 秒';
  if (value < 60 * 60 * 1000) return '${(value / 60000).round()} 分钟';
  if (value < 24 * 60 * 60 * 1000) return '${decimal(value / 3600000)} 小时';
  final days = (value / 86400000).floor();
  final hours = ((value - days * 86400000) / 3600000).round();
  if (hours == 24) return '${days + 1} 天';
  return hours == 0 ? '$days 天' : '$days 天 $hours 小时';
}

/// 比例（0–1）寫成百分比，四捨五入到整數：「72%」。
String dashboardPercent(double share) => '${(share * 100).round()}%';

/// 指標卡的數字種類：決定變化怎麼寫。
enum MetricKind { count, share, duration }

/// 與前一窗的變化：[arrow] 寫在數字旁（「▲ 7」「▼ 2 个百分点」），[spoken] 給讀屏，[better] 是變好（成功色）、變差（危險色）
/// 或沒有變（null）。
typedef MetricChange = ({String arrow, String spoken, bool up, bool? better});

/// [higherIsBetter]：完成數、通過率越大越好；返工率、處理時長越小越好（5.5）。沒有前一窗（「全部」）或任一值缺時是 null。
MetricChange? metricChange({
  required double? value,
  required double? previous,
  required MetricKind kind,
  required bool higherIsBetter,
  required DashboardRange range,
}) {
  final label = range.previousLabel;
  if (label == null || value == null || previous == null) return null;
  final diff = value - previous;
  final String amount;
  final String unit;
  switch (kind) {
    case MetricKind.count:
      amount = diff.abs().round().toString();
      unit = ' 项';
    case MetricKind.share:
      amount = (diff.abs() * 100).round().toString();
      unit = ' 个百分点';
    case MetricKind.duration:
      amount = dashboardDuration(diff.abs());
      unit = '';
  }
  final same = kind == MetricKind.share ? amount == '0' : diff.abs() < (kind == MetricKind.count ? 0.5 : 1);
  if (same) return (arrow: '持平', spoken: '$label持平', up: false, better: null);
  final up = diff > 0;
  return (
    arrow: '${up ? '▲' : '▼'} $amount${kind == MetricKind.share ? unit : ''}',
    spoken: '$label${up ? '增加' : '减少'} $amount$unit',
    up: up,
    better: up == higherIsBetter,
  );
}

// ---- 需求與批次的分組（1.0.2、3.2） ----

/// 進度清單的一組：一個需求與它的批次；[cross] 是「跨需求」那一組（沒有需求）。
class ProgressGroup {
  const ProgressGroup({this.requirement, this.cross = false, required this.batches});

  final DashboardRequirement? requirement;
  final bool cross;
  final List<DashboardBatch> batches;
}

/// 照 `requirementId` 分組：需求照回應的順序（開放的在前、已完成的在後），每個需求底下是它的批次；沒有需求的批次放在
/// 最後的「跨需求」一組；批次指的需求不在清單裡時也放在「跨需求」。「未归类」由畫面另外接在最後。
List<ProgressGroup> progressGroups(DashboardProgress progress) {
  final known = {for (final requirement in progress.requirements) requirement.id};
  final requirements = [
    ...progress.requirements.where((requirement) => !requirement.done),
    ...progress.requirements.where((requirement) => requirement.done),
  ];
  final groups = [
    for (final requirement in requirements)
      ProgressGroup(
        requirement: requirement,
        batches: [
          for (final batch in progress.batches)
            if (batch.requirementId == requirement.id) batch,
        ],
      ),
  ];
  final cross = [
    for (final batch in progress.batches)
      if (batch.requirementId == null || !known.contains(batch.requirementId)) batch,
  ];
  if (cross.isNotEmpty) groups.add(ProgressGroup(cross: true, batches: cross));
  return groups;
}

// ---- 需要处理与进行中（分成兩段） ----

/// 「需要处理」：卡住、暫停、等你批准或有未解除事故的任務；其餘是一般的「进行中」。
bool openTaskNeedsAttention(OpenTask task) =>
    task.stuck || task.blocked || task.awaitingYou || task.incidents.isNotEmpty;

/// 「需要处理」有幾項，跟狀態列「N 待处理」（`teamPendingCount`）同一種計法：每件未解除事故算一項（照事故 ID 去重），
/// 沒被事故涵蓋的暫停算一項；時間線上的審批每件算一項（這時同一件的「等待批准」事故不另算，狀態列也只算審批），
/// 沒有時間線的審批、只有接口標等你批准的算一項。統籌自己的待處理不在這裡（由畫面另外接一列）。
int openTaskPendingUnits(Iterable<OpenTask> tasks) {
  final incidents = <String>{};
  var others = 0;
  for (final task in tasks) {
    for (final incident in task.incidents) {
      if (task.approvals > 0 && incident.kind == 'awaitingApproval') continue;
      if (incident.id.isEmpty) {
        others++;
      } else {
        incidents.add(incident.id);
      }
    }
    if (task.blocked && task.incidents.isEmpty) others++;
    if (task.approvals > 0) {
      others += task.approvals;
    } else if (task.showsApprovalLine) {
      others++;
    }
  }
  return incidents.length + others;
}

/// 由早到晚比兩個可能沒有的時間：沒有時間的排在有時間的後面。不用 `1 << 62` 之類的大數代替：網頁版（JavaScript）的
/// 位移只有 32 位元，`1 << 62` 是 0，沒有時間的反而排到最前面。
int compareTimes(int? a, int? b) {
  if (a == null || b == null) return a == null ? (b == null ? 0 : 1) : -1;
  return a.compareTo(b);
}

/// 照 [rank] 與 [time] 排序，同一級、同一時間的照原本的順序（`List.sort` 不保證穩定，超過 32 項時會打亂）。
List<OpenTask> _sortTasks(List<OpenTask> tasks, int Function(OpenTask) rank, int? Function(OpenTask) time) {
  final indexed = [for (final (index, task) in tasks.indexed) (index: index, task: task)];
  indexed.sort((a, b) {
    final r = rank(a.task) - rank(b.task);
    if (r != 0) return r;
    final t = compareTimes(time(a.task), time(b.task));
    if (t != 0) return t;
    return a.index - b.index;
  });
  return [for (final entry in indexed) entry.task];
}

/// 排序：卡住的（持續時間由長到短）→ 等你批准 → 其他進行中（送達時間由舊到新）。沒有起點的（暫停沒有事件）不知道
/// 多久，排在知道的後面。
List<OpenTask> sortOpenTasks(List<OpenTask> tasks) => _sortTasks(
  tasks,
  (task) => task.stuck
      ? 0
      : task.awaitingYou
      ? 1
      : 2,
  (task) => task.stuck ? task.stuckSince : task.delivered,
);

/// 「需要处理」的排序（與需求的急迫度一致）：嚴重卡住 → 等你批准 → 非嚴重卡住 → 已暂停；同一級照持續時間由長到短，
/// 沒有起點的排在後面。等你的事故算等你，不算卡住。
List<OpenTask> sortNeedsTasks(List<OpenTask> tasks) {
  bool stuckBy(OpenTask task, bool critical) =>
      task.incidents.any((incident) => !incident.waiting && incident.critical == critical);
  bool waiting(OpenTask task) => task.awaitingYou || task.incidents.any((incident) => incident.waiting);
  int rank(OpenTask task) {
    if (stuckBy(task, true)) return 0;
    if (waiting(task)) return 1;
    if (stuckBy(task, false)) return 2;
    if (task.blocked) return 3;
    return 4;
  }

  int? since(OpenTask task) {
    final r = rank(task);
    final times = [
      for (final incident in task.incidents)
        if (r == 1 ? incident.waiting : !incident.waiting) ?incident.since,
      if (r == 3) ?task.blockedSince,
    ];
    if (times.isNotEmpty) return times.reduce(math.min);
    return r == 1 ? task.delivered : null;
  }

  return _sortTasks(tasks, rank, since);
}

/// 一項進行中任務的原因文字（不靠顏色辨認）：每件事故一條（後端寫好的原因），暫停寫「已暂停」，等你寫「等待你批准」，其他
/// 寫「处理中」或「尚未送达」。
List<String> openTaskReasons(OpenTask task) => [
  for (final incident in task.incidents) incident.reason,
  if (task.blocked) '已暂停',
  if (task.showsApprovalLine) '等待你批准',
  if (!task.stuck && !task.awaitingYou) task.delivered == null ? '尚未送达' : '处理中',
];
