// 會話等級的設定：專案裡的設定檔清單與本會話允許的規則（`GET /sessions/{id}/settings`）。「管理会话」的總覽、「项目里的
// 设置文件」與各 CLI 的權限頁共用同一份。對應 web/src/SessionPages.tsx 的 useSessionSettings；讀不到對話紀錄的會話（終端）
// 沒有。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/agent_files.dart';

class SessionSettingsState extends ChangeNotifier {
  SessionSettingsState(this.api, this.session, {this.enabled = true}) {
    if (enabled) unawaited(refresh());
  }

  final Api api;
  final String session;
  final bool enabled;

  /// 讀到的設定；還沒讀到是 null。
  SessionSettings? data;

  /// 讀不到的原因。
  String? error;
  var _disposed = false;

  bool get loading => data == null && error == null;

  /// 重讀（存了專案的設定檔以後：清單上的修改時間、總覽那一列寫的幾條跟著重讀）。
  Future<void> refresh() async {
    if (!enabled) return;
    try {
      data = SessionSettings.fromJson(await api.get<Map<String, dynamic>>(sessionSettingsPath(session)));
      error = null;
    } on ApiError catch (failure) {
      error = failure.message;
    }
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
