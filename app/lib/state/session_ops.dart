// 「管理会话」「已隐藏的会话」（之後的會話欄右鍵選單）對一個會話做的事：置頂、改名、結束、刪除、一次處理幾個。對應
// web/src/sessionActions.ts 的 SessionActions 與 web/src/App.tsx 的 actions：請求送到會話所屬的那台（其他伺服器的經本機
// 後端轉過去），刪除、隱藏先在本機的清單改好（事件斷線時要等一會兒才更新），拿掉的會話交給工作區（不再保持掛載、正在
// 看的離開它）。
import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../logic/session_list.dart';
import 'workspace.dart';

class SessionOps {
  const SessionOps(this.workspace, {this.onRemoved});

  final Workspace workspace;

  /// 刪除、隱藏了這些會話（工作區不再保持掛載；正在看的那個被拿掉時離開它）。
  final ValueChanged<Set<String>>? onRemoved;

  ServerSpace _space(Session session) {
    final space = workspace.spaceOf(session.id);
    if (space == null) throw const ApiError.unreachable();
    return space;
  }

  String _path(Session session) => '/sessions/${Uri.encodeComponent(session.id)}';

  /// 置頂（各裝置共用）或取消。
  Future<void> pin(Session session, bool pinned) async {
    final api = _space(session).api;
    if (pinned) {
      await api.put<Object?>('${_path(session)}/pin');
    } else {
      await api.delete<Object?>('${_path(session)}/pin');
    }
  }

  /// 改名；null 是改回 CLI 的標題。
  Future<void> rename(Session session, String? name) =>
      _space(session).api.patch<Object?>(_path(session), {'name': name});

  /// 結束 CLI 程序（保留的輸出仍可查看）。
  Future<void> terminate(Session session) => _space(session).api.post<Object?>('${_path(session)}/terminate');

  /// 刪除（只刪 Tap-Code 裡的這條會話與輸出回放）：舊的後端沒有一次處理幾個的接口時用。
  Future<void> remove(Session session) async {
    final space = _space(session);
    await space.api.delete<Object?>(_path(session));
    space.settle('delete', {session.id}, DateTime.now().millisecondsSinceEpoch);
    onRemoved?.call({session.id});
  }

  /// 一次處理幾個會話（隱藏、取消隱藏、置頂、結束、刪除）：各台的會話各自送到那台；個別失敗不影響其他的，傳回成功與
  /// 失敗的會話，整個請求失敗時丟出錯誤。
  Future<BatchResult> batch(BatchAction action, List<String> ids) async {
    final spaces = {for (final space in workspace.spaces) space.server.id: space};
    final result = await batchByServer(ids, (id) => workspace.spaceOf(id)?.server.id, (server, list) async {
      final space = server == null ? workspace.spaces.firstOrNull : spaces[server];
      if (space == null) throw const ApiError.unreachable();
      final json = await space.api.post<Map<String, dynamic>>('/sessions/batch', {'action': action.name, 'ids': list});
      return BatchResult.fromJson(json);
    });
    final done = result.done.toSet();
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final space in workspace.spaces) {
      space.settle(action.name, done, now);
    }
    if ((action == BatchAction.delete || action == BatchAction.hide) && done.isNotEmpty) onRemoved?.call(done);
    return result;
  }
}
