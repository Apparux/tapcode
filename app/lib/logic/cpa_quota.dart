// CPA (CLIProxyAPI) 帳號池額度的資料結構與純格式化函式。
// 對應後端 server/src/cpa.rs 的 ConfigView、TestResult、PoolSnapshot、AccountQuota、QuotaWindow。
import 'limit_resets.dart';
import 'limits.dart';

/// 供應商篩選選項（空字串代表不過濾）。
const cpaProviderOptions = <(String, String)>[
  ('', '全部供应商'),
  ('codex', 'Codex'),
  ('claude', 'Claude'),
  ('antigravity', 'Antigravity'),
  ('gemini-cli', 'Gemini CLI'),
];

String cpaProviderLabel(String provider) => switch (provider.trim().toLowerCase()) {
  '' => '全部供应商',
  'codex' => 'Codex',
  'claude' => 'Claude',
  'antigravity' => 'Antigravity',
  'gemini-cli' || 'gemini' => 'Gemini CLI',
  final other => other,
};

/// 將後端回傳的帳號狀態與風險等級轉為介面顯示標籤。
String cpaStatusLabel(String status, {String risk = ''}) => switch (status.trim().toLowerCase()) {
  'ok' || 'available' || 'active' || 'ready' => switch (risk.trim().toLowerCase()) {
    'critical' => '告急',
    'warning' => '偏紧',
    _ => '可用',
  },
  'warning' => '偏紧',
  'cooldown' => '冷却中',
  'exhausted' => '已用尽',
  'disabled' => '已停用',
  'unavailable' => '不可用',
  'error' => '异常',
  _ => '未知',
};

/// 隱私模式馬賽克：遮蔽帳號名或郵箱，保留極少量辨識字元以便對照。
String cpaMaskLabel(String label) {
  final text = label.trim();
  if (text.isEmpty) return '••••';
  final at = text.indexOf('@');
  if (at > 0 && at < text.length - 1) {
    final user = text.substring(0, at);
    final domain = text.substring(at + 1);
    final chars = user.runes.toList(growable: false);
    final head = String.fromCharCode(chars.first);
    final tail = chars.length > 1 ? String.fromCharCode(chars.last) : '';
    return '$head••••$tail@$domain';
  }
  final chars = text.runes.toList(growable: false);
  if (chars.length <= 2) return '••••';
  return '${String.fromCharCode(chars.first)}••••${String.fromCharCode(chars.last)}';
}

/// 格式化刷新時間（「更新于 HH:mm:ss」；非當日顯示「更新于 MM-dd HH:mm」）。
String? cpaFetchedLabel(int fetchedAtMs, DateTime now) {
  if (fetchedAtMs <= 0) return null;
  final at = DateTime.fromMillisecondsSinceEpoch(fetchedAtMs);
  String two(int n) => n.toString().padLeft(2, '0');
  final sameDay = at.year == now.year && at.month == now.month && at.day == now.day;
  if (sameDay) {
    return '更新于 ${two(at.hour)}:${two(at.minute)}:${two(at.second)}';
  }
  return '更新于 ${two(at.month)}-${two(at.day)} ${two(at.hour)}:${two(at.minute)}';
}

/// 後端 `resetsAt` 與 `nextResetAt` 為 Unix 秒；容錯同時相容毫秒。
int? _epochToMs(Object? raw) {
  if (raw is! num) return null;
  final n = raw.toInt();
  if (n <= 0) return null;
  return n < 1_000_000_000_000 ? n * 1000 : n;
}

/// 某個 Agent 的 CPA 設定（後端絕不回傳明文管理密鑰，只回 hasKey）。
class CpaConfig {
  const CpaConfig({required this.enabled, required this.url, required this.provider, required this.hasKey});

  final bool enabled;
  final String url;
  final String provider;
  final bool hasKey;

  bool get configured => url.trim().isNotEmpty && hasKey;

  factory CpaConfig.fromJson(Map<String, dynamic> json) => CpaConfig(
    enabled: json['enabled'] == true,
    url: json['url'] is String ? json['url'] as String : '',
    provider: json['provider'] is String ? json['provider'] as String : '',
    hasKey: json['hasKey'] == true,
  );
}

/// 測試連線結果（POST /agents/{id}/cpa/test）。
class CpaTestResult {
  const CpaTestResult({
    required this.ok,
    this.apiVersion,
    required this.totalAccounts,
    required this.matchedAccounts,
    required this.message,
    this.error,
  });

  final bool ok;
  final String? apiVersion;
  final int totalAccounts;
  final int matchedAccounts;
  final String message;
  final String? error;

  factory CpaTestResult.fromJson(Map<String, dynamic> json) {
    final ok = json['ok'] == true;
    final total = ((json['totalAccounts'] ?? json['total']) as num?)?.toInt() ?? 0;
    final matched = (json['matchedAccounts'] as num?)?.toInt() ?? total;
    final err = json['error'] is String && (json['error'] as String).trim().isNotEmpty
        ? (json['error'] as String).trim()
        : null;
    final rawMsg = json['message'] is String ? (json['message'] as String).trim() : '';
    final msg = rawMsg.isNotEmpty ? rawMsg : (ok ? '连接成功' : (err ?? '连接测试失败'));
    final version = json['apiVersion'] is String && (json['apiVersion'] as String).trim().isNotEmpty
        ? (json['apiVersion'] as String).trim()
        : null;
    return CpaTestResult(
      ok: ok,
      apiVersion: version,
      totalAccounts: total,
      matchedAccounts: matched,
      message: msg,
      error: err ?? (ok ? null : msg),
    );
  }
}

/// 單一帳號裡的一個時間窗或模型額度。
class CpaQuotaWindow {
  const CpaQuotaWindow({
    required this.id,
    required this.label,
    required this.remainingPercent,
    required this.usedPercent,
    this.resetsAtMs,
    this.resetText,
    this.exhausted = false,
    this.risk = 'normal',
  });

  final String id;
  final String label;
  final double remainingPercent;
  final double usedPercent;

  /// 重置時刻（Unix 毫秒）。
  final int? resetsAtMs;
  final String? resetText;
  final bool exhausted;
  final String risk;

  factory CpaQuotaWindow.fromJson(Map<String, dynamic> json) {
    final rawRem = (json['remainingPercent'] as num?)?.toDouble();
    final rawUsed = (json['usedPercent'] as num?)?.toDouble();
    final rem = rawRem ?? (rawUsed != null ? 100 - rawUsed : 0.0);
    final used = rawUsed ?? (100 - rem);
    final id = (json['id'] ?? json['key']) is String ? (json['id'] ?? json['key']) as String : '';
    return CpaQuotaWindow(
      id: id,
      label: json['label'] is String ? json['label'] as String : id,
      remainingPercent: rem.clamp(0, 100),
      usedPercent: used.clamp(0, 100),
      resetsAtMs: _epochToMs(json['resetsAt'] ?? json['resetAt']),
      resetText: json['resetText'] is String ? json['resetText'] as String : null,
      exhausted: json['exhausted'] == true,
      risk: json['risk'] is String ? json['risk'] as String : 'normal',
    );
  }
}

/// 核銷 CPA 帳號一張重置卡的回應結果（POST /agents/{id}/cpa/resets/use）。
class CpaUseResetResult {
  const CpaUseResetResult({required this.outcome, this.resets, required this.message});

  final ResetOutcome? outcome;
  final Resets? resets;
  final String message;

  factory CpaUseResetResult.fromJson(Map<String, dynamic> json) => CpaUseResetResult(
    outcome: ResetOutcome.named(json['outcome']),
    resets: json['resets'] is Map ? Resets.fromJson((json['resets'] as Map).cast<String, dynamic>()) : null,
    message: json['message'] is String ? json['message'] as String : '',
  );
}

/// 帳號池中單一帳號的額度狀態。
class CpaAccountQuota {
  const CpaAccountQuota({
    required this.id,
    required this.label,
    this.email,
    required this.provider,
    this.planType,
    required this.status,
    this.statusMessage,
    this.disabled = false,
    this.unavailable = false,
    this.risk = 'unknown',
    required this.windows,
    this.resetCredits,
    this.error,
  });

  final String id;
  final String label;
  final String? email;
  final String provider;
  final String? planType;
  final String status;
  final String? statusMessage;
  final bool disabled;
  final bool unavailable;
  final String risk;
  final List<CpaQuotaWindow> windows;

  /// 該帳號可用的用量重置卡（Codex 帳號支援查詢與使用）。
  final Resets? resetCredits;
  final String? error;

  CpaAccountQuota copyWith({Resets? resetCredits}) => CpaAccountQuota(
    id: id,
    label: label,
    email: email,
    provider: provider,
    planType: planType,
    status: status,
    statusMessage: statusMessage,
    disabled: disabled,
    unavailable: unavailable,
    risk: risk,
    windows: windows,
    resetCredits: resetCredits ?? this.resetCredits,
    error: error,
  );

  factory CpaAccountQuota.fromJson(Map<String, dynamic> json) {
    final rawId = json['authIndex'] ?? json['id'];
    final id = rawId is String ? rawId : (rawId is num ? '$rawId' : '');
    return CpaAccountQuota(
      id: id,
      label: json['label'] is String ? json['label'] as String : '',
      email: json['email'] is String ? json['email'] as String : null,
      provider: json['provider'] is String ? json['provider'] as String : '',
      planType: json['planType'] is String ? json['planType'] as String : null,
      status: json['status'] is String ? json['status'] as String : 'unknown',
      statusMessage: json['statusMessage'] is String ? json['statusMessage'] as String : null,
      disabled: json['disabled'] == true,
      unavailable: json['unavailable'] == true,
      risk: json['risk'] is String ? json['risk'] as String : 'unknown',
      windows: [
        if (json['windows'] is List)
          for (final item in json['windows'] as List)
            if (item is Map) CpaQuotaWindow.fromJson(item.cast<String, dynamic>()),
      ],
      resetCredits: json['resetCredits'] is Map
          ? Resets.fromJson((json['resetCredits'] as Map).cast<String, dynamic>())
          : null,
      error: json['error'] is String ? json['error'] as String : null,
    );
  }
}

/// 帳號池摘要統計。
class CpaPoolSummary {
  const CpaPoolSummary({
    required this.total,
    required this.available,
    required this.warning,
    required this.exhausted,
    required this.disabled,
    this.minRemainingPercent,
    this.avgRemainingPercent,
    this.nextResetAtMs,
  });

  final int total;
  final int available;
  final int warning;
  final int exhausted;
  final int disabled;
  final double? minRemainingPercent;
  final double? avgRemainingPercent;

  /// 最近一次重置時刻（Unix 毫秒）。
  final int? nextResetAtMs;

  static const empty = CpaPoolSummary(total: 0, available: 0, warning: 0, exhausted: 0, disabled: 0);

  factory CpaPoolSummary.fromJson(Map<String, dynamic> json) => CpaPoolSummary(
    total: (json['total'] as num?)?.toInt() ?? 0,
    available: (json['available'] as num?)?.toInt() ?? 0,
    warning: (json['warning'] as num?)?.toInt() ?? 0,
    exhausted: (json['exhausted'] as num?)?.toInt() ?? 0,
    disabled: (json['disabled'] as num?)?.toInt() ?? 0,
    minRemainingPercent: (json['minRemainingPercent'] as num?)?.toDouble(),
    avgRemainingPercent: (json['avgRemainingPercent'] as num?)?.toDouble(),
    nextResetAtMs: _epochToMs(json['nextResetAt']),
  );
}

/// 帳號池完整快照（GET /agents/{id}/cpa/quota）。
class CpaPoolSnapshot {
  const CpaPoolSnapshot({
    required this.configured,
    required this.enabled,
    this.url,
    this.provider,
    required this.fetchedAt,
    required this.cached,
    required this.summary,
    required this.accounts,
    this.error,
  });

  final bool configured;
  final bool enabled;
  final String? url;
  final String? provider;
  final int fetchedAt;
  final bool cached;
  final CpaPoolSummary summary;
  final List<CpaAccountQuota> accounts;
  final String? error;

  /// 已配置且啟用（可於狀態列與詳情中展示）。
  bool get active => configured && enabled;

  /// 是否已執行過至少一次手動查詢並取得快照。
  bool get hasFetched => fetchedAt > 0;

  factory CpaPoolSnapshot.fromJson(Map<String, dynamic> json) => CpaPoolSnapshot(
    configured: json['configured'] == true,
    enabled: json['enabled'] == true,
    url: json['url'] is String ? json['url'] as String : null,
    provider: json['provider'] is String ? json['provider'] as String : null,
    fetchedAt: (json['fetchedAt'] as num?)?.toInt() ?? 0,
    cached: json['cached'] == true,
    summary: json['summary'] is Map
        ? CpaPoolSummary.fromJson((json['summary'] as Map).cast<String, dynamic>())
        : CpaPoolSummary.empty,
    accounts: [
      if (json['accounts'] is List)
        for (final item in json['accounts'] as List)
          if (item is Map) CpaAccountQuota.fromJson(item.cast<String, dynamic>()),
    ],
    error: json['error'] is String ? json['error'] as String : null,
  );
}

/// 簡短重置倒數文字（用於高密度卡片與進度條旁）。
String? cpaResetShort(int? resetAtMs, String? fallback, int nowMs) {
  if (resetAtMs != null && resetAtMs > 0) {
    final diffMs = resetAtMs - nowMs;
    if (diffMs <= 0) return '已重置';
    final totalMinutes = (diffMs / 60000).ceil();
    if (totalMinutes < 1) return '<1m';
    final days = totalMinutes ~/ (60 * 24);
    final hours = (totalMinutes % (60 * 24)) ~/ 60;
    final mins = totalMinutes % 60;
    if (days > 0) return hours > 0 ? '${days}d ${hours}h' : '${days}d';
    if (hours > 0) return mins > 0 ? '${hours}h ${mins}m' : '${hours}h';
    return '${mins}m';
  }
  final text = fallback?.trim() ?? '';
  return text.isEmpty ? null : text;
}

/// 精簡顯示 CPA 服務主機名稱（設定列摘要用）。
String cpaHostOf(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return '';
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) return trimmed;
  return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
}

/// 判斷單一 CPA 額度視窗屬於 5 小時短窗、本周長窗或其他（如單模型額度）。
String cpaWindowRole(CpaQuotaWindow window) {
  final id = window.id.trim().toLowerCase();
  final label = window.label.trim().toLowerCase();
  bool match(Iterable<String> keys) => keys.any((k) => id.contains(k) || label.contains(k));
  if (match(const ['5h', 'five_hour', 'five-hour', 'primary', '5 小时', '5小时'])) return 'short';
  if (match(const ['7d', 'seven_day', 'seven-day', 'week', 'secondary', '本周', '7 天', '7天'])) return 'week';
  return 'other';
}

/// 統一後的帳號池已用百分比摘要：狀態列雙環與卡片頂部摘要共用同一份計算結果，避免內外口徑不一致。
class CpaPoolUsage {
  const CpaPoolUsage({
    this.shortUsedPercent,
    this.shortResetAtSecs,
    this.weekUsedPercent,
    this.weekResetAtSecs,
    this.overallUsedPercent,
    this.overallResetAtSecs,
  });

  final double? shortUsedPercent;
  final int? shortResetAtSecs;
  final double? weekUsedPercent;
  final int? weekResetAtSecs;
  final double? overallUsedPercent;
  final int? overallResetAtSecs;

  bool get hasSplit => shortUsedPercent != null || weekUsedPercent != null;
}

/// 計算帳號池與狀態列共用的平均已用百分比（一律以「已用 %」為統一口徑）。
CpaPoolUsage cpaPoolUsage(CpaPoolSnapshot? snapshot) {
  if (snapshot == null || !snapshot.active || snapshot.summary.total <= 0) {
    return const CpaPoolUsage();
  }
  final activeWithWindows = snapshot.accounts
      .where((a) => !a.disabled && !a.unavailable && a.windows.isNotEmpty)
      .toList(growable: false);
  final pool = activeWithWindows.isNotEmpty
      ? activeWithWindows
      : snapshot.accounts.where((a) => a.windows.isNotEmpty).toList(growable: false);

  double shortSum = 0;
  int shortCount = 0;
  int? shortReset;
  double weekSum = 0;
  int weekCount = 0;
  int? weekReset;

  int? minReset(int? current, int? ms) {
    if (ms == null || ms <= 0) return current;
    final secs = ms ~/ 1000;
    return current == null || secs < current ? secs : current;
  }

  for (final acc in pool) {
    for (final win in acc.windows) {
      final used = win.usedPercent.clamp(0.0, 100.0);
      final role = cpaWindowRole(win);
      if (role == 'short') {
        shortSum += used;
        shortCount++;
        shortReset = minReset(shortReset, win.resetsAtMs);
      } else if (role == 'week') {
        weekSum += used;
        weekCount++;
        weekReset = minReset(weekReset, win.resetsAtMs);
      }
    }
  }

  final shortAvg = shortCount > 0 ? (shortSum / shortCount).clamp(0.0, 100.0) : null;
  final weekAvg = weekCount > 0 ? (weekSum / weekCount).clamp(0.0, 100.0) : null;

  final avgRem = snapshot.summary.avgRemainingPercent ?? snapshot.summary.minRemainingPercent;
  final double? overallUsed;
  if (avgRem != null) {
    overallUsed = (100 - avgRem).clamp(0.0, 100.0);
  } else if (snapshot.summary.available == 0) {
    overallUsed = 100.0;
  } else {
    overallUsed = ((snapshot.summary.total - snapshot.summary.available) * 100 / snapshot.summary.total).clamp(
      0.0,
      100.0,
    );
  }
  final nextReset = snapshot.summary.nextResetAtMs;
  final overallReset = nextReset != null && nextReset > 0 ? nextReset ~/ 1000 : null;

  return CpaPoolUsage(
    shortUsedPercent: shortAvg,
    shortResetAtSecs: shortReset ?? overallReset,
    weekUsedPercent: weekAvg,
    weekResetAtSecs: weekReset ?? overallReset,
    overallUsedPercent: overallUsed,
    overallResetAtSecs: overallReset,
  );
}

/// 當 CLI 沒有原生額度時，將已啟用的 CPA 帳號池轉為狀態列額度環資料（與卡片摘要完全同口徑）。
List<Limit> cpaPoolLimits(CpaPoolSnapshot? snapshot) {
  if (snapshot == null || !snapshot.active || snapshot.summary.total <= 0) return const [];
  final usage = cpaPoolUsage(snapshot);
  final at = snapshot.fetchedAt > 0 ? snapshot.fetchedAt : null;
  if (usage.hasSplit) {
    return [
      if (usage.shortUsedPercent != null)
        Limit(
          kind: 'five_hour',
          windowMinutes: 300,
          usedPercent: usage.shortUsedPercent!,
          resetsAt: usage.shortResetAtSecs,
          at: at,
        ),
      if (usage.weekUsedPercent != null)
        Limit(
          kind: 'seven_day',
          windowMinutes: 10080,
          usedPercent: usage.weekUsedPercent!,
          resetsAt: usage.weekResetAtSecs,
          at: at,
        ),
    ];
  }
  final overall = usage.overallUsedPercent;
  if (overall == null) return const [];
  return [Limit(kind: 'cpa_pool', usedPercent: overall, resetsAt: usage.overallResetAtSecs, at: at)];
}
