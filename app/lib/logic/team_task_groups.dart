// 團隊右側欄「任务」分頁的分組與搜尋（pages/team/team_inspector.dart 的 `_buildTasks`）：任務多了（一個團隊五百多項）
// 不再全部攤成一張清單，平常只看到要處理與進行中的十幾列。
//
// 由上而下：
// - 需要处理：等你批准、已暫停、有看守異常（停止未回報、無進展等）的任務，照緊急程度排。
// - 进行中：執行中、已送達、排隊中、在等資源的任務。
// - 本批已完成：還沒合入的批次（開發中、整合中）裡已完成的任務，一批一組，預設收起。
// - 历史批次：已合入或已取消且含有已完成任務的批次，一批一列，點開才列出它的已完成任務；沒有歸批的已完成任務放在最後一列「未归批」。
// - 已取消。
// 搜尋時跨所有分組比對編號與標題，結果平鋪。舊的執行內核沒有 `batchId` 時，已完成的任務一律算「未归批」。
// 批次的標題、狀態與合入提交取自團隊詳情保存的完整批次清單（推送摘要只帶開發中、整合中的批次，不覆蓋已知歷史批次）；未知的批次編號只寫編號與已完成任務數。
import 'dart:math' as math;

import 'team.dart';

/// 一批（或「未归批」）的已完成任務。
class TeamTaskBatchGroup {
  const TeamTaskBatchGroup({required this.batch, required this.done, required this.total});

  /// 批次；null 是「未归批」。
  final TeamBatch? batch;

  /// 這一批已完成的任務（從新到舊）。
  final List<TeamTask> done;

  /// 這一批的任務計數（未合入批次為不含已取消的總數；歷史批次與未歸批為列出的已完成數）。
  final int total;

  /// 展開與收起的識別（`batch:<編號>`，未歸批是 `batch:`）。
  String get key => 'batch:${batch?.id ?? ''}';
}

class TeamTaskGroups {
  const TeamTaskGroups({
    required this.attention,
    required this.active,
    required this.current,
    required this.history,
    required this.cancelled,
  });

  final List<TeamTask> attention;
  final List<TeamTask> active;

  /// 還沒合入的批次（每一批一組；有任務就列，還沒有已完成的任務時 `done` 是空的）。
  final List<TeamTaskBatchGroup> current;

  /// 已合入或已取消的批次（新的在前），最後一列是「未归批」（有才列）。
  final List<TeamTaskBatchGroup> history;
  final List<TeamTask> cancelled;

  /// 沒有任何任務（搜尋時不分組，用這一份）。
  const TeamTaskGroups.empty()
    : attention = const [],
      active = const [],
      current = const [],
      history = const [],
      cancelled = const [];

  bool get isEmpty => attention.isEmpty && active.isEmpty && current.isEmpty && history.isEmpty && cancelled.isEmpty;
}

/// 緊急程度：嚴重的看守異常、等你批准、其他看守異常、已暫停；數字小的在前。不需要處理時是 null。
int? _urgency(TeamTask task, {required bool watchdog}) {
  if (task.status == 'done' || task.status == 'cancelled') return null;
  final attention = watchdog ? task.attention : null;
  if (attention != null && attention.isCritical) return 0;
  if (task.status == 'waiting_approval') return 1;
  if (attention != null) return 2;
  if (task.status == 'blocked') return 3;
  return null;
}

/// 把任務分組。[watchdog] 是這台執行內核有沒有看守異常（沒有時不照 attention 分）。
TeamTaskGroups groupTeamTasks(List<TeamTask> tasks, List<TeamBatch> batches, {bool watchdog = true}) {
  final ordered = teamTasksNewestFirst(tasks);
  final batchById = {for (final batch in batches) batch.id: batch};
  final attention = <(int, TeamTask)>[];
  final active = <TeamTask>[];
  final cancelled = <TeamTask>[];
  final doneByBatch = <String, List<TeamTask>>{};
  final unbatched = <TeamTask>[];
  final totals = <String, int>{};
  // 已完成任務最後一次更新的時刻（未知批次沒有結束時間時，照此排先後）。
  final latest = <String, int>{};
  for (final task in ordered) {
    final batchId = task.batchId;
    if (batchId != null && batchId.isNotEmpty && task.status != 'cancelled') {
      totals[batchId] = (totals[batchId] ?? 0) + 1;
    }
    if (task.status == 'cancelled') {
      cancelled.add(task);
      continue;
    }
    final urgency = _urgency(task, watchdog: watchdog);
    if (urgency != null) {
      attention.add((urgency, task));
    } else if (task.status == 'done') {
      if (batchId == null || batchId.isEmpty) {
        unbatched.add(task);
      } else {
        (doneByBatch[batchId] ??= []).add(task);
        latest[batchId] = math.max(latest[batchId] ?? 0, task.finishedAt ?? task.updatedAt);
      }
    } else {
      active.add(task);
    }
  }
  // 同樣緊急的照原本的順序（從新到舊）：`List.sort` 不保證穩定，原本的位置當第二鍵。
  final indexed = [for (final (index, (urgency, task)) in attention.indexed) (urgency, index, task)];
  indexed.sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
  final sortedAttention = [for (final (urgency, _, task) in indexed) (urgency, task)];
  final current = <TeamTaskBatchGroup>[];
  final history = <(int, TeamTaskBatchGroup)>[];
  for (final batch in batches) {
    final done = doneByBatch[batch.id];
    final total = totals[batch.id] ?? 0;
    if (batch.open) {
      // 還沒有已完成任務的開著批次也列一行（「本批 B8 已完成 0/5」），看得到這一批的進度。
      if (done != null || total > 0) {
        current.add(TeamTaskBatchGroup(batch: batch, done: done ?? const [], total: total));
      }
    } else if (done != null && done.isNotEmpty) {
      // 歷史批次只列已完成的任務（該批尚未完成的任務已在上方「需要处理」或「进行中」），計數與展開列數一致，無已完成任務時不列空組。
      history.add((batch.endedAt ?? batch.updatedAt, TeamTaskBatchGroup(batch: batch, done: done, total: done.length)));
    }
  }
  // 尚未讀到詳情或舊資料中不在批次清單裡的批次編號：含有已完成任務時照編號自成一列（只寫編號與已完成任務數）。
  for (final MapEntry(key: id, value: done) in doneByBatch.entries) {
    if (batchById.containsKey(id) || done.isEmpty) continue;
    final unknown = TeamBatch(id: id, title: '', status: 'closed');
    history.add((latest[id] ?? 0, TeamTaskBatchGroup(batch: unknown, done: done, total: done.length)));
  }
  current.sort((a, b) => _batchTime(b.batch!).compareTo(_batchTime(a.batch!)));
  history.sort((a, b) => b.$1.compareTo(a.$1));
  return TeamTaskGroups(
    attention: [for (final (_, task) in sortedAttention) task],
    active: active,
    current: current,
    history: [
      for (final (_, group) in history) group,
      if (unbatched.isNotEmpty) TeamTaskBatchGroup(batch: null, done: unbatched, total: unbatched.length),
    ],
    cancelled: cancelled,
  );
}

int _batchTime(TeamBatch batch) => batch.endedAt ?? batch.updatedAt;

/// 搜尋：編號、標題、所屬批次或負責成員含有 [query]（不分大小寫、去掉前後空白），跨所有分組，從新到舊。空的時候傳回 null（回到分組）。
List<TeamTask>? searchTeamTasks(
  List<TeamTask> tasks,
  String query, {
  String? Function(String sessionId)? memberNameOf,
  String? Function(String batchId)? batchTitleOf,
}) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) return null;
  return teamTasksNewestFirst(
    tasks.where((task) {
      if (task.code.toLowerCase().contains(needle) || task.title.toLowerCase().contains(needle)) return true;
      final bid = task.batchId;
      if (bid != null && bid.isNotEmpty) {
        if (bid.toLowerCase().contains(needle)) return true;
        final bTitle = batchTitleOf?.call(bid);
        if (bTitle != null && bTitle.toLowerCase().contains(needle)) return true;
      }
      final sid = task.assigneeSessionId;
      if (sid != null && sid.isNotEmpty) {
        final name = memberNameOf?.call(sid);
        if (name != null && name.toLowerCase().contains(needle)) return true;
      }
      return false;
    }),
  );
}

/// 任務列上的狀態：待開始的再分成等待資源、啟動失敗、已送達、排隊中。`waitReason` 是後端寫的整段原因
/// （`server/src/teams/admission.rs` 的「等待资源：…」或「启动失败：…」），照開頭分辨。
String teamTaskRowStatus(TeamTask task) => switch (task.status) {
  'pending' when task.waitReason?.startsWith('等待资源：') ?? false => '等待资源',
  'pending' when task.waitReason?.startsWith('启动失败：') ?? false => '启动失败',
  'pending' when task.deliveredAt != null => '已送达',
  'pending' => '排队中',
  'running' => '执行中',
  _ => taskStatusLabel(task.status),
};

/// 「本批 B7 已完成 6/12」。
String currentBatchTitle(TeamTaskBatchGroup group) =>
    '本批 ${group.batch?.id ?? ''} 已完成 ${group.done.length}/${group.total}';

/// 歷史批次那一列：「B3 · 登录改版 · 已合入 a1b2c3d · 12 项」；未歸批寫「未归批 · 40 项」（計數為展開列出的已完成任務數）。
String historyBatchTitle(TeamTaskBatchGroup group) {
  final batch = group.batch;
  final count = group.done.length;
  if (batch == null) return '未归批 · $count 项';
  final state = switch (batch.status) {
    'merged' =>
      batch.mergedCommit == null || batch.mergedCommit!.isEmpty
          ? '已合入'
          : '已合入 ${batch.mergedCommit!.length > 7 ? batch.mergedCommit!.substring(0, 7) : batch.mergedCommit}',
    'cancelled' => '已取消',
    _ => null,
  };
  return [batch.id, if (batch.title.isNotEmpty) batch.title, ?state, '$count 项'].join(' · ');
}
