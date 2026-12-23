// 會話佇列裡誰送的：將自動送出的團隊通知與使用者訊息分開顯示，且使用者訊息優先送出，避免兩者混在一起造成誤解。
// 「排队」只列、只算使用者自己打的；自動送的團隊通知與派工另寫「团队通知待送达 N 条」
// 「团队任务待送达 N 条」。
// 後端（`capabilities.queueSource`）每一項寫 `source`（`team` 是自動送的）與 `teamKind`（`notice`、`task`）；舊的後端
// 只在團隊通知上帶 `teamNotice`，派工分不出來，照舊算成使用者的（不猜）。
import '../api/models.dart' show QueuedMessage;

/// 使用者自己打的（含分不出來源的）。
List<QueuedMessage> userQueue(List<QueuedMessage> queue) => [
  for (final item in queue)
    if (!item.automatic) item,
];

/// Tap-Code 自動送的（團隊通知、看守通知、派工）。
List<QueuedMessage> teamQueue(List<QueuedMessage> queue) => [
  for (final item in queue)
    if (item.automatic) item,
];

/// 一則自動訊息叫什麼：「团队通知」「团队任务」；後端沒寫種類時是「团队消息」。
String teamNoun(QueuedMessage item) => switch (item.autoKind) {
  'notice' => '团队通知',
  'task' => '团队任务',
  _ => '团队消息',
};

/// 自動訊息的條數照種類寫：「团队通知 2 条」，有兩種以上時用頓號接（「团队通知 2 条、团队任务 1 条」）。
String teamCounts(Iterable<QueuedMessage> items) {
  final counts = <String, int>{};
  for (final item in items) {
    counts.update(teamNoun(item), (count) => count + 1, ifAbsent: () => 1);
  }
  return [for (final MapEntry(:key, :value) in counts.entries) '$key $value 条'].join('、');
}

/// 輸入卡上方那一條的字：「团队通知待送达 2 条」；兩種以上時「团队通知 2 条、团队任务 1 条待送达」。
String teamPendingText(List<QueuedMessage> items) {
  final nouns = {for (final item in items) teamNoun(item)};
  if (nouns.length == 1) return '${nouns.single}待送达 ${items.length} 条';
  return '${teamCounts(items)}待送达';
}

/// 後端寫了來源（`capabilities.queueSource`）：照新的送出規則（使用者的先送）。舊的後端照佇列的順序，只送最前面的一則。
bool sourcedQueue(List<QueuedMessage> queue) => queue.any((item) => item.source != null);

/// 擋住全部的失敗（後端 `team/queue-source` 的 `hard_failure`）：使用者的訊息、可能已寫進一部分的、同一組已有一段寫進 CLI
/// 的（前一段可能正在等後文，不能讓別的訊息插在中間）。其餘失敗的自動訊息只擋排在它後面的自動訊息。
bool hardFailure(QueuedMessage item) =>
    item.state == 'failed' && (!item.automatic || item.partial || item.groupStarted);

/// 發送失敗的 [failed] 處理之前，哪些還沒失敗的跟著停著：
/// - 新的後端：使用者的訊息先送；擋住全部的失敗見 [hardFailure]，其餘只擋排在它後面的自動訊息。
/// - 舊的後端：只送最前面的一則，排在它後面的全部停著。
List<QueuedMessage> blockedBy(List<QueuedMessage> queue, QueuedMessage failed) {
  final index = queue.indexWhere((item) => item.id == failed.id);
  if (index < 0) return const [];
  bool waiting(QueuedMessage item) => item.id != failed.id && item.state != 'failed';
  if (!sourcedQueue(queue)) return [...queue.skip(index + 1).where(waiting)];
  if (hardFailure(failed)) return [...queue.where(waiting)];
  return [...queue.skip(index + 1).where((item) => item.automatic && waiting(item))];
}

/// 擋住使用者訊息的自動訊息（發送失敗）：新的後端是擋住全部的那一則（[hardFailure]）；舊的後端是排在最前面的那一則。
/// 沒有時是 null。
QueuedMessage? teamBlocker(List<QueuedMessage> queue) {
  if (sourcedQueue(queue)) {
    return queue.where((item) => item.automatic && hardFailure(item)).firstOrNull;
  }
  final first = queue.firstOrNull;
  return first != null && first.automatic && first.state == 'failed' ? first : null;
}

/// 自動訊息發送失敗時，說明它擋住了哪些：「处理之前，排队的 2 条消息与后面的团队通知 1 条暂不发送」；沒有擋住的是 null。
String? blockedText(List<QueuedMessage> queue, QueuedMessage failed) {
  final blocked = blockedBy(queue, failed);
  final users = userQueue(blocked).length;
  final team = teamQueue(blocked);
  final parts = [if (users > 0) '排队的 $users 条消息', if (team.isNotEmpty) '后面的${teamCounts(team)}'];
  return parts.isEmpty ? null : '处理之前，${parts.join('与')}暂不发送';
}
