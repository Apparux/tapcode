// 團隊右側欄「任务」分頁的分組與搜尋（pages/team/team_inspector.dart 的 `_buildTasks`）：任務多了（一個團隊五百多項）
// 不再全部攤成一張清單，平常只看到要處理與進行中的十幾列。
//
// 由上而下：
// - 需要处理：等你批准、已暫停、有看守異常（停止未回報、無進展等）的任務，照緊急程度排。
// - 进行中：執行中、已送達、排隊中、在等資源的任務。
// - 本批已完成：還沒合入的批次（開發中、整合中）裡已完成的任務，一批一組，預設收起。
// - 已取消：預設收起。
// - 历史任务：其餘已完成的任務，由新到舊平鋪，預設收起；放在最後，展開後捲到底才讀下一頁。
// 已結束的任務可能有上千項，精簡詳情不帶它們：數量照後端算好的寫，內容展開時才一頁一頁讀（state/team_task_pages.dart）。
// 舊的執行內核一次給全部任務，就地分組，畫面相同。
// 搜尋時不分組：未結束的在手上比對，已結束的由後端找，結果平鋪。舊的執行內核沒有 `batchId` 時，已完成的任務一律算歷史任務。
import 'team.dart';

/// 開著的一批的已完成任務。
class TeamTaskBatchGroup {
  const TeamTaskBatchGroup({required this.batch, required this.done, required this.total, this.tasks = const []});

  final TeamBatch batch;

  /// 這一批已完成幾項、共幾項（不含已取消）。
  final int done;
  final int total;

  /// 已完成的任務（從新到舊）；手上沒有、要另外讀時是空的。
  final List<TeamTask> tasks;

  /// 展開與收起的識別（`batch:<編號>`）。
  String get key => 'batch:${batch.id}';
}

class TeamTaskGroups {
  const TeamTaskGroups({
    required this.attention,
    required this.active,
    required this.current,
    required this.historyCount,
    required this.cancelledCount,
    this.history = const [],
    this.cancelled = const [],
  });

  final List<TeamTask> attention;
  final List<TeamTask> active;

  /// 還沒合入的批次（每一批一組；有任務就列，還沒有已完成的任務時 [TeamTaskBatchGroup.done] 是 0），新的在前。
  final List<TeamTaskBatchGroup> current;

  /// 不在開著的批次裡的已完成任務（從新到舊）與已取消的任務；手上沒有、要另外讀時是空的，數量照 [historyCount]、[cancelledCount]。
  final List<TeamTask> history;
  final List<TeamTask> cancelled;
  final int historyCount;
  final int cancelledCount;

  /// 沒有任何任務（搜尋時不分組，用這一份）。
  const TeamTaskGroups.empty()
    : attention = const [],
      active = const [],
      current = const [],
      history = const [],
      cancelled = const [],
      historyCount = 0,
      cancelledCount = 0;

  bool get isEmpty =>
      attention.isEmpty && active.isEmpty && current.isEmpty && historyCount == 0 && cancelledCount == 0;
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

/// 把任務分組。[watchdog] 是這台執行內核有沒有看守異常（沒有時不照 attention 分）；[counts] 是精簡詳情帶的數量
/// （[tasks] 只有未結束的），null 時 [tasks] 就是全部，數量就地算。
TeamTaskGroups groupTeamTasks(
  List<TeamTask> tasks,
  List<TeamBatch> batches, {
  bool watchdog = true,
  TeamSlimTasks? counts,
}) {
  final openBatches = {
    for (final batch in batches)
      if (batch.open) batch.id: batch,
  };
  final attention = <(int, TeamTask)>[];
  final active = <TeamTask>[];
  final cancelled = <TeamTask>[];
  final history = <TeamTask>[];
  final doneByBatch = <String, List<TeamTask>>{};
  final totals = <String, int>{};
  for (final task in teamTasksNewestFirst(tasks)) {
    if (task.status == 'cancelled') {
      cancelled.add(task);
      continue;
    }
    final batch = openBatches[task.batchId]?.id;
    if (batch != null) totals[batch] = (totals[batch] ?? 0) + 1;
    final urgency = _urgency(task, watchdog: watchdog);
    if (urgency != null) {
      attention.add((urgency, task));
    } else if (task.status != 'done') {
      active.add(task);
    } else if (batch != null) {
      (doneByBatch[batch] ??= []).add(task);
    } else {
      history.add(task);
    }
  }
  // 同樣緊急的照原本的順序（從新到舊）：`List.sort` 不保證穩定，原本的位置當第二鍵。
  final indexed = [for (final (index, (urgency, task)) in attention.indexed) (urgency, index, task)];
  indexed.sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
  final current = <TeamTaskBatchGroup>[];
  for (final batch in openBatches.values) {
    final done = doneByBatch[batch.id] ?? const <TeamTask>[];
    final progress = counts == null ? (done: done.length, total: totals[batch.id] ?? 0) : counts.batches[batch.id];
    // 還沒有已完成任務的開著批次也列一行（「本批 B8 已完成 0/5」），看得到這一批的進度。
    if (progress == null || progress.total == 0) continue;
    current.add(TeamTaskBatchGroup(batch: batch, done: progress.done, total: progress.total, tasks: done));
  }
  current.sort((a, b) => _batchTime(b.batch).compareTo(_batchTime(a.batch)));
  // 已完成的總數扣掉列在「本批」的就是歷史任務。批次剛合入時後端的數量還沒更新，照現在開著的批次扣才不會漏算。
  final listed = current.fold(0, (sum, group) => sum + group.done);
  return TeamTaskGroups(
    attention: [for (final (_, _, task) in indexed) task],
    active: active,
    current: current,
    history: history,
    historyCount: counts == null ? history.length : (counts.done - listed).clamp(0, counts.done),
    cancelled: cancelled,
    cancelledCount: counts == null ? cancelled.length : counts.cancelled,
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
String currentBatchTitle(TeamTaskBatchGroup group) => '本批 ${group.batch.id} 已完成 ${group.done}/${group.total}';

/// 歷史任務列上寫的批次說明：「登录改版 · 已合入 a1b2c3d」；沒有標題也沒有結束狀態時是 null。
String? batchNote(TeamBatch? batch) {
  if (batch == null) return null;
  final commit = batch.mergedCommit ?? '';
  final state = switch (batch.status) {
    'merged' when commit.isEmpty => '已合入',
    'merged' => '已合入 ${commit.length > 7 ? commit.substring(0, 7) : commit}',
    'cancelled' => '已取消',
    _ => null,
  };
  final parts = [if (batch.title.isNotEmpty) batch.title, ?state];
  return parts.isEmpty ? null : parts.join(' · ');
}
