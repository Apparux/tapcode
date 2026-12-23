// 輸入卡上改語言轉換的設定（網頁端 plugins/default/lang-convert/src/sync.ts 與 zhtw/settings.ts 的 sessionOverride）：
// - 「发送前自动转为繁体」在輸入卡切換只影響這個會話：記在 App 的記憶體裡，同一個會話的輸入卡與小欄位（提問的「其他」、
//   拒绝并说明）共用，在哪裡切換其他的跟著變；不送上伺服器（網頁端也只記在頁面裡）。
// - 同步預覽、寫法、個人詞庫與點選紀錄存在伺服器上（plugin-data/lang-convert/settings.json），手機與電腦共用：讀伺服器上
//   現在的那一份、換掉改過的鍵、整份存回去，存好之後這台的輸入卡重讀（其他裝置等事件連線）。同一台一次存一個，前一個存好
//   才讀下一個，連點兩下不會蓋掉。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../api/api.dart';
import '../../state/plugins.dart';

const _plugin = 'lang-convert';

/// 各會話切換過的「发送前自动转为繁体」（會話 ID → 開或關）。
class ZhSessionOverrides extends ChangeNotifier {
  final _values = <String, bool>{};

  /// 沒切換過時是 null（照設定裡這種 CLI 的預設）。
  bool? of(String session) => _values[session];

  void set(String session, bool on) {
    if (_values[session] == on) return;
    _values[session] = on;
    notifyListeners();
  }

  @visibleForTesting
  void clear() => _values.clear();
}

/// App 裡的那一份。
final zhSessionOverrides = ZhSessionOverrides();

/// 各台正在存的那一次（一次存一個）。
final _saving = Expando<Future<void>>();

/// 改伺服器上的設定：[change] 收伺服器上現在的那一份（還沒存過是 null），傳回要存的整份。存好之後這台的輸入卡重讀設定。
Future<void> updateZhTwSettings(Api api, Map<String, dynamic> Function(Map<String, dynamic>? current) change) {
  final store = pluginStoreOf(api);
  Future<void> save() async {
    final current = await store.settings(_plugin);
    await store.saveSettings(_plugin, change(current));
    store.remoteChanged();
  }

  final next = (_saving[api] ?? Future<void>.value()).then((_) => save());
  _saving[api] = next.catchError((Object _) {});
  return next;
}
