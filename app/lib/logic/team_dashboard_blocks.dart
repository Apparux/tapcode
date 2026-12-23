// 團隊「面板」其餘九個區塊的資料解析與純函式：
// 品質（驗證通過率、審查發現、偶發失敗）、效率與資源（等待／處理時長、驗證排隊與執行、資源佔用、Token 與花費、額度）、
// 成員。獨立成檔且不依賴 UI 層，避免改動 logic/team_dashboard.dart 既有類別。
import 'dart:math' as math;

import '../api/models.dart' show CliState;

import 'chart_scale.dart' show niceCeiling;
import 'format.dart' show retryText;
import 'limits.dart' show Limit, limitLabel;
import 'team.dart' show TeamSummary, teamCriticalAttentionKinds, teamWaitingAttentionKinds;
import 'team_dashboard.dart';

T? _as<T>(Object? value) => value is T ? value : null;
int? _int(Object? value) => value is num ? value.toInt() : null;
double? _double(Object? value) => value is num ? value.toDouble() : null;
List<Json> _list(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is Map) item.cast<String, dynamic>(),
];
List<String> _strings(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is String) item,
];
Json _map(Object? value) => value is Map ? value.cast<String, dynamic>() : const {};

/// 照面板的時區（分鐘，東正西負）將毫秒轉成當地日期時間（以 UTC 欄位表示當地年月日時分，避免依賴本機時區）。
DateTime _localTime(int ms, int tz) => DateTime.fromMillisecondsSinceEpoch(ms + tz * 60000, isUtc: true);

String _two(int v) => v.toString().padLeft(2, '0');

/// 簡短日期「12/07」，沒給時間時寫「—」。
String dashboardShortDate(int? ms, {required int tz}) {
  if (ms == null || ms <= 0) return '—';
  final at = _localTime(ms, tz);
  return '${_two(at.month)}/${_two(at.day)}';
}

/// 時長折線 y 軸上限：各單位採用「中間刻度同樣為整數」的候選清單，超出上限就進到下一單位，
/// 避免出現「2.5 分钟四捨五入變 3 分钟」「1.7 小时」「1.3 小时」這類錯位刻度。
double niceDurationCeiling(double ms) {
  if (!(ms > 0) || !ms.isFinite) return 1000;
  const second = 1000.0;
  const minute = 60 * second;
  const hour = 60 * minute;
  const day = 24 * hour;
  const secOrMinSteps = [1.0, 2.0, 4.0, 6.0, 10.0, 20.0, 30.0, 40.0, 60.0];
  const hourSteps = [1.0, 2.0, 4.0, 6.0, 12.0, 24.0];
  if (ms <= minute) {
    final secs = ms / second;
    for (final step in secOrMinSteps) {
      if (step >= secs) return step * second;
    }
    return minute;
  }
  if (ms <= hour) {
    final mins = ms / minute;
    for (final step in secOrMinSteps) {
      if (step >= mins) return step * minute;
    }
    return hour;
  }
  if (ms <= day) {
    final hours = ms / hour;
    for (final step in hourSteps) {
      if (step >= hours) return step * hour;
    }
    return day;
  }
  return niceCeiling(ms / day) * day;
}

/// 5.3 的 CLI 固定順序：claude、codex、agy、其他。顏色跟著實體走，篩掉其中一項時其他項不換色。
const dashboardAgentOrder = ['claude', 'codex', 'agy'];

int dashboardAgentRank(String agent) {
  final idx = dashboardAgentOrder.indexOf(agent.toLowerCase());
  return idx >= 0 ? idx : dashboardAgentOrder.length;
}

// ---- 品質（1.2、2.1） ----

class VerifyNameStats {
  const VerifyNameStats({
    required this.name,
    this.passed = 0,
    this.failed = 0,
    this.interrupted = 0,
    this.passRate,
    this.firstPassed = 0,
    this.firstTotal = 0,
    this.firstPassRate,
  });

  factory VerifyNameStats.fromJson(Json json) {
    final passed = _int(json['passed']) ?? 0;
    final failed = _int(json['failed']) ?? 0;
    final firstPassed = _int(json['firstPassed']) ?? 0;
    final firstTotal = _int(json['firstTotal']) ?? 0;
    return VerifyNameStats(
      name: _as<String>(json['name']) ?? '',
      passed: passed,
      failed: failed,
      interrupted: _int(json['interrupted']) ?? 0,
      passRate: _double(json['passRate']) ?? (passed + failed > 0 ? passed / (passed + failed) : null),
      firstPassed: firstPassed,
      firstTotal: firstTotal,
      firstPassRate: _double(json['firstPassRate']) ?? (firstTotal > 0 ? firstPassed / firstTotal : null),
    );
  }

  final String name;
  final int passed;
  final int failed;
  final int interrupted;
  final double? passRate;
  final int firstPassed;
  final int firstTotal;
  final double? firstPassRate;
}

/// 驗證每桶數值（照 2.1 與後端 `VerifyBucketCell`，不含 per-bucket `interrupted`，中斷總數取 `byName[].interrupted`）。
class VerifyBucketItem {
  const VerifyBucketItem({this.passed = 0, this.failed = 0, this.firstPassed = 0, this.firstTotal = 0});

  factory VerifyBucketItem.fromJson(Object? json) {
    final map = _map(json);
    return VerifyBucketItem(
      passed: _int(map['passed']) ?? 0,
      failed: _int(map['failed']) ?? 0,
      firstPassed: _int(map['firstPassed']) ?? 0,
      firstTotal: _int(map['firstTotal']) ?? 0,
    );
  }

  final int passed;
  final int failed;
  final int firstPassed;
  final int firstTotal;

  /// 按次通過率；沒有 passed/failed 時是 null（線在那裡斷開，不補 0）。
  double? get passRate => passed + failed > 0 ? passed / (passed + failed) : null;

  /// 首次通過率；該桶沒有首次記錄時是 null（不補 0）。
  double? get firstPassRate => firstTotal > 0 ? firstPassed / firstTotal : null;

  bool get hasAny => passed > 0 || failed > 0 || firstTotal > 0;
}

class VerifyBucket {
  const VerifyBucket({required this.at, this.byName = const {}});

  factory VerifyBucket.fromJson(Json json) {
    final raw = _map(json['byName']);
    return VerifyBucket(
      at: _int(json['at']) ?? 0,
      byName: {for (final MapEntry(:key, :value) in raw.entries) key: VerifyBucketItem.fromJson(value)},
    );
  }

  final int at;
  final Map<String, VerifyBucketItem> byName;
}

class DashboardVerifyQuality {
  const DashboardVerifyQuality({this.names = const [], this.byName = const [], this.series = const []});

  factory DashboardVerifyQuality.fromJson(Object? json) {
    final map = _map(json);
    final byName = [for (final item in _list(map['byName'])) VerifyNameStats.fromJson(item)];
    final series = [for (final item in _list(map['series'])) VerifyBucket.fromJson(item)];
    final listed = _strings(map['names']);
    // 若後端沒給 names（或漏了某些名稱），補上 byName 與 series 中出現的名稱，順序盡量保留。
    final names = <String>[];
    void addName(String name) {
      if (name.isNotEmpty && !names.contains(name)) names.add(name);
    }

    for (final name in listed) {
      addName(name);
    }
    for (final item in byName) {
      addName(item.name);
    }
    for (final bucket in series) {
      for (final name in bucket.byName.keys) {
        addName(name);
      }
    }
    return DashboardVerifyQuality(names: names, byName: byName, series: series);
  }

  final List<String> names;
  final List<VerifyNameStats> byName;
  final List<VerifyBucket> series;

  VerifyNameStats? statsFor(String name) => byName.where((item) => item.name == name).firstOrNull;
}

class ReviewBatchSummary {
  const ReviewBatchSummary({required this.batchId, this.must = 0, this.should = 0, this.optional = 0});

  factory ReviewBatchSummary.fromJson(Json json) => ReviewBatchSummary(
    batchId: _as<String>(json['batchId']) ?? '',
    must: _int(json['must']) ?? 0,
    should: _int(json['should']) ?? 0,
    optional: _int(json['optional']) ?? 0,
  );

  final String batchId;
  final int must;
  final int should;
  final int optional;

  int get total => must + should + optional;
}

/// 審查明細（照 2.1 與後端 `ReviewItemView`，不含 `batchId`；按批次統計照 `byBatch`）。
class ReviewFindingItem {
  const ReviewFindingItem({
    required this.taskId,
    required this.code,
    this.root,
    this.must = 0,
    this.should = 0,
    this.optional = 0,
    required this.verdict,
    this.reportPath,
    this.createdAt,
  });

  factory ReviewFindingItem.fromJson(Json json) => ReviewFindingItem(
    taskId: _as<String>(json['taskId']) ?? '',
    code: _as<String>(json['code']) ?? '',
    root: _as<String>(json['root']),
    must: _int(json['must']) ?? 0,
    should: _int(json['should']) ?? 0,
    optional: _int(json['optional']) ?? 0,
    verdict: _as<String>(json['verdict']) ?? '',
    reportPath: _as<String>(json['reportPath']),
    createdAt: _int(json['createdAt']),
  );

  final String taskId;
  final String code;
  final String? root;
  final int must;
  final int should;
  final int optional;
  final String verdict;
  final String? reportPath;
  final int? createdAt;

  bool get passed => verdict == 'pass';
}

/// 審查結論文字（照後端 `verdict_text`）。
String reviewVerdictText(String verdict) => switch (verdict) {
  'pass' => '通过',
  'rework' => '需返工',
  _ => verdict.isEmpty ? '—' : verdict,
};

class DashboardReviews {
  const DashboardReviews({
    this.count = 0,
    this.must = 0,
    this.should = 0,
    this.optional = 0,
    this.firstPassRate,
    this.openMust = 0,
    this.byBatch = const [],
    this.items = const [],
  });

  factory DashboardReviews.fromJson(Object? json) {
    final map = _map(json);
    return DashboardReviews(
      count: _int(map['count']) ?? 0,
      must: _int(map['must']) ?? 0,
      should: _int(map['should']) ?? 0,
      optional: _int(map['optional']) ?? 0,
      firstPassRate: _double(map['firstPassRate']),
      openMust: _int(map['openMust']) ?? 0,
      byBatch: [for (final item in _list(map['byBatch'])) ReviewBatchSummary.fromJson(item)],
      items: [for (final item in _list(map['items'])) ReviewFindingItem.fromJson(item)],
    );
  }

  final int count;
  final int must;
  final int should;
  final int optional;
  final double? firstPassRate;
  final int openMust;
  final List<ReviewBatchSummary> byBatch;
  final List<ReviewFindingItem> items;
}

/// 審查批次依必修數由多到少排序，再依應修數、可選數由多到少（4 節）。
List<ReviewBatchSummary> sortReviewBatches(List<ReviewBatchSummary> batches) {
  final list = [...batches];
  list.sort((a, b) {
    final m = b.must.compareTo(a.must);
    if (m != 0) return m;
    final s = b.should.compareTo(a.should);
    if (s != 0) return s;
    final o = b.optional.compareTo(a.optional);
    return o != 0 ? o : a.batchId.compareTo(b.batchId);
  });
  return list;
}

/// 偶發失敗單一測試（照後端定案：`failed` 是窗內總失敗次數，`passedOnRerun` 是其中同組重跑通過的次數；缺的當 0，不互相補值）。
class FlakyTestEntry {
  const FlakyTestEntry({
    required this.verifyName,
    required this.test,
    this.failed = 0,
    this.passedOnRerun = 0,
    this.lastAt,
    this.branch,
  });

  factory FlakyTestEntry.fromJson(Json json) => FlakyTestEntry(
    verifyName: _as<String>(json['verifyName']) ?? '',
    test: _as<String>(json['test']) ?? '',
    failed: _int(json['failed']) ?? 0,
    passedOnRerun: _int(json['passedOnRerun']) ?? 0,
    lastAt: _int(json['lastAt']),
    branch: _as<String>(json['branch']),
  );

  final String verifyName;
  final String test;
  final int failed;
  final int passedOnRerun;
  final int? lastAt;
  final String? branch;
}

class DashboardFlaky {
  const DashboardFlaky({this.failed = 0, this.passedOnRerun = 0, this.tests = const []});

  factory DashboardFlaky.fromJson(Object? json) {
    final map = _map(json);
    return DashboardFlaky(
      failed: _int(map['failed']) ?? 0,
      passedOnRerun: _int(map['passedOnRerun']) ?? 0,
      tests: [for (final item in _list(map['tests'])) FlakyTestEntry.fromJson(item)],
    );
  }

  final int failed;
  final int passedOnRerun;
  final List<FlakyTestEntry> tests;

  /// 標題副文（1.2.4、4 節）：「失败 53 次中 9 次在同一快照重跑后通过」。
  String get headline => failed > 0 ? '失败 $failed 次中 $passedOnRerun 次在同一快照重跑后通过' : '窗内暂无失败记录';
}

/// 偶發失敗測試依失敗次數由多到少排序，再依重跑通過次數、最近時間降序（4 節）。
List<FlakyTestEntry> sortFlakyTests(List<FlakyTestEntry> tests) {
  final list = [...tests];
  list.sort((a, b) {
    final f = b.failed.compareTo(a.failed);
    if (f != 0) return f;
    final p = b.passedOnRerun.compareTo(a.passedOnRerun);
    if (p != 0) return p;
    return (b.lastAt ?? 0).compareTo(a.lastAt ?? 0);
  });
  return list;
}

class ReworkBucket {
  const ReworkBucket({required this.at, this.chainsDone = 0, this.reworked = 0, this.rate});

  factory ReworkBucket.fromJson(Json json) => ReworkBucket(
    at: _int(json['at']) ?? 0,
    chainsDone: _int(json['chainsDone']) ?? 0,
    reworked: _int(json['reworked']) ?? 0,
    rate: _double(json['rate']),
  );

  final int at;
  final int chainsDone;
  final int reworked;
  final double? rate;
}

class DashboardRework {
  const DashboardRework({
    this.chainsDone = 0,
    this.reworked = 0,
    this.reworkTasks = 0,
    this.rate,
    this.avgRounds,
    this.series = const [],
  });

  factory DashboardRework.fromJson(Object? json) {
    final map = _map(json);
    return DashboardRework(
      chainsDone: _int(map['chainsDone']) ?? 0,
      reworked: _int(map['reworked']) ?? 0,
      reworkTasks: _int(map['reworkTasks']) ?? 0,
      rate: _double(map['rate']),
      avgRounds: _double(map['avgRounds']),
      series: [for (final item in _list(map['series'])) ReworkBucket.fromJson(item)],
    );
  }

  final int chainsDone;
  final int reworked;
  final int reworkTasks;
  final double? rate;
  final double? avgRounds;
  final List<ReworkBucket> series;

  bool get hasData =>
      chainsDone > 0 ||
      reworked > 0 ||
      reworkTasks > 0 ||
      rate != null ||
      avgRounds != null ||
      series.any((b) => b.rate != null || b.chainsDone > 0 || b.reworked > 0);
}

class DashboardQuality {
  const DashboardQuality({
    this.verify = const DashboardVerifyQuality(),
    this.rework = const DashboardRework(),
    this.flaky = const DashboardFlaky(),
    this.reviews = const DashboardReviews(),
  });

  factory DashboardQuality.fromJson(Object? json) {
    final map = _map(json);
    return DashboardQuality(
      verify: DashboardVerifyQuality.fromJson(map['verify']),
      rework: DashboardRework.fromJson(map['rework']),
      flaky: DashboardFlaky.fromJson(map['flaky']),
      reviews: DashboardReviews.fromJson(map['reviews']),
    );
  }

  final DashboardVerifyQuality verify;
  final DashboardRework rework;
  final DashboardFlaky flaky;
  final DashboardReviews reviews;
}

// ---- 效率與資源（1.3、2.1、2.3） ----

/// 任務時長每桶中位（照 2.1 與後端 `DurationSeriesPoint`，不含 per-bucket `p90`，P90 只顯示於標題數字）。
class DurationBucket {
  const DurationBucket({required this.at, this.p50, this.count = 0});

  factory DurationBucket.fromJson(Json json) =>
      DurationBucket(at: _int(json['at']) ?? 0, p50: _double(json['p50']), count: _int(json['count']) ?? 0);

  final int at;
  final double? p50;
  final int count;
}

class DashboardDurationMetric {
  const DashboardDurationMetric({this.count = 0, this.p50, this.p90, this.series = const []});

  factory DashboardDurationMetric.fromJson(Object? json) {
    final map = _map(json);
    return DashboardDurationMetric(
      count: _int(map['count']) ?? 0,
      p50: _double(map['p50']),
      p90: _double(map['p90']),
      series: [for (final item in _list(map['series'])) DurationBucket.fromJson(item)],
    );
  }

  final int count;
  final double? p50;
  final double? p90;
  final List<DurationBucket> series;

  /// 1.0 節：樣本少於 5 筆時旁注「样本 N 个」。
  bool get smallSample => count > 0 && count < 5;
}

class VerifyDurationItem {
  const VerifyDurationItem({
    required this.name,
    this.count = 0,
    this.queueP50,
    this.queueP90,
    this.runP50,
    this.runP90,
    this.turnaroundP50,
    this.turnaroundP90,
  });

  factory VerifyDurationItem.fromJson(Json json) => VerifyDurationItem(
    name: _as<String>(json['name']) ?? '',
    count: _int(json['count']) ?? 0,
    queueP50: _double(json['queueP50']),
    queueP90: _double(json['queueP90']),
    runP50: _double(json['runP50']),
    runP90: _double(json['runP90']),
    turnaroundP50: _double(json['turnaroundP50']),
    turnaroundP90: _double(json['turnaroundP90']),
  );

  final String name;
  final int count;
  final double? queueP50;
  final double? queueP90;
  final double? runP50;
  final double? runP90;
  final double? turnaroundP50;
  final double? turnaroundP90;

  /// 排隊中位與執行中位兩段相加（4 節：用於堆疊條長度與排序，不稱為周轉中位數）。
  double get stackedSum => (queueP50 ?? 0) + (runP50 ?? 0);

  bool get smallSample => count > 0 && count < 5;
}

/// 依兩段總長由長到短排序（4 節）。
List<VerifyDurationItem> sortVerifyDurations(List<VerifyDurationItem> items) {
  final list = [...items];
  list.sort((a, b) {
    final sum = b.stackedSum.compareTo(a.stackedSum);
    return sum != 0 ? sum : a.name.compareTo(b.name);
  });
  return list;
}

class ResourceBucket {
  const ResourceBucket({required this.at, this.utilization});

  factory ResourceBucket.fromJson(Json json) =>
      ResourceBucket(at: _int(json['at']) ?? 0, utilization: _double(json['utilization']));

  final int at;
  final double? utilization;
}

class DashboardResource {
  const DashboardResource({
    required this.name,
    this.limit = 1,
    this.utilization = 0,
    this.parallel,
    this.saturation,
    this.running = 0,
    this.queued = 0,
    this.series = const [],
  });

  factory DashboardResource.fromJson(Json json) {
    // 1.3.3：limit 可能是數字或字串，不能解析時當 1。
    final rawLimit = json['limit'];
    final parsedLimit = rawLimit is num
        ? rawLimit.toInt()
        : rawLimit is String
        ? int.tryParse(rawLimit)
        : null;
    final limit = parsedLimit != null && parsedLimit >= 1 ? parsedLimit : 1;
    return DashboardResource(
      name: _as<String>(json['name']) ?? '',
      limit: limit,
      utilization: (_double(json['utilization']) ?? 0).clamp(0.0, 1.0),
      parallel: _double(json['parallel']),
      saturation: _double(json['saturation'])?.clamp(0.0, 1.0),
      running: _int(json['running']) ?? 0,
      queued: _int(json['queued']) ?? 0,
      series: [for (final item in _list(json['series'])) ResourceBucket.fromJson(item)],
    );
  }

  final String name;
  final int limit;
  final double utilization;
  final double? parallel;
  final double? saturation;
  final int running;
  final int queued;
  final List<ResourceBucket> series;

  /// 1.3.3：僅在 limit > 1 時顯示平均并行與满载率。
  bool get showParallel => limit > 1;

  /// 4 節：占用率 90% 以上時寫「接近满载」（只加文字、不換顏色）。
  bool get nearCapacity => utilization >= 0.9;
}

class DashboardEfficiency {
  const DashboardEfficiency({
    this.taskWait = const DashboardDurationMetric(),
    this.taskWork = const DashboardDurationMetric(),
    this.verify = const [],
    this.resources = const [],
  });

  factory DashboardEfficiency.fromJson(Object? json) {
    final map = _map(json);
    return DashboardEfficiency(
      taskWait: DashboardDurationMetric.fromJson(map['taskWait']),
      taskWork: DashboardDurationMetric.fromJson(map['taskWork']),
      verify: [for (final item in _list(map['verify'])) VerifyDurationItem.fromJson(item)],
      resources: [for (final item in _list(map['resources'])) DashboardResource.fromJson(item)],
    );
  }

  final DashboardDurationMetric taskWait;
  final DashboardDurationMetric taskWork;
  final List<VerifyDurationItem> verify;
  final List<DashboardResource> resources;
}

// ---- Token 與花費（2.3） ----

class AgentUsageBucket {
  const AgentUsageBucket({required this.at, this.input = 0, this.output = 0, this.costUsd});

  factory AgentUsageBucket.fromJson(Json json) => AgentUsageBucket(
    at: _int(json['at']) ?? 0,
    input: _int(json['input']) ?? 0,
    output: _int(json['output']) ?? 0,
    costUsd: _double(json['costUsd']),
  );

  final int at;
  final int input;
  final int output;
  final double? costUsd;

  /// 每桶 Token（輸入＋輸出，與第一層口徑一致；後端每桶不含快取）。
  int get ioTokens => input + output;
}

class AgentUsageSummary {
  const AgentUsageSummary({
    required this.agent,
    this.input = 0,
    this.output = 0,
    this.cache = 0,
    this.costUsd,
    this.costPartial = false,
    this.series = const [],
  });

  factory AgentUsageSummary.fromJson(Json json) => AgentUsageSummary(
    agent: _as<String>(json['agent']) ?? '',
    input: _int(json['input']) ?? 0,
    output: _int(json['output']) ?? 0,
    cache: _int(json['cache']) ?? 0,
    costUsd: _double(json['costUsd']),
    costPartial: json['costPartial'] == true,
    series: [for (final item in _list(json['series'])) AgentUsageBucket.fromJson(item)],
  );

  final String agent;
  final int input;
  final int output;
  final int cache;
  final double? costUsd;
  final bool costPartial;
  final List<AgentUsageBucket> series;

  /// 輸入與輸出合計（不含快取），與第二層每桶柱狀圖同口徑。
  int get ioTokens => input + output;

  int get totalTokens => input + output + cache;
}

class DashboardUsageReport {
  const DashboardUsageReport({this.generatedAt = 0, this.window, this.byAgent = const []});

  factory DashboardUsageReport.fromJson(Object? json) {
    final map = _map(json);
    final generated = _int(map['generatedAt']) ?? 0;
    return DashboardUsageReport(
      generatedAt: generated,
      window: map['window'] is Map ? DashboardWindow.fromJson(map['window'], fallbackTo: generated) : null,
      byAgent: [for (final item in _list(map['byAgent'])) AgentUsageSummary.fromJson(item)],
    );
  }

  final int generatedAt;
  final DashboardWindow? window;
  final List<AgentUsageSummary> byAgent;

  bool get hasCost => byAgent.any((item) => item.costUsd != null);
  bool get costPartial => byAgent.any((item) => item.costPartial);
  bool get hasData => byAgent.any((item) => item.totalTokens > 0 || (item.costUsd ?? 0) > 0);
  int get totalIoTokens => byAgent.fold(0, (sum, item) => sum + item.ioTokens);
  int get totalCache => byAgent.fold(0, (sum, item) => sum + item.cache);
  double get totalCostUsd => byAgent.fold(0.0, (sum, item) => sum + (item.costUsd ?? 0));

  /// 快取 Token 佔總 Token（輸入＋輸出＋快取）的比例；無 Token 紀錄時回傳 null。
  double? get cacheShare {
    final total = totalIoTokens + totalCache;
    return total > 0 ? (totalCache / total).clamp(0.0, 1.0) : null;
  }

  /// 收集所有分桶的時間點（遞增、去重）。
  List<int> get bucketTimestamps {
    final set = <int>{};
    for (final agent in byAgent) {
      for (final point in agent.series) {
        set.add(point.at);
      }
    }
    return set.toList()..sort();
  }
}

// ---- 成員與額度（1.3.5、1.4、2.1） ----

class MemberLoad {
  const MemberLoad({this.open = 0, this.queued = 0});

  factory MemberLoad.fromJson(Object? json) {
    final map = _map(json);
    return MemberLoad(open: _int(map['open']) ?? 0, queued: _int(map['queued']) ?? 0);
  }

  final int open;
  final int queued;

  /// 1.4 節：負載 = 進行中的任務數 + 排隊未送達的訊息數。
  int get total => open + queued;
}

class MemberScorePoint {
  const MemberScorePoint({required this.at, required this.score});

  factory MemberScorePoint.fromJson(Json json) =>
      MemberScorePoint(at: _int(json['at']) ?? 0, score: _double(json['score']) ?? 0);

  final int at;
  final double score;
}

class MemberReviewScores {
  const MemberReviewScores({this.latest, this.average, this.series = const []});

  factory MemberReviewScores.fromJson(Object? json) {
    final map = _map(json);
    return MemberReviewScores(
      latest: _double(map['latest']),
      average: _double(map['average']),
      series: [for (final item in _list(map['series'])) MemberScorePoint.fromJson(item)],
    );
  }

  final double? latest;
  final double? average;
  final List<MemberScorePoint> series;
}

class MemberLimit {
  const MemberLimit({required this.kind, required this.usedPercent, this.resetsAt, this.windowMinutes, this.at});

  factory MemberLimit.fromJson(Json json) => MemberLimit(
    kind: _as<String>(json['kind']) ?? '',
    usedPercent: (_double(json['usedPercent']) ?? 0).clamp(0.0, 100.0),
    resetsAt: _int(json['resetsAt']),
    windowMinutes: _int(json['windowMinutes']),
    at: _int(json['at']),
  );

  final String kind;
  final double usedPercent;

  /// Unix 秒（沿用既有 `Limit.resetsAt` 格式，與 `quota.resetsAt` 的毫秒不同；顯示時沿用 `resetText`）。
  final int? resetsAt;
  final int? windowMinutes;

  /// 讀數時間（毫秒，可選；後端目前不送，保留相容；有值時同組多成員合併優先比對較新讀數）。
  final int? at;

  double get share => (usedPercent / 100).clamp(0.0, 1.0);

  /// 時間窗是否已經過了重設時間（仍未收到新讀數時進度畫 0 並標「已重置，待更新」）。
  bool isExpiredAt(int nowMs) => resetsAt != null && resetsAt! > 0 && resetsAt! * 1000 <= nowMs;

  /// 時間窗的簡體中文名稱：沿用 `logic/limits.dart` 的 `limitLabel`（支援 `five_hour`、`seven_day`、`seven_day_opus`、
  /// `gemini-5h`、`3p-5h` 等後端實際送出的種類）。
  String get label =>
      limitLabel(Limit(kind: kind, usedPercent: usedPercent, resetsAt: resetsAt, windowMinutes: windowMinutes, at: at));
}

class MemberQuota {
  const MemberQuota({this.exhausted = false, this.label, this.resetsAt});

  factory MemberQuota.fromJson(Object? json) {
    final map = _map(json);
    return MemberQuota(
      exhausted: map['exhausted'] == true,
      label: _as<String>(map['label']),
      resetsAt: _int(map['resetsAt']),
    );
  }

  final bool exhausted;
  final String? label;

  /// 毫秒（與 `limits[].resetsAt` 的秒不同）。
  final int? resetsAt;
}

class MemberAttention {
  const MemberAttention({required this.kind, required this.reason, this.since});

  factory MemberAttention.fromJson(Json json) => MemberAttention(
    kind: _as<String>(json['kind']) ?? '',
    reason: _as<String>(json['reason']) ?? '',
    since: _int(json['since']),
  );

  final String kind;
  final String reason;
  final int? since;

  /// 等你批准／回答（共用 `teamWaitingAttentionKinds`）：一律畫琥珀。
  bool get waiting => teamWaitingAttentionKinds.contains(kind);

  /// 嚴重阻斷或退出（共用 `teamCriticalAttentionKinds`）：畫危險紅。
  bool get isCritical => teamCriticalAttentionKinds.contains(kind);
}

class MemberVacation {
  const MemberVacation({this.until, this.note});

  factory MemberVacation.fromJson(Json json) =>
      MemberVacation(until: _int(json['until']), note: _as<String>(json['note']));

  final int? until;
  final String? note;
}

class MemberContextUsage {
  const MemberContextUsage({required this.tokens, required this.window});

  factory MemberContextUsage.fromJson(Json json) =>
      MemberContextUsage(tokens: _int(json['tokens']) ?? 0, window: _int(json['window']) ?? 0);

  final int tokens;
  final int window;

  double? get share => window > 0 ? (tokens / window).clamp(0.0, 1.0) : null;
}

class MemberLiveState {
  const MemberLiveState({
    this.liveState = 'idle',
    this.attention,
    this.vacation,
    this.sleepingAt,
    this.quota,
    this.limits = const [],
    this.context,
  });

  factory MemberLiveState.fromJson(Object? json) {
    final map = _map(json);
    return MemberLiveState(
      liveState: _as<String>(map['liveState']) ?? 'idle',
      attention: map['attention'] is Map ? MemberAttention.fromJson(_map(map['attention'])) : null,
      vacation: map['vacation'] is Map ? MemberVacation.fromJson(_map(map['vacation'])) : null,
      sleepingAt: _int(map['sleepingAt']),
      quota: map['quota'] is Map ? MemberQuota.fromJson(_map(map['quota'])) : null,
      limits: [for (final item in _list(map['limits'])) MemberLimit.fromJson(item)],
      context: map['context'] is Map ? MemberContextUsage.fromJson(_map(map['context'])) : null,
    );
  }

  final String liveState;
  final MemberAttention? attention;
  final MemberVacation? vacation;
  final int? sleepingAt;
  final MemberQuota? quota;
  final List<MemberLimit> limits;
  final MemberContextUsage? context;
}

class DashboardMember {
  const DashboardMember({
    required this.sessionId,
    required this.displayName,
    this.role = 'member',
    this.agent = '',
    this.profile = '',
    this.load = const MemberLoad(),
    this.done = 0,
    this.reworkDone = 0,
    this.reworks = 0,
    this.reviews = const MemberReviewScores(),
    this.state = const MemberLiveState(),
  });

  factory DashboardMember.fromJson(Json json) => DashboardMember(
    sessionId: _as<String>(json['sessionId']) ?? '',
    displayName: _as<String>(json['displayName']) ?? '',
    role: _as<String>(json['role']) ?? 'member',
    agent: _as<String>(json['agent']) ?? '',
    profile: _as<String>(json['profile']) ?? '',
    load: MemberLoad.fromJson(json['load']),
    done: _int(json['done']) ?? 0,
    reworkDone: _int(json['reworkDone']) ?? 0,
    reworks: _int(json['reworks']) ?? 0,
    reviews: MemberReviewScores.fromJson(json['reviews']),
    state: MemberLiveState.fromJson(json['state']),
  );

  final String sessionId;
  final String displayName;
  final String role;
  final String agent;
  final String profile;
  final MemberLoad load;
  final int done;
  final int reworkDone;
  final int reworks;
  final MemberReviewScores reviews;
  final MemberLiveState state;

  bool get isLeader => role == 'leader';
}

/// 額度重置文字（1.3.5）：「额度已用完 · 18:00 重置」；跨日時帶月日，無重置時間只寫「额度已用完」。
String dashboardQuotaExhaustedText(int? resetsAt, {required int now, required int tz}) {
  if (resetsAt == null || resetsAt <= 0) return '额度已用完';
  final reset = _localTime(resetsAt, tz);
  final today = _localTime(now, tz);
  final time = '${_two(reset.hour)}:${_two(reset.minute)}';
  final sameDay = reset.year == today.year && reset.month == today.month && reset.day == today.day;
  return sameDay ? '额度已用完 · $time 重置' : '额度已用完 · ${reset.month}月${reset.day}日 $time 重置';
}

/// 休假狀態文字（5.5）：「休假中」或「休假中 · 周三回归」／「休假中 · 12/10 回归」。
String dashboardVacationText(MemberVacation? vacation, {required int now, required int tz}) {
  final until = vacation?.until;
  if (until == null || until <= 0) return '休假中';
  final at = _localTime(until, tz);
  final today = _localTime(now, tz);
  final diffDays = DateTime.utc(
    at.year,
    at.month,
    at.day,
  ).difference(DateTime.utc(today.year, today.month, today.day)).inDays;
  if (diffDays == 0) return '休假中 · 今天回归';
  if (diffDays > 0 && diffDays <= 6) {
    const weekdays = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    return '休假中 · ${weekdays[at.weekday - 1]}回归';
  }
  return '休假中 · ${_two(at.month)}/${_two(at.day)} 回归';
}

/// 額度去重後的分組（1.3.5）：依 (`agent`, `profile`) 去重，列出共用它的成員。
class QuotaGroup {
  const QuotaGroup({
    required this.agent,
    required this.profile,
    required this.members,
    this.quota,
    this.limits = const [],
  });

  final String agent;
  final String profile;
  final List<String> members;
  final MemberQuota? quota;
  final List<MemberLimit> limits;

  bool get exhausted => quota?.exhausted == true;
}

/// 比較同組同 kind 的兩筆額度讀數：先看讀數時間 `at`（後端目前不送，保留相容），再看 `resetsAt`（相差超過 120 秒
/// 視為不同時間窗、取較晚者；120 秒以內視為同窗以容忍 `resets_in_seconds` 換算誤差），同窗取 `usedPercent` 較大者。
bool _isFresherLimit(MemberLimit candidate, MemberLimit current) {
  final cAt = candidate.at;
  final curAt = current.at;
  if (cAt != null && curAt != null && cAt != curAt) return cAt > curAt;
  if (cAt != null && curAt == null) return true;
  if (cAt == null && curAt != null) return false;
  final cReset = candidate.resetsAt ?? 0;
  final curReset = current.resetsAt ?? 0;
  if ((cReset - curReset).abs() > 120) return cReset > curReset;
  return candidate.usedPercent > current.usedPercent;
}

/// 1.3.5：依 (`agent`, `profile`) 去重；不同 CLI 即使 profile 相同也分開列；同組同 kind 取最新一筆讀數。
List<QuotaGroup> deduplicateMemberQuotas(List<DashboardMember> members) {
  final order = <(String, String)>[];
  final namesByKey = <(String, String), List<String>>{};
  final quotaByKey = <(String, String), MemberQuota?>{};
  final limitOrderByKey = <(String, String), List<String>>{};
  final limitsByKind = <(String, String), Map<String, MemberLimit>>{};

  for (final member in members) {
    final agent = member.agent.trim();
    if (agent.isEmpty) continue;
    final key = (agent.toLowerCase(), member.profile.trim());
    if (!namesByKey.containsKey(key)) {
      order.add(key);
      namesByKey[key] = [];
      limitOrderByKey[key] = [];
      limitsByKind[key] = {};
    }
    final display = member.displayName.trim();
    if (display.isNotEmpty && !namesByKey[key]!.contains(display)) {
      namesByKey[key]!.add(display);
    }
    final q = member.state.quota;
    if (q != null) {
      final prev = quotaByKey[key];
      if (prev == null ||
          (q.exhausted && !prev.exhausted) ||
          (q.exhausted == prev.exhausted && (q.resetsAt ?? 0) > (prev.resetsAt ?? 0))) {
        quotaByKey[key] = q;
      }
    }
    final map = limitsByKind[key]!;
    final kinds = limitOrderByKey[key]!;
    for (final limit in member.state.limits) {
      final prev = map[limit.kind];
      if (prev == null) {
        kinds.add(limit.kind);
        map[limit.kind] = limit;
      } else if (_isFresherLimit(limit, prev)) {
        map[limit.kind] = limit;
      }
    }
  }

  final out = <QuotaGroup>[];
  for (final key in order) {
    final quota = quotaByKey[key];
    final kinds = limitOrderByKey[key]!;
    final map = limitsByKind[key]!;
    final limits = [for (final kind in kinds) map[kind]!];
    if (quota?.exhausted != true && limits.isEmpty) continue;
    out.add(QuotaGroup(agent: key.$1, profile: key.$2, members: namesByKey[key]!, quota: quota, limits: limits));
  }
  out.sort((a, b) {
    final rank = dashboardAgentRank(a.agent).compareTo(dashboardAgentRank(b.agent));
    if (rank != 0) return rank;
    final name = a.agent.compareTo(b.agent);
    return name != 0 ? name : a.profile.compareTo(b.profile);
  });
  return out;
}

/// 成員表格排序欄位（可依負載、完成、返工、評分、上下文排序）。
enum MemberSortKey { none, load, done, reworks, score, context }

List<DashboardMember> sortDashboardMembers(
  List<DashboardMember> members, {
  required MemberSortKey by,
  bool descending = true,
}) {
  if (by == MemberSortKey.none) return members;
  final list = [...members];
  int dir(int cmp) => descending ? -cmp : cmp;
  list.sort((a, b) {
    final cmp = switch (by) {
      MemberSortKey.none => 0,
      MemberSortKey.load => dir(a.load.total.compareTo(b.load.total)),
      MemberSortKey.done => dir(a.done.compareTo(b.done)),
      MemberSortKey.reworks => dir(a.reworks.compareTo(b.reworks)),
      MemberSortKey.score => _compareNullable(a.reviews.latest, b.reviews.latest, descending: descending),
      MemberSortKey.context => _compareNullable(a.state.context?.share, b.state.context?.share, descending: descending),
    };
    return cmp != 0 ? cmp : a.displayName.compareTo(b.displayName);
  });
  return list;
}

/// 判斷面板成員是否應歸入「已休假」折疊分組：一般成員休假中，或統籌休假生效期間的原統籌。
bool isDashboardMemberInVacationGroup(DashboardMember member, {TeamSummary? team}) {
  if (member.state.vacation != null || member.state.liveState == 'vacation') return true;
  if (team != null && team.leaderVacation?.isActive == true) {
    final matched = team.memberBySession(member.sessionId);
    if (matched != null && matched.isPrimaryLeader) return true;
    if (team.primaryLeaderSessionId == member.sessionId) return true;
  }
  return false;
}

/// 將面板成員依休假狀態分為在崗與已休假兩組，並在各組內分別套用排序。
({List<DashboardMember> onDuty, List<DashboardMember> onVacation}) splitDashboardMembersByVacation(
  List<DashboardMember> members, {
  TeamSummary? team,
  MemberSortKey by = MemberSortKey.none,
  bool descending = true,
}) {
  final onDuty = <DashboardMember>[];
  final onVacation = <DashboardMember>[];
  for (final member in members) {
    if (isDashboardMemberInVacationGroup(member, team: team)) {
      onVacation.add(member);
    } else {
      onDuty.add(member);
    }
  }
  return (
    onDuty: sortDashboardMembers(onDuty, by: by, descending: descending),
    onVacation: sortDashboardMembers(onVacation, by: by, descending: descending),
  );
}

/// 統計面板已休假分組內處於等待批准或受阻狀態的成員數（供折疊時顯示提醒點與數量）。
({int waitingApproval, int blocked, int total, bool destructive}) dashboardVacationGroupAlerts(
  Iterable<DashboardMember> onVacation,
) {
  var waitingApproval = 0;
  var blocked = 0;
  var total = 0;
  for (final member in onVacation) {
    final waiting = member.state.liveState == 'waiting_approval' || member.state.attention?.waiting == true;
    final isBlocked = member.state.liveState == 'blocked';
    if (waiting) waitingApproval++;
    if (isBlocked) blocked++;
    if (waiting || isBlocked) total++;
  }
  return (waitingApproval: waitingApproval, blocked: blocked, total: total, destructive: blocked > 0);
}

int _compareNullable(double? a, double? b, {required bool descending}) {
  if (a == null && b == null) return 0;
  if (a == null) return 1; // 無資料一律放後面。
  if (b == null) return -1;
  return descending ? b.compareTo(a) : a.compareTo(b);
}

/// 成員狀態的語意分類（供畫面照 5.5 節上圖示與文字色）。
enum MemberVisualTone { success, warning, destructive, muted, neutral }

/// 解析後的成員狀態：[vacationNote] 在成員已標記休假但仍在收尾或等批准時，另外附註休假回歸資訊，不蓋掉實際狀態。
typedef MemberStatusDisplay = ({String text, MemberVisualTone tone, String iconKind, String? vacationNote});

/// 解析成員的目前狀態文字、色調與圖示類型（1.4、5.5 節；等你一律琥珀、異常嚴重程度共用 `teamCriticalAttentionKinds`、
/// 額度用完僅依 `liveState == 'quota_exhausted'` 判斷，休假中仍在工作或等批准者照實際狀態顯示並附註休假）。
/// [cli] 是成員會話這一刻的 CLI 狀態（會話清單那一筆）：工作中而 CLI 正在重新連線模型服務時，寫「正在重新连接（第 2/5 次）」，
/// 說明灰。
MemberStatusDisplay resolveMemberStatus(
  DashboardMember member, {
  required int now,
  required int tz,
  CliState? cli,
  TeamSummary? team,
}) {
  final st = member.state;
  final primaryActiveLeave =
      team != null &&
      team.leaderVacation?.isActive == true &&
      (team.memberBySession(member.sessionId)?.isPrimaryLeader == true ||
          team.primaryLeaderSessionId == member.sessionId);
  final effectiveVacation =
      st.vacation ?? (primaryActiveLeave ? MemberVacation(until: team.leaderVacation!.until) : null);
  final vacationNote = effectiveVacation != null ? dashboardVacationText(effectiveVacation, now: now, tz: tz) : null;

  // 等你批准／提問最優先，一律琥珀（含超過 5 分鐘同時帶有 awaitingApproval／awaitingAnswer 事故的情況）。
  final attention = st.attention;
  if ((attention != null && attention.waiting) || st.liveState == 'waiting_approval') {
    final reason = attention != null && attention.waiting && attention.reason.isNotEmpty ? attention.reason : '等待用户批准';
    return (text: reason, tone: MemberVisualTone.warning, iconKind: 'waiting', vacationNote: vacationNote);
  }
  // 後端 `quota` 只看該 CLI 帳號是否用完，與成員即時狀態無關；僅於 liveState 為 quota_exhausted 時顯示額度用完。
  if (st.liveState == 'quota_exhausted') {
    return (
      text: dashboardQuotaExhaustedText(st.quota?.resetsAt, now: now, tz: tz),
      tone: MemberVisualTone.destructive,
      iconKind: 'quota',
      vacationNote: vacationNote,
    );
  }
  if (attention != null) {
    return (
      text: attention.reason.isNotEmpty ? attention.reason : '需要关注',
      tone: attention.isCritical ? MemberVisualTone.destructive : MemberVisualTone.neutral,
      iconKind: attention.isCritical ? 'critical' : 'attention',
      vacationNote: vacationNote,
    );
  }
  if (st.liveState == 'blocked') {
    return (text: '任务已暂停', tone: MemberVisualTone.neutral, iconKind: 'blocked', vacationNote: vacationNote);
  }
  if (st.liveState == 'running') {
    final retry = retryText(cli);
    if (retry != null) {
      return (text: retry, tone: MemberVisualTone.neutral, iconKind: 'reconnecting', vacationNote: vacationNote);
    }
    return (text: '工作中', tone: MemberVisualTone.success, iconKind: 'running', vacationNote: vacationNote);
  }
  if (st.liveState == 'vacation' || primaryActiveLeave) {
    return (
      text: dashboardVacationText(effectiveVacation, now: now, tz: tz),
      tone: MemberVisualTone.muted,
      iconKind: 'vacation',
      vacationNote: null,
    );
  }
  if (st.liveState == 'standby') {
    return (text: '待启动', tone: MemberVisualTone.muted, iconKind: 'standby', vacationNote: vacationNote);
  }
  if (st.liveState == 'done') {
    return (text: '任务已完成', tone: MemberVisualTone.muted, iconKind: 'done', vacationNote: vacationNote);
  }
  if (st.liveState == 'sleeping' || st.sleepingAt != null) {
    return (text: '休眠中', tone: MemberVisualTone.muted, iconKind: 'sleeping', vacationNote: vacationNote);
  }
  if (st.liveState == 'ended') {
    return (text: '已结束', tone: MemberVisualTone.muted, iconKind: 'ended', vacationNote: vacationNote);
  }
  return (text: '空闲', tone: MemberVisualTone.muted, iconKind: 'idle', vacationNote: vacationNote);
}

/// 所有成員評分走勢共用的縱軸範圍（照實際資料範圍，不固定從 0 起，使 68–90 區間的升降清晰可辨）。
({double min, double max}) memberScoreBounds(List<DashboardMember> members) {
  double? lo;
  double? hi;
  for (final member in members) {
    for (final point in member.reviews.series) {
      lo = lo == null ? point.score : math.min(lo, point.score);
      hi = hi == null ? point.score : math.max(hi, point.score);
    }
  }
  if (lo == null || hi == null) return (min: 0.0, max: 100.0);
  final minVal = math.max(0.0, (lo - 5).floorToDouble());
  final maxVal = math.max(math.min(100.0, (hi + 5).ceilToDouble()), minVal + 10);
  return (min: minVal, max: math.max(maxVal, hi));
}

// ---- 需求與批次每一列的時間（以精簡文字呈現） ----

/// 批次的時間：進行中、整合中寫「开始于 12/06 · 已进行 2 天」；已合入寫「已合入 · 用时 4 小时」。沒有開始時間、已取消，或
/// 已合入而缺起訖時是 null（不猜）。
String? batchTimeText(DashboardBatch batch, {required int now, required int tz}) {
  final started = batch.startedAt;
  switch (batch.status) {
    case 'running' || 'integrating':
      if (started == null) return null;
      return '开始于 ${dashboardShortDate(started, tz: tz)} · 已进行 ${dashboardDuration(math.max(0, now - started))}';
    case 'merged':
      final ended = batch.endedAt;
      if (started == null || ended == null || ended < started) return null;
      return '已合入 · 用时 ${dashboardDuration(ended - started)}';
    default:
      return null;
  }
}

/// 需求的開始：它底下最早開始的批次（需求登記不等於開始做）。沒有開始過的批次時是 null。
int? requirementStartedAt(DashboardRequirement requirement, List<DashboardBatch> batches) {
  int? earliest;
  for (final batch in batches) {
    final at = batch.startedAt;
    if (batch.requirementId != requirement.id || at == null) continue;
    if (earliest == null || at < earliest) earliest = at;
  }
  return earliest;
}

/// 需求的時間：開放而已有批次開始時寫「开始于 12/06 · 已进行 2 天」；已完成寫「已完成 · 用时 …」（從最早的批次開始算）。
/// 沒有批次時從登記算，意義不同，寫成「已完成 · 自登记起用时 …」。尚未開始、已取消或算不出時是 null。
String? requirementTimeText(
  DashboardRequirement requirement,
  List<DashboardBatch> batches, {
  required int now,
  required int tz,
}) {
  final started = requirementStartedAt(requirement, batches);
  switch (requirement.status) {
    case 'open':
      if (started == null) return null;
      return '开始于 ${dashboardShortDate(started, tz: tz)} · 已进行 ${dashboardDuration(math.max(0, now - started))}';
    case 'done':
      final from = started ?? requirement.createdAt;
      final to = requirement.finishedAt;
      if (from == null || to == null || to < from) return null;
      final label = started == null ? '自登记起用时' : '用时';
      return '已完成 · $label ${dashboardDuration(to - from)}';
    default:
      return null;
  }
}
