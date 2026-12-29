// 已結束任務的一份清單（右側欄「任务」的历史任务、已取消、某一批的已完成、搜尋結果）：由新到舊一頁一頁讀，捲到底才讀下一頁。
import 'package:flutter/foundation.dart';

import '../logic/team.dart';

/// 讀一頁：[before] 是上一頁給的位置（第一頁是 null），[limit] 是筆數（null 時照後端的預設）。
typedef TeamTaskPageReader = Future<TeamTaskPage> Function({String? before, int? limit});

/// 重讀已讀過的範圍時一次讀的筆數（後端的上限，server/src/teams/detail.rs 的 `TASK_PAGE_MAX`）。
const _refreshPage = 100;

class TeamTaskPages extends ChangeNotifier {
  TeamTaskPages(this._read, {this.stamp});

  final TeamTaskPageReader _read;

  /// 這一份讀的時候頁面上的數量與批次；跟現在的不同就是有任務剛結束或重新打開，使用的一方要 [refresh]。
  Object? stamp;

  /// 讀到的任務（由新到舊）。
  List<TeamTask> tasks = const [];

  /// 符合條件的總數；還沒讀到第一頁時是 null。
  int? total;
  bool loading = false;

  /// 上一次讀取失敗的原因；再讀一次成功後清掉。
  String? error;

  String? _next;
  Future<void> Function()? _failed;
  var _again = false;
  var _disposed = false;

  /// 還有沒讀到的。
  bool get hasMore => total == null || _next != null;

  /// 讀下一頁（還沒讀過時是第一頁）。讀取中、已到底時不做事。
  Future<void> loadMore() async {
    if (loading || _disposed || !hasMore) return;
    await _load(loadMore, () async {
      final page = await _read(before: _next);
      _apply([...tasks, ...page.tasks], page);
    });
  }

  /// 重讀已讀過的範圍，讀完一次換上：剛結束的任務照建立時間排，不一定在第一頁，只重讀第一頁會漏。
  Future<void> refresh() async {
    if (_disposed) return;
    if (loading) {
      _again = true;
      return;
    }
    if (total == null) return loadMore();
    await _load(refresh, () async {
      final wanted = tasks.length;
      final got = <TeamTask>[];
      String? before;
      while (true) {
        final page = await _read(before: before, limit: _refreshPage);
        got.addAll(page.tasks);
        before = page.next;
        if (_disposed || before == null || got.length >= wanted) return _apply(got, page);
      }
    });
  }

  /// 讀取失敗後再試同一個動作。
  Future<void> retry() async => (_failed ?? loadMore)();

  void _apply(List<TeamTask> next, TeamTaskPage last) {
    final seen = <String>{};
    tasks = [
      for (final task in next)
        if (seen.add(task.id)) task,
    ];
    total = last.total;
    _next = last.next;
  }

  Future<void> _load(Future<void> Function() action, Future<void> Function() read) async {
    loading = true;
    error = null;
    _failed = null;
    _changed();
    try {
      await read();
    } catch (failure) {
      error = teamFailure(failure, '读取任务');
      _failed = action;
    }
    loading = false;
    _changed();
    if (_again && !_disposed) {
      _again = false;
      await refresh();
    }
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
