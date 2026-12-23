// 會話欄的「选择多个」：點一下切換、Shift 點選一段、整個資料夾、全選；動作列有哪些按鈕、各處理哪些會話；處理完還
// 選著哪些；動作列上面那一行寫什麼。對應 web/src/Sidebar.tsx 的 toggle、selectGroup、selectAll、barItems、batchDone
// 與 web/src/SelectionBar.tsx 的 PROGRESS（網頁端寫在元件裡，這裡抽成純函式）。
import '../api/models.dart';
import 'session_list.dart';

/// 勾選框的樣子：沒選、全選、選了一些（資料夾、「已结束 N 个」那一列）。
enum Check { off, on, mixed }

/// 一群會話的勾選框：都沒選、都選了、選了一些。
Check checkOf(Set<String> selected, Iterable<String> ids) {
  final list = ids.toList();
  final picked = list.where(selected.contains).length;
  if (picked == 0) return Check.off;
  return picked == list.length ? Check.on : Check.mixed;
}

/// 點一下切換這一列；Shift 點選（`range`）把上次點的那一列（`anchor`）到這一列都改成這一列的新狀態（照畫面上的
/// 順序 `order`）。
Set<String> toggleRow(
  Set<String> selected,
  String id, {
  List<String> order = const [],
  String? anchor,
  bool range = false,
}) {
  final on = !selected.contains(id);
  final ids = range ? rangeBetween(order, anchor, id) : [id];
  return on ? {...selected, ...ids} : ({...selected}..removeAll(ids));
}

/// 整個資料夾（或「已结束」的那幾個）：都選了就全部取消，不然全部選上。
Set<String> toggleGroup(Set<String> selected, Iterable<String> ids) {
  final list = ids.toList();
  final all = list.every(selected.contains);
  return all ? ({...selected}..removeAll(list)) : {...selected, ...list};
}

/// 能選的都選了（「全选」換成「全不选」）。
bool everythingOf(Set<String> selected, List<String> selectable) =>
    selectable.isNotEmpty && selectable.every(selected.contains);

/// 「全选」「全不选」。
Set<String> toggleAll(Set<String> selected, List<String> selectable) =>
    everythingOf(selected, selectable) ? <String>{} : selectable.toSet();

/// 動作列上的一顆按鈕（web/src/SelectionBar.tsx 的 BarItem；圖示照動作，見 pages/selection_bar.dart）。
class BarItem {
  const BarItem({
    required this.action,
    required this.label,
    this.title,
    this.pressed = false,
    this.danger = false,
    required this.ids,
    this.confirm,
  });

  final BatchAction action;
  final String label;

  /// 完整的說明（例如「取消置顶」）：滑過時、無障礙念的。
  final String? title;

  /// 已經是這個狀態（例如選的都已置頂）：按鈕顯示成按下，再按一次就取消。
  final bool pressed;

  /// 會終止進程或刪除紀錄：排在最後、跟其他動作隔開（不標紅），點了先確認。
  final bool danger;

  /// 實際要處理的會話（刪除時含舊紀錄、結束時只有執行中的）。
  final List<String> ids;

  /// 先確認一次的說明；不必確認時是 null。
  final BatchConfirm? confirm;
}

/// 動作列：置頂（選的都已置頂時是「取消置顶」）、恢復（選了已結束的才有）、隱藏、結束（選了執行中的才有）、刪除。
/// 選了執行中的：隱藏會先結束進程，跟結束、刪除一起排在最後，點了先確認。`selecting` 是 false 時刪除不處理任何會話。
List<BarItem> barItems(
  List<Session> chosen, {
  required List<Session> sessions,
  required String? activeId,
  bool selecting = true,
  Set<String>? unavailableSessionIds,
}) {
  final chosenIds = [for (final session in chosen) session.id];
  final running = [
    for (final session in chosen)
      if (session.status == 'running') session,
  ];
  bool pinned(Session session) => (session.pinnedAt ?? 0) != 0;
  final allPinned = chosen.isNotEmpty && chosen.every(pinned);
  final restorable = [
    for (final session in chosen)
      if (session.status != 'running' && !(unavailableSessionIds?.contains(session.id) ?? false)) session.id,
  ];
  return [
    BarItem(
      action: allPinned ? BatchAction.unpin : BatchAction.pin,
      label: '置顶',
      title: allPinned ? '取消置顶' : '置顶',
      pressed: allPinned,
      ids: allPinned
          ? chosenIds
          : [
              for (final session in chosen)
                if (!pinned(session)) session.id,
            ],
    ),
    // 選了已結束的（後端重啟停掉的、自己結束的）：一起接著原來的對話重新開。
    if (restorable.isNotEmpty)
      BarItem(action: BatchAction.restore, label: '恢复', title: '接着原来的对话重新开（${restorable.length} 个）', ids: restorable),
    BarItem(
      action: BatchAction.hide,
      label: '隐藏',
      danger: running.isNotEmpty,
      ids: chosenIds,
      confirm: batchConfirm(BatchAction.hide, chosen.length, running.length),
    ),
    if (running.isNotEmpty)
      BarItem(
        action: BatchAction.terminate,
        label: '结束',
        danger: true,
        ids: [for (final session in running) session.id],
        confirm: batchConfirm(BatchAction.terminate, chosen.length, running.length),
      ),
    BarItem(
      action: BatchAction.delete,
      label: '删除',
      danger: true,
      ids: selecting ? withLineage(sessions, activeId, chosenIds) : const [],
      confirm: batchConfirm(BatchAction.delete, chosen.length, running.length),
    ),
  ];
}

/// 動作列上的順序：會結束進程或刪除的排在最後；`apart` 是危險動作的第一個（前面隔開）。
List<({BarItem item, bool apart})> barOrder(List<BarItem> items) {
  final list = [...items.where((item) => !item.danger), ...items.where((item) => item.danger)];
  return [
    for (final (index, item) in list.indexed) (item: item, apart: item.danger && index > 0 && !list[index - 1].danger),
  ];
}

/// 處理完之後還選著哪些：全部做成了是 null（離開選擇）；部分失敗時只留下沒做成的那幾個。
Set<String>? afterBatch(List<String> chosenIds, BatchResult result) {
  if (result.failed.isEmpty) return null;
  final failed = {for (final failure in result.failed) failure.id};
  return {
    for (final id in chosenIds)
      if (failed.contains(id)) id,
  };
}

/// 處理中的說明用的動詞：「正在删除 5 个…」。
const _progress = {
  BatchAction.hide: '隐藏',
  BatchAction.unhide: '取消隐藏',
  BatchAction.pin: '置顶',
  BatchAction.unpin: '取消置顶',
  BatchAction.delete: '删除',
  BatchAction.terminate: '结束',
  BatchAction.restore: '恢复',
};

/// 動作列上面那一行：處理中寫「正在删除 3 个…」，選了寫「已选 3 个」，還沒選寫「选择会话」。
String selectionTitle(int count, [BatchAction? busy]) {
  if (busy != null) return '正在${_progress[busy]!} $count 个…';
  return count > 0 ? '已选 $count 个' : '选择会话';
}

/// 隱藏之後底部浮出的那一句（Sidebar.tsx 的 offerUndo）：只隱藏了一個寫它的名稱，好幾個寫數量；一個都沒做成是 null。
String? hiddenText(List<String> done, List<Session> list, String Function(Session session) title) {
  if (done.isEmpty) return null;
  final one = done.length == 1 ? list.where((session) => session.id == done.first).firstOrNull : null;
  return one != null ? '已隐藏「${title(one)}」' : '已隐藏 ${done.length} 个会话';
}
