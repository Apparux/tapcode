// 會話到目前的用量（依 API 標價估算的花費與 token 數）：在看的時候向事件連線登記（follow {id, usage: true, tz}），後端馬上
// 送一份，之後對話紀錄（含子代理）一變就重算送來（`usage`），不輪詢；推送一直沒到（事件連線還沒連上、舊的後端）時用一般
// 請求讀一次。對應 web/src/useSessionUsage.ts、transcriptFeed.ts 的 followUsage；「管理会话」的「用量」那一列與「会话用量」
// 共用這一份。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/usage.dart';
import 'workspace.dart';

class SessionUsageFeed extends ChangeNotifier {
  SessionUsageFeed(this.space, this.session) {
    space.listen(_message);
    space.onReady(_follow);
    _follow();
    _fallback = Timer(const Duration(seconds: 2), () => unawaited(fetch()));
  }

  final ServerSpace space;
  final String session;

  /// 讀到的用量；還沒拿到是 null。
  SessionUsageReport? report;

  /// 讀不到的原因（手動重新統計、或還沒有任何數字時才顯示）。
  String? error;

  /// 正在用一般請求讀（手動重新統計）。
  var fetching = false;
  Timer? _fallback;
  var _closed = false;

  int get _zone => DateTime.now().timeZoneOffset.inMinutes;

  void _follow() {
    if (!_closed) space.send({'type': 'follow', 'id': session, 'usage': true, 'tz': _zone});
  }

  void _message(Map<String, dynamic> message) {
    if (_closed || message['type'] != 'usage' || message['id'] != session) return;
    final value = message['report'];
    if (value is! Map) return;
    _fallback?.cancel();
    report = SessionUsageReport.fromJson(value.cast<String, dynamic>());
    error = null;
    notifyListeners();
  }

  /// 用一般請求讀一次（推送沒到、按了「重新统计」）。
  Future<void> fetch() async {
    if (_closed) return;
    fetching = true;
    notifyListeners();
    try {
      final value = await space.api.get<Map<String, dynamic>>(sessionUsagePath(session, _zone));
      if (_closed) return;
      report = SessionUsageReport.fromJson(value);
      error = null;
    } on ApiError catch (failure) {
      if (_closed) return;
      error = failure.message;
    } finally {
      fetching = false;
      if (!_closed) notifyListeners();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _fallback?.cancel();
    space.unlisten(_message);
    space.offReady(_follow);
    space.send({'type': 'unfollow', 'id': session, 'usage': true, 'tz': _zone});
  }

  @override
  void dispose() {
    close();
    super.dispose();
  }
}
