// 用量統計：後端 `GET /api/v1/usage?days=` 與會話用量 `GET /api/v1/sessions/{id}/usage` 的回應，以及畫面用的純函式（數字
// 格式、補齊每一天、依目錄合併專案、token 構成）。對應 web/src/usage.ts。
// 測試在 test/logic/usage_test.dart（搬自 web/src/usage.test.ts、sessionUsage.test.ts）。
import 'dart:math' as math;

import 'format.dart' show relativeTime;
import 'paths.dart' show isWindowsPath, windowsParts;

export 'chart_scale.dart' show niceCeiling;

/// JS 的 Math.round：剛好一半時往正無限大進位。
int _round(num value) {
  final down = value.floor();
  return value - down >= 0.5 ? down + 1 : down;
}

/// 整數加上千分位（`toLocaleString('en-US')`）：4012 → 4,012。
String _grouped(int value) {
  final digits = value.abs().toString();
  final out = StringBuffer(value < 0 ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) out.write(',');
    out.write(digits[i]);
  }
  return out.toString();
}

/// 美元金額：不到一分錢寫「<$0.01」，一百以下留兩位小數，以上取整數加千分位。
String formatUsd(double value) {
  if (!value.isFinite || value <= 0) return r'$0';
  if (value < 0.01) return r'<$0.01';
  if (value < 100) return '\$${value.toStringAsFixed(2)}';
  return '\$${_grouped(_round(value))}';
}

/// 拆開的一小項花費（例如這一輪的輸入）常常不到一分錢：多留一位（$0.004），再小寫「<$0.001」。
String formatPartUsd(double value) {
  if (value >= 0.01) return formatUsd(value);
  if (value >= 0.001) return '\$${value.toStringAsFixed(3)}';
  return value > 0 ? r'<$0.001' : r'$0';
}

const _units = [(1e3, 'k'), (1e6, 'M'), (1e9, 'B'), (1e12, 'T')];

/// JS 的 Number 轉字串：整數不帶小數點（1.0 → 1）。
String _jsNumber(double value) => value == value.roundToDouble() ? value.round().toString() : value.toString();

/// token 數取三位有效數字：999、1.23k、45.6M、1.2B。
String formatTokens(num value) {
  if (!value.isFinite || value <= 0) return '0';
  if (value < 999.5) return '${_round(value)}';
  for (final (size, unit) in _units) {
    // 進位後滿 1000 就改用下一個單位，避免出現「1000k」。
    final scaled = double.parse((value / size).toStringAsPrecision(3));
    if (scaled < 1000) return '${_jsNumber(scaled)}$unit';
  }
  return '${_round(value / 1e12)}T';
}

/// 整數加千分位（`Math.round(value).toLocaleString('en-US')`）。
String formatCount(num value) => _grouped(_round(value));

/// 多久以前（「3 分钟前」）：分鐘、小時、天後面加「前」，其他（「刚刚」、日期）照原樣。
String timeAgo(int at, int now) {
  final text = relativeTime(at, now);
  return RegExp(r'(分钟|小时|天)$').hasMatch(text) ? '$text前' : text;
}

int _count(Object? value) => value is num ? value.toInt() : 0;

double? _cost(Object? value) => value is num ? value.toDouble() : null;

String _text(Object? value) => value is String ? value : '';

Map<String, dynamic>? _object(Object? value) => value is Map ? value.cast<String, dynamic>() : null;

List<Map<String, dynamic>> _rows(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is Map) item.cast<String, dynamic>(),
];

/// token 數；`input` 不含快取讀寫，`output` 含思考 token。`costUsd` 是依 API 標價逐則估算的費用（美元），範圍內完全查
/// 不到價格時是 null。
class UsageTokens {
  const UsageTokens({this.input = 0, this.output = 0, this.cacheRead = 0, this.cacheWrite = 0, this.costUsd});

  factory UsageTokens.fromJson(Map<String, dynamic>? json) => json == null
      ? const UsageTokens()
      : UsageTokens(
          input: _count(json['input']),
          output: _count(json['output']),
          cacheRead: _count(json['cacheRead']),
          cacheWrite: _count(json['cacheWrite']),
          costUsd: _cost(json['costUsd']),
        );

  final int input;
  final int output;
  final int cacheRead;
  final int cacheWrite;
  final double? costUsd;
}

/// 全部 token（輸入、輸出、快取讀取與寫入）。
int totalTokens(UsageTokens tokens) => tokens.input + tokens.output + tokens.cacheRead + tokens.cacheWrite;

/// 一天一個 CLI 的用量；`date` 是執行機器本機時區的日期 YYYY-MM-DD。
class UsageDay extends UsageTokens {
  UsageDay.fromJson(Map<String, dynamic> json)
    : date = _text(json['date']),
      agent = _text(json['agent']),
      super(
        input: _count(json['input']),
        output: _count(json['output']),
        cacheRead: _count(json['cacheRead']),
        cacheWrite: _count(json['cacheWrite']),
        costUsd: _cost(json['costUsd']),
      );

  final String date;
  final String agent;
}

/// 一個模型的用量：`model` 是模型 ID（紀錄裡沒有時是空字串），`messages` 是回覆了幾次。
class UsageModel extends UsageTokens {
  UsageModel.fromJson(Map<String, dynamic> json)
    : agent = _text(json['agent']),
      model = _text(json['model']),
      messages = _count(json['messages']),
      costs = _costs(json['costs']),
      super(
        input: _count(json['input']),
        output: _count(json['output']),
        cacheRead: _count(json['cacheRead']),
        cacheWrite: _count(json['cacheWrite']),
        costUsd: _cost(json['costUsd']),
      );

  final String agent;
  final String model;
  final int messages;

  /// 費用依類別拆開（input、output、cacheRead、cacheWrite，美元）：照標價的比例分掉實際的總費用；查不到價格時是 null。
  final Map<String, double>? costs;
}

Map<String, double>? _costs(Object? value) => value is Map
    ? {
        for (final MapEntry(:key, :value) in value.entries)
          if (key is String && value is num) key: value.toDouble(),
      }
    : null;

/// 一個工作目錄的用量（`cwd` 不明時是空字串）。
class UsageProject extends UsageTokens {
  UsageProject.fromJson(Map<String, dynamic> json)
    : agent = _text(json['agent']),
      cwd = _text(json['cwd']),
      sessions = _count(json['sessions']),
      super(
        input: _count(json['input']),
        output: _count(json['output']),
        cacheRead: _count(json['cacheRead']),
        cacheWrite: _count(json['cacheWrite']),
        costUsd: _cost(json['costUsd']),
      );

  final String agent;
  final String cwd;
  final int sessions;
}

/// 一段 CLI 對話的用量。
class UsageSession extends UsageTokens {
  UsageSession.fromJson(Map<String, dynamic> json)
    : agent = _text(json['agent']),
      sessionId = _text(json['sessionId']),
      cwd = _text(json['cwd']),
      title = json['title'] is String ? json['title'] as String : null,
      updatedAt = _count(json['updatedAt']),
      super(
        input: _count(json['input']),
        output: _count(json['output']),
        cacheRead: _count(json['cacheRead']),
        cacheWrite: _count(json['cacheWrite']),
        costUsd: _cost(json['costUsd']),
      );

  final String agent;
  final String sessionId;
  final String cwd;
  final String? title;
  final int updatedAt;
}

/// 用量統計（`GET /usage?days=`）：`from`、`to` 是統計範圍的第一天與最後一天（含，執行機器的本機日期）；`today`、`week`、
/// `month` 是今天、近 7 天、近 30 天（都含今天，不受 days 影響）；`costPartial`：有模型不在價格表裡，費用合計偏低。
class UsageReport {
  UsageReport.fromJson(Map<String, dynamic> json)
    : generatedAt = _count(json['generatedAt']),
      from = _text(json['from']),
      to = _text(json['to']),
      days = [for (final item in _rows(json['days'])) UsageDay.fromJson(item)],
      byModel = [for (final item in _rows(json['byModel'])) UsageModel.fromJson(item)],
      byProject = [for (final item in _rows(json['byProject'])) UsageProject.fromJson(item)],
      sessions = [for (final item in _rows(json['sessions'])) UsageSession.fromJson(item)],
      today = UsageTokens.fromJson(_object(_object(json['totals'])?['today'])),
      week = UsageTokens.fromJson(_object(_object(json['totals'])?['week'])),
      month = UsageTokens.fromJson(_object(_object(json['totals'])?['month'])),
      costPartial = json['costPartial'] == true;

  final int generatedAt;
  final String from;
  final String to;
  final List<UsageDay> days;
  final List<UsageModel> byModel;
  final List<UsageProject> byProject;
  final List<UsageSession> sessions;
  final UsageTokens today;
  final UsageTokens week;
  final UsageTokens month;
  final bool costPartial;
}

/// 單一會話的用量（`GET /sessions/{id}/usage`）：它綁定過的每段 CLI 對話（含子代理）的全部紀錄，不限日期；
/// `conversations` 依綁定的先後（在 CLI 裡 /clear 之後的新對話是另一段）。
class SessionUsageReport {
  SessionUsageReport.fromJson(Map<String, dynamic> json)
    : generatedAt = _count(json['generatedAt']),
      total = UsageTokens.fromJson(_object(json['total'])),
      byModel = [for (final item in _rows(json['byModel'])) UsageModel.fromJson(item)],
      conversations = [for (final item in _rows(json['conversations'])) UsageSession.fromJson(item)],
      costPartial = json['costPartial'] == true;

  final int generatedAt;
  final UsageTokens total;
  final List<UsageModel> byModel;
  final List<UsageSession> conversations;
  final bool costPartial;
}

/// 會話用量的路徑。時區要與用量統計送一樣的值（兩者在後端共用快取，換時區會整個重新解析）；`offset` 是比 UTC 快幾分鐘
/// （東正西負），預設照這台裝置的時區。
String sessionUsagePath(String sessionId, [int? offset]) =>
    '/sessions/${Uri.encodeComponent(sessionId)}/usage?tz=${offset ?? DateTime.now().timeZoneOffset.inMinutes}';

/// 每一天的合計（各 CLI 加總）；沒有用量的日子也在，沒有任何費用的日子 `costUsd` 是 null。
class DailyPoint extends UsageTokens {
  const DailyPoint({required this.date, super.input, super.output, super.cacheRead, super.cacheWrite, super.costUsd});

  final String date;
}

/// `YYYY-MM-DD` → `M/D`。
String shortDate(String date) {
  final parts = date.split('-');
  if (parts.length < 3) return date;
  final month = int.tryParse(parts[1]);
  final day = int.tryParse(parts[2]);
  return month == null || day == null ? date : '$month/$day';
}

/// `from`～`to`（含）的每一天；以 UTC 推算日期，不受這台裝置所在時區影響。
List<String> dateRange(String from, String to) {
  final start = DateTime.tryParse('${from}T00:00:00Z');
  final end = DateTime.tryParse('${to}T00:00:00Z');
  final dates = <String>[];
  if (start == null || end == null) return dates;
  for (var at = start; !at.isAfter(end) && dates.length < 400; at = at.add(const Duration(days: 1))) {
    dates.add(at.toIso8601String().substring(0, 10));
  }
  return dates;
}

/// 範圍內每一天各 CLI 的合計；沒有任何費用的日子不帶 costUsd。
List<DailyPoint> dailySeries({required String from, required String to, required List<UsageDay> days}) {
  final sums = <String, List<num?>>{
    for (final date in dateRange(from, to)) date: <num?>[0, 0, 0, 0, null],
  };
  for (final day in days) {
    final sum = sums[day.date];
    if (sum == null) continue;
    sum[0] = sum[0]! + day.input;
    sum[1] = sum[1]! + day.output;
    sum[2] = sum[2]! + day.cacheRead;
    sum[3] = sum[3]! + day.cacheWrite;
    if (day.costUsd != null) sum[4] = (sum[4] ?? 0) + day.costUsd!;
  }
  return [
    for (final MapEntry(key: date, value: sum) in sums.entries)
      DailyPoint(
        date: date,
        input: sum[0]!.toInt(),
        output: sum[1]!.toInt(),
        cacheRead: sum[2]!.toInt(),
        cacheWrite: sum[3]!.toInt(),
        costUsd: sum[4]?.toDouble(),
      ),
  ];
}

/// 依目錄合併各 CLI 的專案用量（一列）。
class ProjectRow {
  ProjectRow(this.cwd);

  final String cwd;
  final agents = <String>[];
  var sessions = 0;
  var tokens = 0;
  double? costUsd;
}

/// 同一目錄的各 CLI 用量合併成一列，依 token 數排序。
List<ProjectRow> mergeProjects(List<UsageProject> projects) {
  final rows = <String, ProjectRow>{};
  for (final project in projects) {
    final row = rows.putIfAbsent(project.cwd, () => ProjectRow(project.cwd));
    if (!row.agents.contains(project.agent)) row.agents.add(project.agent);
    row.sessions += project.sessions;
    row.tokens += totalTokens(project);
    if (project.costUsd != null) row.costUsd = (row.costUsd ?? 0) + project.costUsd!;
  }
  return rows.values.toList()..sort((a, b) {
    final order = b.tokens.compareTo(a.tokens);
    return order != 0 ? order : a.cwd.compareTo(b.cwd);
  });
}

/// token 構成的一列：數量與佔全部 token 的比例（0–1）。
typedef TokenPart = ({String key, String label, int value, double share});

/// 輸入、輸出、快取讀取、快取寫入四列，順序固定。
List<TokenPart> tokenParts(UsageTokens tokens) {
  final total = totalTokens(tokens);
  double share(int value) => total > 0 ? value / total : 0;
  return [
    (key: 'input', label: '输入', value: tokens.input, share: share(tokens.input)),
    (key: 'output', label: '输出', value: tokens.output, share: share(tokens.output)),
    (key: 'cacheRead', label: '缓存读取', value: tokens.cacheRead, share: share(tokens.cacheRead)),
    (key: 'cacheWrite', label: '缓存写入', value: tokens.cacheWrite, share: share(tokens.cacheWrite)),
  ];
}

/// 快取命中率：兩位小數（「92.35%」）；有一點但不到 0.01%、或差一點滿的，不四捨五入成 0.00% 或 100.00%。
String formatHitRate(double share) {
  if (!(share > 0)) return '0.00%';
  final percent = math.min(share, 1) * 100;
  if (percent < 0.01) return '<0.01%';
  if (percent > 99.99 && percent < 100) return '>99.99%';
  return '${percent.toStringAsFixed(2)}%';
}

/// 比例取整數百分比；有一點但不到 1%、或差一點滿的，不四捨五入成 0% 或 100%。
String formatShare(double share) {
  if (!(share > 0)) return '0%';
  if (share < 0.01) return '<1%';
  if (share > 0.99 && share < 1) return '>99%';
  return '${_round(math.min(share, 1) * 100)}%';
}

/// 目錄名稱與縮短的上層路徑（只留最後兩段），讓同名的目錄分得出來。
({String name, String parent}) splitPath(String cwd) {
  if (isWindowsPath(cwd)) {
    final parts = windowsParts(cwd);
    if (parts.isEmpty) return (name: cwd, parent: '');
    if (parts.length == 1) return (name: cwd.trim(), parent: '');
    final name = parts.last;
    final rest = parts.sublist(0, parts.length - 1);
    final parent = rest.length > 2
        ? '…\\${rest.sublist(rest.length - 2).join(r'\')}'
        : (rest.length == 1 && !cwd.startsWith(r'\\') ? '${rest.first}\\' : rest.join(r'\'));
    return (name: name, parent: parent);
  }
  final trimmed = cwd.replaceAll(RegExp(r'/+$'), '');
  if (trimmed.isEmpty) return (name: cwd, parent: '');
  final parts = trimmed.split('/');
  final last = parts.removeLast();
  final name = last.isEmpty ? trimmed : last;
  final rest = [
    for (final part in parts)
      if (part.isNotEmpty) part,
  ];
  if (rest.isEmpty) return (name: name, parent: trimmed.startsWith('/') ? '/' : '');
  final parent = rest.length > 2 ? '…/${rest.sublist(rest.length - 2).join('/')}' : '/${rest.join('/')}';
  return (name: name, parent: parent);
}
