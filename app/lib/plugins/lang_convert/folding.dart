// 對話搜尋的簡繁對照（plugins/default/lang-convert/src/folding.ts，tap.search.setFolding）：繁體字對到簡體字，取自轉換用的
// OpenCC 字典（STCharacters），跟輸入卡的轉換讀同一份 assets/zhtw/zhtw.json。只收一個字對一個字、長度一樣的，搜尋時位置
// 才對得回原文；一個繁體字對到好幾個簡體字時取第一個。
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../../api/api.dart';
import '../../state/search_folding.dart';
import 'engine.dart' show foldingFrom;
import 'load.dart';

export 'engine.dart' show foldingFrom;

Map<String, String> _parse(String text) =>
    foldingFrom((((jsonDecode(text) as Map)['dicts'] as Map)['STCharacters'] as String?) ?? '');

Map<String, String>? _cachedFolding;
Future<Map<String, String>>? _loadingFolding;

/// 載入對照表：若轉換引擎已載好或正在載入，直接共用同一份 `STCharacters` 對照，不重複讀取與解析 `zhtw.json`。
Future<Map<String, String>> loadZhFolding() {
  if (ZhTwLoader.shared.engine case final loaded?) {
    _cachedFolding = null;
    return SynchronousFuture(loaded.folding);
  }
  if (_cachedFolding case final cached?) return SynchronousFuture(cached);
  if (ZhTwLoader.shared.inFlight case final loadingEngine?) {
    return loadingEngine.then((loaded) => loaded.folding, onError: (_) => _loadFoldingAlone());
  }
  return _loadFoldingAlone();
}

Future<Map<String, String>> _loadFoldingAlone() => _loadingFolding ??= () async {
  try {
    final text = await rootBundle.loadString(ZhTwLoader.asset);
    rootBundle.evict(ZhTwLoader.asset);
    final parsed = await compute(_parse, text);
    if (ZhTwLoader.shared.engine == null) _cachedFolding = parsed;
    return ZhTwLoader.shared.engine?.folding ?? parsed;
  } finally {
    _loadingFolding = null;
  }
}();

/// 這台的語言轉換插件啟用著（「插件」裡沒停用）就把對照表接上對話搜尋（網頁端插件啟動時的 setFolding）。
Future<void> foldWithLangConvert(Api api) async {
  try {
    if ((await zhTwSettingsOf(api)).enabled) searchFolding.set(loadZhFolding);
  } catch (_) {
    // 讀不到設定：不分簡繁。
  }
}
