// 模型價格（`/prices`，共用於「设置 → 执行机器」與「用量统计」的「模型价格」區塊）。
import 'update.dart' show versionTime;

/// 預設偏好價格來源鍵值。
const defaultPreferredPriceSource = 'models.dev';

/// 將後端回傳的來源名稱或舊版主機／網址正規化為清楚的顯示名稱。
/// 新後端已回傳 `models.dev`、`LiteLLM` 或 `自定义（host）`；舊版後端仍可能回傳
/// `raw.githubusercontent.com` 或含 `models.dev` 的網址，於此統一兜底轉換。
String normalizePriceSource(String? raw) {
  final value = raw?.trim() ?? '';
  if (value.isEmpty) return '';
  if (value.startsWith('自定义')) return value;
  final lower = value.toLowerCase();
  if (lower == 'models.dev' ||
      lower == 'https://models.dev' ||
      lower == 'http://models.dev' ||
      lower.startsWith('https://models.dev/') ||
      lower.startsWith('http://models.dev/') ||
      lower == 'api.models.dev' ||
      lower.contains('models.dev/api.json')) {
    return 'models.dev';
  }
  if (lower == 'litellm' ||
      lower == 'raw.githubusercontent.com' ||
      lower.contains('litellm') ||
      lower.contains('githubusercontent.com')) {
    return 'LiteLLM';
  }
  return value;
}

/// 正規化偏好價格來源鍵值（僅支援 `models.dev` 與 `litellm`，缺省或不識別時回落 `models.dev`）。
String normalizePreferredPriceSource(String? raw) {
  final lower = raw?.trim().toLowerCase() ?? '';
  if (lower == 'litellm' || lower == 'raw.githubusercontent.com' || lower.contains('litellm')) {
    return 'litellm';
  }
  return defaultPreferredPriceSource;
}

/// 後端現在用哪一份模型價格：同步過照同步的那一份算，沒同步過照內置的價格表。
class PriceStatus {
  const PriceStatus({
    required this.synced,
    required this.builtinDate,
    required this.source,
    this.preferredSource = defaultPreferredPriceSource,
    this.autoSync = false,
    this.customUrl = false,
    this.supportsAutoSync = false,
    this.supportsPreferredSource = false,
    this.syncedAt,
    this.count,
    this.from,
  });

  factory PriceStatus.fromJson(Map<String, dynamic> json) {
    final hasAutoSync = json.containsKey('autoSync') && json['autoSync'] is bool;
    final hasPreferredSource = json.containsKey('preferredSource') && json['preferredSource'] is String;
    final rawFrom = json['from'] as String?;
    return PriceStatus(
      synced: json['synced'] == true,
      builtinDate: json['builtinDate'] as String? ?? '',
      source: normalizePriceSource(json['source'] as String? ?? ''),
      preferredSource: normalizePreferredPriceSource(json['preferredSource'] as String?),
      autoSync: json['autoSync'] == true,
      customUrl: json['customUrl'] == true,
      supportsAutoSync: hasAutoSync,
      supportsPreferredSource: hasPreferredSource,
      syncedAt: (json['syncedAt'] as num?)?.toInt(),
      count: (json['count'] as num?)?.toInt(),
      from: rawFrom == null ? null : normalizePriceSource(rawFrom),
    );
  }

  final bool synced;

  /// 內置的價格表最後一次核對的日期（`YYYY-MM-DD`）。
  final String builtinDate;

  /// 下次點擊「同步」或背景更新會前往的來源名稱（`models.dev`、`LiteLLM` 或 `自定义（host）`）。
  final String source;

  /// 使用者選擇的偏好公開來源鍵值（`models.dev` 或 `litellm`）。
  final String preferredSource;

  /// 是否開啟每 24 小時背景自動更新。
  final bool autoSync;

  /// 後端是否由環境變數 `TAP_CODE_PRICES_URL` 固定同步網址。
  final bool customUrl;

  /// 後端回應是否包含 `autoSync` 欄位（用以判斷是否支援 `PATCH /prices` 切換自動更新）。
  final bool supportsAutoSync;

  /// 後端回應是否包含 `preferredSource` 欄位（用以判斷是否支援 `PATCH /prices` 切換價格來源）。
  final bool supportsPreferredSource;

  final int? syncedAt;
  final int? count;

  /// 目前生效價格表的實際來源名稱。
  final String? from;
}

/// 「模型价格」那一列寫的現況。
String pricesLine(PriceStatus? status, int now) {
  if (status == null) return '';
  if (!status.synced) return '内置价格（${status.builtinDate} 核对）';
  final from = normalizePriceSource(status.from);
  final parts = ['已同步 ${status.count ?? 0} 个模型', versionTime(status.syncedAt, now), if (from.isNotEmpty) '来源 $from'];
  return parts.where((part) => part.isNotEmpty).join(' · ');
}

/// 用量頁說明裡括號的那一段：花費照哪一份價格算的。更早的後端沒有 `/prices`，不寫是哪一份。
String pricesBasis(PriceStatus? status, int now) {
  if (status == null) return '含缓存读写与快速模式';
  final which = status.synced ? '价格同步于 ${versionTime(status.syncedAt, now)}' : '内置价格，${status.builtinDate} 核对';
  return '$which，含缓存读写与快速模式';
}
