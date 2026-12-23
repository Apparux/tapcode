// 各會話在這台裝置上最後一次被看到的時刻（web/src/away.ts 的 lastSeen、markSeen，網頁端存在 localStorage 的
// tap-code.away）：回到會話時照它整理「离开 25 分钟：…」。只留最近的 120 個會話；存在 App 自己資料夾裡的 away.json
// （網頁版是 localStorage）。看著會話時每半分鐘記一次，寫檔不通知誰（不讓畫面跟著重畫）。
import 'dart:convert';

import '../platform/platform.dart';

class AwayStore {
  AwayStore._(this._file, this._seen);

  /// 測試用：不寫檔。
  AwayStore.memory([Map<String, int>? seen]) : _file = null, _seen = {...?seen};

  static Future<AwayStore> load() async {
    final file = await openLocal('away.json');
    final seen = <String, int>{};
    try {
      final text = file.read();
      final value = text == null ? null : jsonDecode(text);
      if (value is Map) {
        for (final MapEntry(:key, :value) in value.entries) {
          if (key is String && value is num) seen[key] = value.toInt();
        }
      }
    } catch (_) {
      // 讀不懂就當成沒有。
    }
    return AwayStore._(file, seen);
  }

  /// 最多記幾個會話。
  static const limit = 120;

  final LocalFile? _file;
  final Map<String, int> _seen;

  /// 這台裝置上次看這個會話的時刻（沒看過是 null）。
  int? lastSeen(String session) => _seen[session];

  /// 記下現在正在看這個會話；超過上限時留最近的。
  void markSeen(String session, int at) {
    _seen[session] = at;
    if (_seen.length > limit) {
      final kept = _seen.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
      _seen
        ..clear()
        ..addEntries(kept.take(limit));
    }
    _file?.write(jsonEncode(_seen));
  }
}
