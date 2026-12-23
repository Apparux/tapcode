// 新的執行接替舊的：恢復、重新連接（設定 → Agent 改了之後）開的新會話帶著 `replaces` 指向舊的。正在看的舊會話換到
// 最新的那一個（恢復了又恢復就一路接到最新），不會留著一個一模一樣、已經結束的舊畫面；別的裝置恢復的也一樣。
// 重新連接換好了、正在看它時提示一聲；打開 App 之前就換好的不提示。對應 web/src/App.tsx 的 successor 那一段（855–930 行）。
// 重新連接換上的新執行，舊會話寫到一半的草稿跟過去（[Succession.adoptions]，網頁端的 adopted；草稿怎麼搬由工作區做）。
import '../api/models.dart';

/// 清單變了之後要做的：換到哪一個會話（正在看的被接替了；沒有是 null）、要不要提示「已用新的配置重新连接，对话接着来」。
typedef SuccessionStep = ({String? select, bool announce});

/// 每個舊會話最新的接替者（舊的 ID → 新的會話）。
Map<String, Session> _successors(List<Session> sessions) {
  final successor = <String, Session>{};
  for (final session in sessions) {
    final replaces = session.replaces;
    if (replaces == null || replaces.isEmpty) continue;
    final current = successor[replaces];
    if (current == null || session.createdAt > current.createdAt) successor[replaces] = session;
  }
  return successor;
}

class Succession {
  /// 這台按的重新連接換上的新執行（重新連接的接口傳回的）。
  final reconnected = <String>{};

  /// 已經提示過的新執行。
  final announced = <String>{};

  /// 已經把草稿帶過去的新執行（網頁端的 adopted）。
  final adopted = <String>{};

  /// 各台的清單都到了之後判斷過一次（網頁端的 primed）。
  var _primed = false;

  /// 重新連接換上、還沒帶過草稿的新執行（這台按的，或後端自己做的：舊的標著正在重新連接或已經換好；一般的恢復不算）：
  /// 舊會話 → 新會話。每一個只交出一次。
  List<({String from, String to})> adoptions(List<Session> sessions) {
    final found = <({String from, String to})>[];
    for (final MapEntry(key: old, value: next) in _successors(sessions).entries) {
      final previous = sessions.where((session) => session.id == old).firstOrNull?.reconnect;
      final mine = reconnected.contains(next.id);
      if (!mine && !(previous?.running ?? false) && !(previous?.done ?? false)) continue;
      if (adopted.add(next.id)) found.add((from: old, to: next.id));
    }
    return found;
  }

  /// 會話清單或正在看的會話變了：照接替的關係決定要不要換過去、要不要提示。[settled] 是各台都有了清單、或已經知道
  /// 連不上（網頁端的 workspace.settled）。
  SuccessionStep follow(List<Session> sessions, String? activeId, {bool settled = true}) {
    final successor = _successors(sessions);
    // 打開 App 之前就換好的（冷啟動、從背景被系統收掉後重開）不再提示：舊會話的「已经换好」存在後端，每次打開都
    // 還在。各台的清單都到了之後第一次看到的接替都當成提示過；這台按的、舊的還在重新連接的（打開之後才換好）除外。
    if (!_primed && settled) {
      _primed = true;
      for (final MapEntry(key: old, value: next) in successor.entries) {
        final previous = sessions.where((session) => session.id == old).firstOrNull?.reconnect;
        final inProgress = (previous?.running ?? false) || (previous?.pending ?? false);
        if (!reconnected.contains(next.id) && !inProgress) announced.add(next.id);
      }
    }
    if (successor.isEmpty) return (select: null, announce: false);
    Session? latest(String id) {
      final seen = {id};
      var next = successor[id];
      while (next != null && successor.containsKey(next.id) && !seen.contains(next.id)) {
        seen.add(next.id);
        next = successor[next.id];
      }
      return next;
    }

    var announce = false;
    for (final MapEntry(key: old, value: next) in successor.entries) {
      final previous = sessions.where((session) => session.id == old).firstOrNull?.reconnect;
      // 這台按的，或後端自己做的（排定的、別台按的：舊的標著正在重新連接或已經換好）；一般的恢復不提示。
      final mine = reconnected.contains(next.id);
      final done = previous?.done ?? false;
      if (!mine && !(previous?.running ?? false) && !done) continue;
      // 確定換好了（新的 CLI 撐過剛啟動那一下）、正在看它時提示一聲。
      if (_primed &&
          !announced.contains(next.id) &&
          (mine || done) &&
          next.status == 'running' &&
          (old == activeId || next.id == activeId)) {
        announced.add(next.id);
        announce = true;
      }
    }
    return (select: activeId == null ? null : latest(activeId)?.id, announce: announce);
  }
}
