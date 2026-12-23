// 模型價格狀態與來源正規化單元測試。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/model_prices.dart';

const builtin = PriceStatus(synced: false, builtinDate: '2026-11-26', source: 'models.dev');

void main() {
  // 本地時間 2026 年 11 月 10 日 14:02：在任何時區跑都寫同一個時刻。
  final at = DateTime(2026, 11, 10, 14, 2).millisecondsSinceEpoch;
  final syncedModelsDev = PriceStatus(
    synced: true,
    builtinDate: '2026-11-26',
    source: 'models.dev',
    preferredSource: 'models.dev',
    autoSync: true,
    supportsAutoSync: true,
    supportsPreferredSource: true,
    syncedAt: at,
    count: 168,
    from: 'models.dev',
  );
  final syncedLegacy = PriceStatus(
    synced: true,
    builtinDate: '2026-11-10',
    source: 'raw.githubusercontent.com',
    syncedAt: at,
    count: 148,
    from: 'raw.githubusercontent.com',
  );

  test('沒同步過寫內置的價格與核對日期', () {
    expect(pricesLine(builtin, at), '内置价格（2026-11-26 核对）');
    expect(pricesLine(null, at), '');
  });

  test('同步過寫幾個模型、什麼時候、正規化後的清楚來源名稱', () {
    expect(pricesLine(syncedModelsDev, at), '已同步 168 个模型 · 11月10日 14:02 · 来源 models.dev');
    // 舊版後端回傳 raw.githubusercontent.com 時兜底正規化為 LiteLLM。
    expect(pricesLine(syncedLegacy, at), '已同步 148 个模型 · 11月10日 14:02 · 来源 LiteLLM');
    // 隔年看：時間前面加年份。
    expect(
      pricesLine(syncedLegacy, DateTime(2027, 1, 2).millisecondsSinceEpoch),
      '已同步 148 个模型 · 2026年11月10日 14:02 · 来源 LiteLLM',
    );
    expect(
      pricesLine(PriceStatus(synced: true, builtinDate: '2026-11-10', source: 'x', syncedAt: at), at),
      '已同步 0 个模型 · 11月10日 14:02',
    );
  });

  test('normalizePriceSource 與 normalizePreferredPriceSource 正確正規化公開與自訂來源', () {
    expect(normalizePriceSource('models.dev'), 'models.dev');
    expect(normalizePriceSource('https://models.dev'), 'models.dev');
    expect(normalizePriceSource('https://models.dev/api.json'), 'models.dev');
    expect(normalizePriceSource('raw.githubusercontent.com'), 'LiteLLM');
    expect(normalizePriceSource('LiteLLM'), 'LiteLLM');
    expect(normalizePriceSource('litellm'), 'LiteLLM');
    expect(normalizePriceSource('自定义（prices.internal）'), '自定义（prices.internal）');
    expect(normalizePriceSource('自定义（litellm.corp.local）'), '自定义（litellm.corp.local）');
    expect(normalizePriceSource('  '), '');
    expect(normalizePreferredPriceSource('models.dev'), 'models.dev');
    expect(normalizePreferredPriceSource('litellm'), 'litellm');
    expect(normalizePreferredPriceSource('LiteLLM'), 'litellm');
    expect(normalizePreferredPriceSource(null), 'models.dev');
    expect(normalizePreferredPriceSource('unknown'), 'models.dev');
  });

  test('PriceStatus.fromJson 正確解析新欄位並相容舊版缺省欄位', () {
    final modern = PriceStatus.fromJson({
      'synced': true,
      'builtinDate': '2026-11-26',
      'source': 'https://models.dev',
      'preferredSource': 'litellm',
      'autoSync': true,
      'customUrl': false,
      'syncedAt': at,
      'count': 168,
      'from': 'raw.githubusercontent.com',
    });
    expect(modern.synced, isTrue);
    expect(modern.source, 'models.dev');
    expect(modern.preferredSource, 'litellm');
    expect(modern.autoSync, isTrue);
    expect(modern.customUrl, isFalse);
    expect(modern.supportsAutoSync, isTrue);
    expect(modern.supportsPreferredSource, isTrue);
    expect(modern.from, 'LiteLLM');

    final custom = PriceStatus.fromJson({
      'synced': false,
      'builtinDate': '2026-11-26',
      'source': '自定义（mirror.local）',
      'preferredSource': 'models.dev',
      'autoSync': false,
      'customUrl': true,
    });
    expect(custom.customUrl, isTrue);
    expect(custom.source, '自定义（mirror.local）');
    expect(custom.supportsAutoSync, isTrue);
    expect(custom.supportsPreferredSource, isTrue);

    final legacy = PriceStatus.fromJson({
      'synced': false,
      'builtinDate': '2026-11-10',
      'source': 'raw.githubusercontent.com',
    });
    expect(legacy.source, 'LiteLLM');
    expect(legacy.preferredSource, 'models.dev');
    expect(legacy.autoSync, isFalse);
    expect(legacy.customUrl, isFalse);
    expect(legacy.supportsAutoSync, isFalse);
    expect(legacy.supportsPreferredSource, isFalse);
  });

  test('用量頁的說明寫花費照哪一份價格算', () {
    expect(pricesBasis(builtin, at), '内置价格，2026-11-26 核对，含缓存读写与快速模式');
    expect(pricesBasis(syncedModelsDev, at), '价格同步于 11月10日 14:02，含缓存读写与快速模式');
    // 更早的後端沒有這個接口。
    expect(pricesBasis(null, at), '含缓存读写与快速模式');
  });
}
