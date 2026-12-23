// 會話欄列哪些會話、「已隐藏」清單、接替的關係、批次操作與移除項目的說明。對應 web/src/sessionList.ts。
import 'dart:math';

import '../api/models.dart';
import 'agent_kinds.dart';
import 'stable_sort.dart';

/// 每個會話被誰取代（會話 ID → 取代它的會話 ID）：被「恢復」接續的舊會話歸給接續它的新執行，
/// 同一個 CLI 對話較舊的那次執行歸給最新的那次。仍在執行或正打開的會話自己就是一列，不歸給誰。
/// 隱藏的會話照樣算在內：隱藏了新的那次，舊的也不會冒出來。
Map<String, String> _owners(List<Session> sessions, String? activeId) {
  final successor = <String, Session>{};
  final newest = <String, Session>{};
  for (final session in sessions) {
    final replaces = session.replaces;
    if (replaces != null && replaces.isNotEmpty) {
      final current = successor[replaces];
      if (current == null || session.createdAt > current.createdAt) successor[replaces] = session;
    }
    final agentSessionId = session.agentSessionId;
    if (agentSessionId != null && agentSessionId.isNotEmpty) {
      final current = newest[agentSessionId];
      if (current == null || session.createdAt > current.createdAt) newest[agentSessionId] = session;
    }
  }
  final owner = <String, String>{};
  for (final session in sessions) {
    if (session.status == 'running' || session.id == activeId) continue;
    final agentSessionId = session.agentSessionId;
    final by =
        successor[session.id] ?? (agentSessionId != null && agentSessionId.isNotEmpty ? newest[agentSessionId] : null);
    if (by != null && by.id != session.id) owner[session.id] = by.id;
  }
  return owner;
}

/// 會話欄列出的會話：同一段工作只列一次（被「恢復」取代的舊會話、同一個對話較舊的那次執行都不列，
/// 仍在執行或正打開的除外），隱藏的會話也不列。
List<Session> visibleSessions(List<Session> sessions, String? activeId) {
  final owner = _owners(sessions, activeId);
  return [
    for (final session in sessions)
      if (!owner.containsKey(session.id) && (session.hiddenAt ?? 0) == 0) session,
  ];
}

/// 「已隐藏」清單：隱藏的會話，同一段工作只列最新的那次；最近隱藏的在前。
List<Session> hiddenSessions(List<Session> sessions) {
  final owner = _owners(sessions, null);
  return [
    for (final session in sessions)
      if ((session.hiddenAt ?? 0) != 0 && !owner.containsKey(session.id)) session,
  ]..sortStable((a, b) => (b.hiddenAt ?? 0) - (a.hiddenAt ?? 0));
}

/// 刪除時要一起刪的紀錄：這些會話，加上它們代表的舊紀錄（被「恢復」接續的舊會話、同一段對話
/// 較舊的執行）。只刪新的那次，舊的會在清單裡重新冒出來。自己就是一列的會話（仍在執行、正打開）不算在內。
List<String> withLineage(List<Session> sessions, String? activeId, Iterable<String> ids) {
  final owner = _owners(sessions, activeId);
  final wanted = ids.toSet();
  final result = {...wanted};
  for (final session in sessions) {
    final visited = {session.id};
    var current = owner[session.id];
    while (current != null && !visited.contains(current)) {
      if (wanted.contains(current)) {
        result.add(session.id);
        break;
      }
      visited.add(current);
      current = owner[current];
    }
  }
  return [...result];
}

/// 接替這個會話的最新一次執行（重新連接、換配置、恢復之後的新會話）：沒有被接替就是它自己；
/// 清單裡沒有這個會話時是 null。
Session? latestOf(List<Session> sessions, String id) {
  final successor = <String, Session>{};
  for (final session in sessions) {
    final replaces = session.replaces;
    if (replaces == null || replaces.isEmpty) continue;
    final current = successor[replaces];
    if (current == null || session.createdAt > current.createdAt) successor[replaces] = session;
  }
  var current = sessions.where((session) => session.id == id).firstOrNull;
  final seen = <String>{};
  while (current != null && !seen.contains(current.id)) {
    seen.add(current.id);
    final next = successor[current.id];
    if (next == null) break;
    current = next;
  }
  return current;
}

/// 這次後端重啟停掉的會話（`interruptedAt` 跟後端這次啟動的時間一樣）：還列在會話欄裡（沒隱藏、
/// 還沒被恢復取代）、接得回原來對話的 CLI（Claude Code、Codex；終端重開也只是新的殼層，不算）。
/// 會話欄頂上提示一鍵恢復。舊的後端沒有啟動時間時是空的。
List<Session> interruptedByRestart(
  List<Session> sessions,
  String? activeId,
  int? bootedAt,
  bool Function(String agent) resumable,
) {
  if (bootedAt == null || bootedAt == 0) return [];
  return [
    for (final session in visibleSessions(sessions, activeId))
      if (session.status == 'interrupted' && session.interruptedAt == bootedAt && resumable(session.agent)) session,
  ];
}

/// Shift 點選：從上次點的那一列到這一列（依畫面上的順序）；找不到起點時只有這一列。
List<String> rangeBetween(List<String> order, String? from, String to) {
  final end = order.indexOf(to);
  final start = from == null ? -1 : order.indexOf(from);
  if (end == -1 || start == -1) return [to];
  return order.sublist(min(start, end), max(start, end) + 1);
}

/// 一次處理多個會話的動作（後端 `POST /sessions/batch`，送 `name`）；restore 是接著原來的對話重新開。
enum BatchAction { hide, unhide, pin, unpin, delete, terminate, restore }

class BatchResult {
  const BatchResult({required this.done, required this.failed});

  /// 後端的回應（`{done: [id…], failed: [{id, error}…]}`）。
  factory BatchResult.fromJson(Map<String, dynamic> json) => BatchResult(
    done: [
      for (final id in json['done'] as List? ?? const [])
        if (id is String) id,
    ],
    failed: [
      for (final item in json['failed'] as List? ?? const [])
        if (item is Map) (id: '${item['id']}', error: item['error'] is String ? item['error'] as String : ''),
    ],
  );

  final List<String> done;
  final List<({String id, String error})> failed;
}

/// 一次處理多個會話：會話欄合併了本機與連上的其他伺服器，各台的會話各自送到那台，結果合在一起。只有一台時照舊
/// （失敗就丟出錯誤）；好幾台時某一台整個失敗，那台的每個都算沒做成、寫那台的錯誤。
Future<BatchResult> batchByServer(
  List<String> ids,
  String? Function(String id) serverOf,
  Future<BatchResult> Function(String? server, List<String> ids) send,
) async {
  final groups = <String?, List<String>>{};
  for (final id in ids) {
    final server = serverOf(id);
    groups[server] = [...?groups[server], id];
  }
  if (groups.length <= 1) return send(groups.keys.firstOrNull, ids);
  Future<BatchResult> attempt(String? server, List<String> list) async {
    try {
      return await send(server, list);
    } catch (error) {
      // 錯誤的說明（ApiError 的 toString 就是它的訊息）；空的寫「请求失败」。
      final reason = '$error';
      return BatchResult(
        done: const [],
        failed: [for (final id in list) (id: id, error: reason.isNotEmpty ? reason : '请求失败')],
      );
    }
  }

  final results = await Future.wait([for (final MapEntry(:key, :value) in groups.entries) attempt(key, value)]);
  return BatchResult(
    done: [for (final result in results) ...result.done],
    failed: [for (final result in results) ...result.failed],
  );
}

const _verbs = {
  BatchAction.hide: '隐藏',
  BatchAction.unhide: '取消隐藏',
  BatchAction.pin: '置顶',
  BatchAction.unpin: '取消置顶',
  BatchAction.delete: '删除',
  BatchAction.terminate: '结束',
  BatchAction.restore: '恢复',
};

/// 部分失敗時的說明，例如「2 个没有删除：会话不存在」；全部成功時是空字串。
String failureText(BatchAction action, BatchResult result) {
  if (result.failed.isEmpty) return '';
  final reasons = <String>{
    for (final failure in result.failed)
      if (failure.error.isNotEmpty) failure.error,
  }.toList();
  final reason = reasons.isNotEmpty ? '：${reasons.take(2).join('；')}' : '';
  return '${result.failed.length} 个没有${_verbs[action]!}$reason';
}

/// 會終止進程或刪掉紀錄的動作先確認一次：說清楚會結束幾個進程、刪掉幾個會話。`action` 是確認按鈕上的字。
typedef BatchConfirm = ({String text, String action});

const _afterHide = '可以在「已隐藏」里找回，也能从历史对话接着做。';
const _keepsCli = 'CLI 自己的对话记录不受影响，之后仍可从历史对话恢复。';

/// 選了 `count` 個會話（其中 `running` 個正在執行）要做 `action` 時的確認；不必確認（置頂、
/// 隱藏已結束的會話、取消隱藏）時是 null。
BatchConfirm? batchConfirm(BatchAction action, int count, int running) {
  if (action == BatchAction.hide && running > 0) {
    return (
      text: count == running
          ? '隐藏 $count 个会话？会先结束它们的 CLI 进程；$_afterHide'
          : '隐藏 $count 个会话？其中 $running 个正在运行，会先结束 CLI 进程；$_afterHide',
      action: '结束并隐藏',
    );
  }
  if (action == BatchAction.terminate && running > 0) {
    return (text: '结束 $running 个正在运行的 CLI 进程？进程会立即终止，保留的输出仍可查看。', action: '结束进程');
  }
  if (action == BatchAction.delete) {
    return (
      text: '删除 $count 个会话？${running > 0 ? '其中 $running 个正在运行，会先结束 CLI 进程；' : ''}只移除 Tap-Code 的记录与输出回放，$_keepsCli',
      action: running > 0 ? '结束并删除' : '删除',
    );
  }
  return null;
}

final _resumeArgs = RegExp(r'^(-r|-c|--resume|--continue|resume|fork)$');

/// 新建之後一句話都還沒說的 Claude Code／Codex 會話：沒有對話主題（第一句話）、沒有自訂名稱、
/// 不是恢復或接續舊對話、沒有排隊的訊息、CLI 沒在忙，也不在自己的 worktree 裡（刪掉會話會留下
/// 沒人管的 worktree）。離開它時就不留在清單裡。
bool blankSession(Session session) {
  if (!hasTranscript(session.agent)) return false;
  if ((session.topic ?? '').isNotEmpty ||
      (session.name ?? '').isNotEmpty ||
      (session.replaces ?? '').isNotEmpty ||
      (session.pinnedAt ?? 0) != 0 ||
      session.worktree != null) {
    return false;
  }
  if (session.queue.isNotEmpty) return false;
  final cli = session.cli;
  if (cli != null && cli.state != 'idle') return false;
  return !session.args.any((arg) => _resumeArgs.hasMatch(arg) || (cliOf(session.agent)?.isResumeArg(arg) ?? false));
}

/// 一個項目在會話欄裡有的會話：一共幾個（含已隱藏的）、其中隱藏的與還在跑的各幾個。
typedef ProjectSummary = ({int total, int hidden, int running});

/// 移除項目前要說的：照會話欄與「已隐藏」裡看得到的算（被恢復取代的舊紀錄不算，但會一起刪）。
ProjectSummary projectSummary(List<Session> sessions, String? activeId, String projectId) {
  final shown = [
    for (final item in visibleSessions(sessions, activeId))
      if (item.projectId == projectId) item,
  ];
  final hidden = [
    for (final item in hiddenSessions(sessions))
      if (item.projectId == projectId) item,
  ];
  return (
    total: shown.length + hidden.length,
    hidden: hidden.length,
    running: shown.where((item) => item.status == 'running').length,
  );
}

/// 移除項目的確認說明：會刪掉什麼、不動什麼。
String removeProjectText(String name, ProjectSummary summary) {
  const keep = '硬盘上的文件（包括 worktree）和 CLI 自己的对话记录都不动';
  if (summary.total == 0) return '移除项目「$name」？$keep，之后还能重新添加。';
  final hidden = summary.hidden != 0 ? '（含已隐藏的 ${summary.hidden} 个）' : '';
  final running = summary.running != 0 ? '，其中 ${summary.running} 个正在运行，会先结束' : '';
  return '移除项目「$name」？它的 ${summary.total} 个会话$hidden会从 Tap-Code 删除$running。$keep，之后还能重新添加项目、从历史对话接着做。';
}
