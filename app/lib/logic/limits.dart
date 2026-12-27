// 方案額度的時間窗（5 小時、每週…）：整理 statusLine、Codex 紀錄與伺服器記著的數字，算出狀態列的額度圈。
// 對應 web/src/limits.ts，逐行搬過來；測試在 test/logic/limits_test.dart（搬自 web/src/limits.test.ts）。
// 只搬了狀態列畫圖要的（Limit、Pace、limitsOf、limitLabel、agentLimits、mergeLimits、currentLimits、statusRing、
// resetText），與額度小框要的 resetClock、spendText、paceText；weeklyLimit、limitShort 等用到時再搬。
import 'dart:math' as math;

import 'package:clock/clock.dart';

import '../api/models.dart' show Json;
import 'transcript.dart' show CliStatus;
import 'usage.dart' show formatUsd;

/// JS 的 Math.round：剛好一半時往正無限大進位（Dart 的 round 是遠離 0）。
int _round(num value) {
  final down = value.floor();
  return value - down >= 0.5 ? down + 1 : down;
}

int? _int(Object? value) => value is num ? value.toInt() : null;

double? _double(Object? value) => value is num ? value.toDouble() : null;

/// 方案額度的一個時間窗（5 小時、每週…），由 CLI 自己回報。
class Limit {
  const Limit({
    required this.kind,
    required this.usedPercent,
    this.resetsAt,
    this.windowMinutes,
    this.at,
    this.reset = false,
  });

  final String kind;
  final double usedPercent;

  /// 重設時間（Unix 秒）。
  final int? resetsAt;
  final int? windowMinutes;

  /// 這個數字是什麼時候的（毫秒）。
  final int? at;

  /// 重設時間已經過了：時間窗重新開始，之後還沒有新的數字（用量當作 0）。網頁端沒有這個欄位時是 undefined，這裡是 false。
  final bool reset;

  /// 網頁端的 `{ ...limit, usedPercent: 0, reset: true }`。
  Limit restarted() =>
      Limit(kind: kind, usedPercent: 0, resetsAt: resetsAt, windowMinutes: windowMinutes, at: at, reset: true);

  // 比的是內容（網頁端測試的 toEqual）。
  @override
  bool operator ==(Object other) =>
      other is Limit &&
      other.runtimeType == runtimeType &&
      other.kind == kind &&
      other.usedPercent == usedPercent &&
      other.resetsAt == resetsAt &&
      other.windowMinutes == windowMinutes &&
      other.at == at &&
      other.reset == reset;

  @override
  int get hashCode => Object.hash(kind, usedPercent, resetsAt, windowMinutes, at, reset);

  @override
  String toString() =>
      'Limit($kind, $usedPercent%, resetsAt: $resetsAt, windowMinutes: $windowMinutes, at: $at, reset: $reset)';
}

const _limitLabels = {
  'five_hour': '5 小时',
  'seven_day': '本周',
  'primary': '短期',
  'secondary': '本周',
  'spend_limit': '花费上限',
  'cpa_pool': '账号池',
  'gemini-5h': 'Gemini · 5 小时',
  'gemini-weekly': 'Gemini · 本周',
  '3p-5h': 'Claude and GPT · 5 小时',
  '3p-weekly': 'Claude and GPT · 本周',
};

final _modelWeek = RegExp(r'^seven_day_([a-z0-9]+)$', caseSensitive: false);
final _prefixedWindow = RegExp(
  r'^([a-z0-9]+)[-_](5h|weekly|five_hour|seven_day|primary|secondary|monthly)$',
  caseSensitive: false,
);

const _groupTitles = {'gemini': 'Gemini', '3p': 'Claude and GPT'};

/// 單一額度所屬的類型群組資訊：同種類型的 5 小時與本週等時間窗會收進同一張卡片。
typedef LimitGroupInfo = ({String key, String? title, String? subLabel, int order});

/// 判斷一條額度所屬的群組、群組標題（若有）、卡片內子項簡稱與排序權重（短窗在前、長窗在後）。
LimitGroupInfo limitGroupInfo(String kind, {int? windowMinutes}) {
  final prefixed = _prefixedWindow.firstMatch(kind);
  if (prefixed != null) {
    final prefix = prefixed.group(1)!.toLowerCase();
    final span = prefixed.group(2)!.toLowerCase();
    final isShort = span == '5h' || span == 'five_hour' || span == 'primary';
    final isWeek = span == 'weekly' || span == 'seven_day' || span == 'secondary';
    final isMonth = span == 'monthly';
    return (
      key: 'group:$prefix',
      title: _groupTitles[prefix] ?? '${prefix[0].toUpperCase()}${prefix.substring(1)}',
      subLabel: isShort ? '5 小时' : (isWeek ? '本周' : (isMonth ? '本月' : null)),
      order: windowMinutes ?? (isShort ? 300 : (isWeek ? 10080 : (isMonth ? 43200 : 999999))),
    );
  }
  if (kind == 'spend_limit') {
    return (key: 'spend_limit', title: null, subLabel: '花费上限', order: 0);
  }
  final model = _modelWeekName(kind);
  if (model != null) {
    return (key: 'model:${model.toLowerCase()}', title: null, subLabel: '本周 $model', order: windowMinutes ?? 10080);
  }
  if (kind == 'five_hour' ||
      kind == 'seven_day' ||
      kind == 'primary' ||
      kind == 'secondary' ||
      kind == 'monthly' ||
      (windowMinutes != null && windowMinutes > 0)) {
    final order =
        windowMinutes ??
        switch (kind) {
          'five_hour' || 'primary' => 300,
          'seven_day' || 'secondary' => 10080,
          'monthly' => 43200,
          _ => 999999,
        };
    return (key: 'plan', title: null, subLabel: null, order: order);
  }
  return (key: 'other:$kind', title: null, subLabel: null, order: 999999);
}

/// 同一類型群組的額度集合（用於將同類型的 5 小時與本週等時間窗合併顯示於同一張卡片）。
class LimitGroup<T> {
  const LimitGroup({required this.key, this.title, required this.items});

  final String key;
  final String? title;
  final List<T> items;
}

/// 將額度清單依類型分組：維持各群組首次出現的順序，組內依時間窗由短到長排列（5 小時在前、本週在後）。
List<LimitGroup<T>> groupByLimitKind<T>(
  List<T> items, {
  required String Function(T item) kindOf,
  int? Function(T item)? windowMinutesOf,
}) {
  final buckets = <String, ({String? title, List<(int order, int index, T item)> entries})>{};
  for (final (index, item) in items.indexed) {
    final info = limitGroupInfo(kindOf(item), windowMinutes: windowMinutesOf?.call(item));
    final bucket = buckets.putIfAbsent(info.key, () => (title: info.title, entries: []));
    bucket.entries.add((info.order, index, item));
  }
  return [
    for (final MapEntry(:key, :value) in buckets.entries)
      LimitGroup(
        key: key,
        title: value.title,
        items: [
          for (final entry
              in (value.entries..sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2))))
            entry.$3,
        ],
      ),
  ];
}

/// 某個模型自己的每週額度（seven_day_opus、seven_day_fable…）：傳回模型名稱。
String? _modelWeekName(String kind) {
  final name = _modelWeek.firstMatch(kind)?.group(1);
  return name == null ? null : '${name[0].toUpperCase()}${name.substring(1)}';
}

/// statusLine 的 rate_limits 與 Codex 紀錄的 limits 整理成同一種格式。`line` 是後端給的 statusLine（JSON）。
List<Limit> limitsOf([Json? line, CliStatus? status]) {
  final rates = line?['rate_limits'];
  final fromLine = <Limit>[
    if (rates is Map)
      for (final MapEntry(:key, :value) in rates.entries)
        if (key is String && value is Map && value['used_percentage'] is num)
          Limit(
            kind: key,
            usedPercent: (value['used_percentage'] as num).toDouble(),
            resetsAt: _int(value['resets_at']),
            windowMinutes: _int(value['window_minutes']),
            at: _int(line?['at']),
          ),
  ];
  if (fromLine.isNotEmpty) return fromLine;
  final fromLog = status?.limits;
  return fromLog == null
      ? []
      : [
          for (final limit in fromLog)
            Limit(
              kind: limit.kind,
              usedPercent: limit.usedPercent,
              resetsAt: limit.resetsAt,
              windowMinutes: limit.windowMinutes,
            ),
        ];
}

/// 額度時間窗的名稱：先看時間長度（Codex 有每月的視窗），再看種類。
String limitLabel(Limit limit) {
  // 同時回報多個模型群組時保留名稱，避免四條額度都只寫「5 小时／本周」。
  if (const {'gemini-5h', 'gemini-weekly', '3p-5h', '3p-weekly'}.contains(limit.kind)) {
    return _limitLabels[limit.kind]!;
  }
  final minutes = limit.windowMinutes;
  if (minutes == 300) return '5 小时';
  if (minutes == 10080) return '本周';
  if (minutes != null && minutes != 0 && minutes >= 40000 && minutes <= 45000) return '本月';
  if (minutes != null && minutes != 0) {
    return minutes % 1440 == 0 ? '${minutes ~/ 1440} 天' : '${_round(minutes / 60)} 小时';
  }
  final model = _modelWeekName(limit.kind);
  if (model != null) return '本周 $model';
  final label = _limitLabels[limit.kind];
  return label != null && label.isNotEmpty ? label : limit.kind;
}

/// 伺服器記下的這個 CLI 各時間窗最新的數字（所有會話裡最新的，見 web/src/quotaState.ts）。
List<Limit> agentLimits(List<Pace> windows, String agent) => [
  for (final window in windows)
    if (window.agent == agent)
      Limit(
        kind: window.kind,
        usedPercent: window.usedPercent,
        resetsAt: window.resetsAt,
        windowMinutes: window.windowMinutes,
        at: window.at,
      ),
];

/// 這個會話自己回報的與伺服器記下的合起來：伺服器有這個時間窗就照伺服器的，沒有才用會話自己的（還沒記下的種類）。
/// 哪個會話的數字最新只由伺服器判斷，這裡不比時間：CLI 重畫狀態列也會更新時間，數字卻是那個會話上一次請求時的。
List<Limit> mergeLimits(List<Limit> own, List<Limit> recorded) => [
  ...recorded,
  for (final limit in own)
    if (!recorded.any((item) => item.kind == limit.kind)) limit,
];

/// 事件推來的額度（[pushed]）加上 `GET /quota` 才有的花費（[loaded]）：數字與速度一律照推來的，同一個時間窗的花費照
/// 讀到的，推送沒寫的長度與開始時間也由它補上。推送沒有的時間窗照 [loaded]。
List<Pace> withSpent(List<Pace> pushed, List<Pace> loaded) => [
  for (final pace in pushed)
    switch (loaded.where((item) => item.agent == pace.agent && item.kind == pace.kind).firstOrNull) {
      final known? when sameWindow(known, pace) => pace.spent(known),
      _ => pace,
    },
  for (final pace in loaded)
    if (!pushed.any((item) => item.agent == pace.agent && item.kind == pace.kind)) pace,
];

/// 同一個時間窗：重設時間差兩分鐘以內（CLI 回報的秒數可能有一點出入）。
bool sameWindow(Limit a, Limit b) => switch ((a.resetsAt, b.resetsAt)) {
  (final x?, final y?) => (x - y).abs() <= 120,
  (null, null) => true,
  _ => false,
};

/// 現在的樣子：已經過了重設時間的時間窗重新開始，用量當作 0。
List<Limit> currentLimits(List<Limit> limits, [int? now]) {
  final at = now ?? DateTime.now().millisecondsSinceEpoch;
  return [
    for (final limit in limits)
      if (limit.resetsAt != null && limit.resetsAt != 0 && limit.resetsAt! * 1000 <= at) limit.restarted() else limit,
  ];
}

/// 會話與團隊統一使用已取得的原生額度；原生沒有任何時間窗時才採用插件提供的額度。
List<Limit> sessionQuotaLimits({
  required String agent,
  required List<Pace> windows,
  Json? freshLine,
  CliStatus? status,
  List<Limit> extraLimits = const [],
  int? now,
}) {
  final native = currentLimits(mergeLimits(limitsOf(freshLine, status), agentLimits(windows, agent)), now);
  return native.isNotEmpty ? native : extraLimits;
}

/// 額度圈的三段（見 status_row.dart 的 QuotaRing）：5 小時這類短的、整個方案的本週、這個會話用的模型自己的本週。
/// 網頁端的 `Partial<RingParts>` 也用它（沒有的那一段是 null）。
class RingParts {
  const RingParts({this.short, this.week, this.model});

  final Limit? short;
  final Limit? week;
  final Limit? model;
}

/// statusRing 的結果：三段之外，`arcs` 是滑過時照這個順序寫的那幾段，`main` 是旁邊寫數字的那一段。
class StatusRing extends RingParts {
  const StatusRing({super.short, super.week, super.model, this.arcs = const [], this.main});

  final List<Limit> arcs;
  final Limit? main;
}

final _words = RegExp('[^a-z0-9]+');

/// 狀態列的額度圈：外圈是整個方案較長的那個時間窗（本週；沒有時取本月這類），內圈是最短的（5 小時、短期），
/// 這個會話用的模型自己的每週額度（Fable、Opus…；Claude Code 只在用完時才回報，所以出現時通常是滿的）畫在外圈
/// 上逆時針那一段。沒有的不畫；花費上限是錢不是用量，不畫。`arcs` 是滑過時照這個順序寫的那幾段（短的、本週、
/// 模型自己的），`main` 是旁邊寫數字的那一段：用得最多的。
StatusRing statusRing(List<Limit> limits, [String? model]) {
  if (limits.any((limit) => limit.kind.startsWith('gemini-'))) {
    // 狀態列預設 Gemini；不依模型名稱或資料順序切換群組，完整面板仍列出所有額度。
    limits = limits.where((limit) => !limit.kind.startsWith('3p-')).toList();
  }
  bool short(Limit limit) =>
      limit.windowMinutes != null ? limit.windowMinutes! <= 1440 : limit.kind == 'five_hour' || limit.kind == 'primary';
  final words = model?.toLowerCase().split(_words) ?? const <String>[];
  final own = limits.where((limit) {
    final name = _modelWeekName(limit.kind);
    return name != null && words.contains(name.toLowerCase());
  }).firstOrNull;
  final long = limits
      .where((limit) => !short(limit) && _modelWeekName(limit.kind) == null && limit.kind != 'spend_limit')
      .toList();
  final plan =
      long
          .where((limit) => limit.windowMinutes == 10080 || limit.kind == 'seven_day' || limit.kind == 'secondary')
          .firstOrNull ??
      long.firstOrNull;
  final shortest = limits.where(short).firstOrNull;
  final arcs = [?shortest, ?plan, ?own];
  Limit? main;
  for (final limit in arcs) {
    if (main == null || limit.usedPercent > main.usedPercent) main = limit;
  }
  return StatusRing(short: shortest, week: plan, model: own, arcs: arcs, main: main);
}

/// 還有多久重設：「2 小时 30 分后重置」；過了寫「已重置」，沒有時間是空字串。
String resetText([int? seconds, int? now]) {
  if (seconds == null || seconds == 0) return '';
  final left = seconds * 1000 - (now ?? DateTime.now().millisecondsSinceEpoch);
  if (left <= 0) return '已重置';
  // 先四捨五入到分鐘再拆小時，不會出現「2 小时 60 分」。
  final total = math.max(1, _round(left / 60000));
  final hours = total ~/ 60;
  final minutes = total % 60;
  if (hours >= 24) return '${hours ~/ 24} 天 ${hours % 24} 小时后重置';
  if (hours == 0) return '$minutes 分后重置';
  return minutes != 0 ? '$hours 小时 $minutes 分后重置' : '$hours 小时后重置';
}

/// 後端算出來的速度（見 server quota.rs）：照最近的速度什麼時候用完。事件連線的 `quota` 送的就是這個的清單。
/// 欄位跟 Limit 一樣的那幾個（kind、usedPercent、resetsAt、windowMinutes、at）照 Limit 讀，額度圈與摘要直接拿它畫。
class Pace extends Limit {
  const Pace({
    required this.agent,
    required super.kind,
    required super.usedPercent,
    super.resetsAt,
    this.perHour,
    this.runsOutAt,
    required this.lasts,
    this.basis,
    required int super.at,
    super.windowMinutes,
    this.startsAt,
    this.spentUsd,
    this.spentPartial = false,
    this.budgetUsd,
    this.budgetPoints,
  });

  factory Pace.fromJson(Json json) => Pace(
    agent: json['agent'] is String ? json['agent'] as String : '',
    kind: json['kind'] is String ? json['kind'] as String : '',
    usedPercent: _double(json['usedPercent']) ?? 0,
    resetsAt: _int(json['resetsAt']),
    perHour: _double(json['perHour']),
    runsOutAt: _int(json['runsOutAt']),
    lasts: json['lasts'] == true,
    basis: json['basis'] is String ? json['basis'] as String : null,
    at: _int(json['at']) ?? 0,
    windowMinutes: _int(json['windowMinutes']),
    startsAt: _int(json['startsAt']),
    spentUsd: _double(json['spentUsd']),
    spentPartial: json['spentPartial'] == true,
    budgetUsd: _double(json['budgetUsd']),
    budgetPoints: _double(json['budgetPoints']),
  );

  /// 花費照 [known] 的（它沒有時不變），缺的時間窗長度與開始時間由它補上；數字與速度不變。
  Pace spent(Pace known) => Pace(
    agent: agent,
    kind: kind,
    usedPercent: usedPercent,
    resetsAt: resetsAt,
    perHour: perHour,
    runsOutAt: runsOutAt,
    lasts: lasts,
    basis: basis,
    at: at!,
    windowMinutes: windowMinutes ?? known.windowMinutes,
    startsAt: startsAt ?? known.startsAt,
    spentUsd: known.spentUsd ?? spentUsd,
    spentPartial: known.spentUsd == null ? spentPartial : known.spentPartial,
    budgetUsd: known.budgetUsd ?? budgetUsd,
    budgetPoints: known.budgetPoints ?? budgetPoints,
  );

  final String agent;

  /// 每小時用掉幾個百分點。
  final double? perHour;

  /// 照這個速度用完的時間（Unix 秒）。
  final int? runsOutAt;

  /// 重置前用不完。
  final bool lasts;

  /// `recent` 或 `average`。
  final String? basis;

  /// 時間窗開始的時間（Unix 秒）。
  final int? startsAt;

  /// 時間窗開始以來這台機器上的花費（依 API 標價估算，美元）。
  final double? spentUsd;

  /// 有查不到價格的紀錄（花費偏低）。
  final bool spentPartial;

  /// 推算整個時間窗大約能花多少（美元），見 limits.ts。
  final double? budgetUsd;

  /// 這個時間窗裡這台機器看著的百分點（不到 5 點時還在估算）；舊的後端沒有。
  final double? budgetPoints;

  @override
  bool operator ==(Object other) =>
      super == other &&
      other is Pace &&
      other.agent == agent &&
      other.perHour == perHour &&
      other.runsOutAt == runsOutAt &&
      other.lasts == lasts &&
      other.basis == basis &&
      other.startsAt == startsAt &&
      other.spentUsd == spentUsd &&
      other.spentPartial == spentPartial &&
      other.budgetUsd == budgetUsd &&
      other.budgetPoints == budgetPoints;

  @override
  int get hashCode => Object.hash(super.hashCode, agent, lasts, runsOutAt);

  @override
  String toString() => 'Pace($agent, $kind, $usedPercent%, windowMinutes: $windowMinutes, at: $at)';
}

/// 事件連線 `quota` 訊息的 `windows`（網頁端 useWorkspace.ts 的 receiveQuota）：不是清單時是空的。
List<Pace> pacesOf(Object? windows) => [
  if (windows is List)
    for (final window in windows)
      if (window is Map) Pace.fromJson(window.cast<String, dynamic>()),
];

String _two(int value) => value.toString().padLeft(2, '0');

/// 重設的本機時刻：今天的寫「今天 12:30」，其他天寫「10/16 12:30」。
String resetClock(int seconds, [DateTime? now]) {
  final at = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
  final today = now ?? clock.now();
  final time = '${_two(at.hour)}:${_two(at.minute)}';
  return at.year == today.year && at.month == today.month && at.day == today.day
      ? '今天 $time'
      : '${at.month}/${at.day} $time';
}

/// 時間窗開始以來這台機器上的花費，與照比例推算的總額（後端算的，見 server quota.rs）。
String? spendText(Pace? pace) {
  final spentUsd = pace?.spentUsd;
  if (pace == null || spentUsd == null) return null;
  final spent = '已花 ${formatUsd(spentUsd)}${pace.spentPartial ? '+' : ''}';
  // 這台機器看著的還太少（剛換機器、剛重置）：說還在估算，不拿時間窗的總用量硬推一個數字。
  final budget = pace.budgetUsd;
  if (budget == null || budget == 0) return pace.budgetPoints == null ? spent : '$spent · 可花多少还在估算';
  // 推算的總額只是大概，取到整數美元。
  return '$spent · 约可花 ${r'$'}${_grouped(_round(budget))}';
}

String _grouped(int value) {
  final digits = value.abs().toString();
  final out = StringBuffer(value < 0 ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) out.write(',');
    out.write(digits[i]);
  }
  return out.toString();
}

String _span(int ms) {
  final minutes = math.max(1, _round(ms / 60000));
  if (minutes < 60) return '$minutes 分钟';
  final hours = minutes ~/ 60;
  if (hours >= 24) return '${hours ~/ 24} 天 ${hours % 24} 小时';
  return minutes % 60 != 0 ? '$hours 小时 ${minutes % 60} 分' : '$hours 小时';
}

/// 推算時間窗總分鐘數：優先取欄位 `windowMinutes`，其次取 `pace.startsAt` 到 `resetsAt`，最後依 `kind` 推斷。
int? limitWindowMinutes(Limit limit, {Pace? pace}) {
  final direct = limit.windowMinutes;
  if (direct != null && direct > 0) return direct;
  final resetsAt = limit.resetsAt;
  final startsAt = pace?.startsAt;
  if (resetsAt != null && startsAt != null && resetsAt > startsAt) {
    final minutes = _round((resetsAt - startsAt) / 60);
    if (minutes > 0) return minutes;
  }
  final kind = limit.kind.toLowerCase();
  if (kind == 'five_hour' || kind == 'primary' || kind.endsWith('-5h') || kind.endsWith('_5h')) return 300;
  if (kind == 'seven_day' ||
      kind == 'secondary' ||
      kind.endsWith('-weekly') ||
      kind.endsWith('_weekly') ||
      _modelWeek.hasMatch(kind)) {
    return 10080;
  }
  if (kind == 'monthly' || kind.endsWith('-monthly') || kind.endsWith('_monthly')) return 43200;
  return null;
}

/// 計算當前時間在時間窗中的已流逝比例（0.0–1.0），供雙刻度進度條繪製時間游標 `|`。
double? limitTimeShare(Limit limit, int nowMs, {Pace? pace}) {
  if (limit.reset) return null;
  final resetsAt = limit.resetsAt;
  if (resetsAt == null || resetsAt <= 0) return null;
  final minutes = limitWindowMinutes(limit, pace: pace);
  if (minutes == null || minutes <= 0) return null;
  final windowMs = minutes * 60000;
  final remainingMs = resetsAt * 1000 - nowMs;
  return ((windowMs - remainingMs) / windowMs).clamp(0.0, 1.0);
}

/// 額度浮層的時間窗標題（如「5 小时窗口」「本周窗口」）。
String limitWindowTitle(Limit limit, {bool grouped = false}) {
  final base = grouped
      ? (limitGroupInfo(limit.kind, windowMinutes: limit.windowMinutes).subLabel ?? limitLabel(limit))
      : limitLabel(limit);
  if (base == '5 小时' || base == '本周' || base == '本月' || base == '短期') return '$base窗口';
  return base;
}

/// 額度小框裡速度那一行：會在重置前用完就提醒（多久後），用不完就說一聲。
({String text, bool warn})? paceText(Pace? pace, [int? now]) {
  if (pace == null) return null;
  final runsOut = pace.runsOutAt;
  if (runsOut != null && runsOut != 0) {
    final left = runsOut * 1000 - (now ?? DateTime.now().millisecondsSinceEpoch);
    return left <= 0 ? (text: '按目前速度已经用完', warn: true) : (text: '按目前速度约 ${_span(left)}后用完', warn: true);
  }
  if (pace.lasts) return (text: '按目前速度，重置前用不完', warn: false);
  return null;
}
