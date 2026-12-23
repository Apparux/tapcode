// 後端重啟（部署了新的後端）停掉的會話：會話欄頂上一塊提示與「全部恢复」，那幾個會話的「已中断」畫面多一顆「全部恢复
// （N 个）」。按了由後端一個一個接著原來的對話重新開（POST /sessions/batch 的 restore：照每段對話最後用的模型、審批模式
// 與思考強度，不送任何訊息），不自動開；新的會話由事件連線帶進來，工作區照接替的關係換過去。沒恢復成的寫原因；按叉這台
// 不再提示這一次停掉的（記著後端這次啟動的時間）。對應 web/src/App.tsx 的 restartIds、restoring、restoreAll、
// dismissRestart。只算本機（第一台記住的伺服器）的：其他伺服器的會話跟本機後端這次啟動的時間比不出什麼。
import 'package:flutter/foundation.dart';

import '../logic/agent_kinds.dart' show resumes;
import '../logic/session_list.dart';
import 'prefs.dart';
import 'workspace.dart';

/// 會話欄頂上的那一塊（sidebar.dart 的 RestartNote；網頁端 Sidebar.tsx 的 RestartPrompt）。
typedef RestartPrompt = ({
  /// 這次重啟停掉、還沒恢復的有幾個。
  int count,

  /// 正在一個一個恢復。
  bool busy,

  /// 有幾個沒恢復成的原因。
  String? error,
  VoidCallback onRestore,

  /// 不再提示（這次重啟停掉的這幾個，這台裝置）。
  VoidCallback onDismiss,
});

class Restarts extends ChangeNotifier {
  Restarts(this.prefs);

  final Prefs prefs;

  /// 正在恢復；沒恢復成的原因（網頁端的 restoring）。
  var busy = false;
  String? error;

  /// 這次重啟停掉、還列在會話欄裡、接得回原來對話且所屬項目仍存在的會話（logic/session_list.dart 的 interruptedByRestart）。
  List<String> idsOf(ServerSpace? local, String? activeId) => local == null
      ? const []
      : [
          for (final session in interruptedByRestart(local.sessions, activeId, local.bootedAt, resumes))
            if (!local.isProjectUnavailable(session.projectId)) session.id,
        ];

  /// 會話欄頂上的提示：有沒恢復成的原因、或有停掉的會話而且這一次沒按過叉時才有。
  RestartPrompt? promptOf(ServerSpace? local, List<String> ids) {
    if (local == null) return null;
    if (error == null && (ids.isEmpty || prefs.restartDismissed == local.bootedAt)) return null;
    return (
      count: ids.length,
      busy: busy,
      error: error,
      onRestore: () => restoreAll(local, ids),
      onDismiss: () => dismiss(local),
    );
  }

  /// 全部恢復：後端一個一個開，照每段對話最後的設定；一次可能開好幾個 CLI，請求多等一會兒。
  Future<void> restoreAll(ServerSpace local, List<String> ids) async {
    if (ids.isEmpty || busy) return;
    busy = true;
    error = null;
    notifyListeners();
    try {
      final json = await local.api.post<Map<String, dynamic>>('/sessions/batch', {
        'action': BatchAction.restore.name,
        'ids': ids,
      }, const Duration(minutes: 2));
      final failed = failureText(BatchAction.restore, BatchResult.fromJson(json));
      error = failed.isEmpty ? null : failed;
    } catch (failure) {
      final message = '$failure';
      error = message.isNotEmpty ? message : '恢复失败';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// 按了叉：這台不再提示這次重啟停掉的（記著後端這次啟動的時間），沒恢復成的原因一起收起。
  void dismiss(ServerSpace local) {
    prefs.restartDismissed = local.bootedAt ?? 0;
    busy = false;
    error = null;
    notifyListeners();
  }
}
