// 電腦上中間欄頂端的會話標籤（參考 codeg）：只記哪些會話開著、排在哪裡。對應 web/src/tabs.ts（TabState 與各種操作）與
// web/src/plans.ts 的 tabEntries（同一組方案開著的收成一個標籤）；標籤的寬度、拖動排序的換算照 tabbar.css 與 TabBar.tsx。
// - 打開的每個會話各自一個標籤，放在目前的標籤右邊；超過上限（8 個）時關掉最久沒看的（不含正在打開的）。
// - 關掉標籤只是不再顯示，CLI 繼續跑。`preview` 只為了跟網頁端存的格式一樣（以前的「預覽標籤」），一律是 null。
// 測試在 test/logic/tabs_test.dart（web/src/tabs.test.ts 與 plans.test.ts 的 tabEntries 案例，預期值不改）。
import 'dart:math' as math;

import '../api/models.dart' show Session;
import 'format.dart' show isSessionBusy;
import 'plans.dart' show groupLead, planGroup;
import 'seen.dart' show isUnread, needsYou;
import 'stable_sort.dart';

class TabState {
  const TabState(this.ids, [this.preview]);

  final List<String> ids;
  final String? preview;

  static const empty = TabState([]);

  /// 存在偏好裡的那一份（`{"ids": […], "preview": null}`，跟網頁端的 tap-code.tabs 一樣）；讀不懂就當成沒有。
  static TabState fromJson(Object? saved) {
    if (saved is! Map) return empty;
    final raw = saved['ids'];
    final ids = <String>[
      if (raw is List)
        for (final id in raw)
          if (id is String) id,
    ];
    final unique = <String>[];
    for (final id in ids) {
      if (!unique.contains(id)) unique.add(id);
    }
    final preview = saved['preview'];
    return TabState(unique, preview is String && unique.contains(preview) ? preview : null);
  }

  Map<String, Object?> toJson() => {'ids': ids, 'preview': preview};

  @override
  bool operator ==(Object other) {
    if (other is! TabState || other.preview != preview || other.ids.length != ids.length) return false;
    for (var at = 0; at < ids.length; at++) {
      if (other.ids[at] != ids[at]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(Object.hashAll(ids), preview);

  @override
  String toString() => 'TabState($ids, $preview)';
}

/// 最多開幾個標籤；超過時關掉最久沒看的那個（不含正在打開的）。
const tabLimit = 8;

/// 超過 8 頁籤上限時的優先驅逐分數（越大越先被收起）：
/// 已失效／已讀已結束 > 已讀空閒運行中 > 未讀或忙碌 > 待處理（盡量保護不被收起）。
int tabEvictRank(Session? session, int now) {
  if (session == null) return 4;
  if (needsYou(session)) return 0;
  if (session.status != 'running') return isUnread(session) ? 1 : 3;
  if (isUnread(session) || isSessionBusy(session, now)) return 1;
  return 2;
}

/// 打開一個會話並回報是否因超過上限而收起了舊頁籤：[evictRank] 越大越優先被收起，同級時收起最久沒看的。
({TabState state, String? evicted}) openTabResult(
  TabState state,
  String id, {
  String? after,
  List<String> recent = const [],
  int limit = tabLimit,
  int Function(String id)? evictRank,
}) {
  if (state.ids.contains(id)) {
    return (state: state.preview != null ? TabState(state.ids) : state, evicted: null);
  }
  String? preview;
  final at = after == null ? -1 : state.ids.indexOf(after);
  var ids = at >= 0 ? [...state.ids.sublist(0, at + 1), id, ...state.ids.sublist(at + 1)] : [...state.ids, id];
  String? evicted;
  // 超過上限：優先收起已讀空閒頁籤（避開待處理），同級依最久沒看的順序；正在打開的不收起。
  while (ids.length > limit) {
    double age(String item) {
      final index = recent.indexOf(item);
      return index < 0 ? double.infinity : index.toDouble();
    }

    int rank(String item) => evictRank?.call(item) ?? 0;

    final oldest = ids.where((item) => item != id).reduce((worst, item) {
      final rItem = rank(item);
      final rWorst = rank(worst);
      if (rItem != rWorst) return rItem > rWorst ? item : worst;
      return age(item) >= age(worst) ? item : worst;
    });
    evicted ??= oldest;
    ids = [
      for (final item in ids)
        if (item != oldest) item,
    ];
    if (preview == oldest) preview = null;
  }
  return (state: TabState(ids, preview), evicted: evicted);
}

/// 打開一個會話：已經開著就不動；不然放在 [after]（目前的標籤）右邊，自己一個標籤。[recent] 是最近看過的順序（新的在前），
/// 超過上限時從最舊的關起。以前存下的預覽標籤一併固定。
TabState openTab(
  TabState state,
  String id, {
  String? after,
  List<String> recent = const [],
  int limit = tabLimit,
  int Function(String id)? evictRank,
}) => openTabResult(state, id, after: after, recent: recent, limit: limit, evictRank: evictRank).state;

/// 固定預覽標籤（送出訊息、雙擊、拖動之後）。
TabState keepTab(TabState state, String id) => state.preview == id ? TabState(state.ids) : state;

/// 關掉一個標籤，並告訴呼叫端它若是正在看的，接著看哪一個（右邊優先，沒有就左邊）。
({TabState state, String? next}) closeTab(TabState state, String id) {
  final index = state.ids.indexOf(id);
  if (index < 0) return (state: state, next: null);
  final ids = [
    for (final item in state.ids)
      if (item != id) item,
  ];
  return (
    state: TabState(ids, state.preview == id ? null : state.preview),
    next: index < ids.length ? ids[index] : (index - 1 >= 0 && index - 1 < ids.length ? ids[index - 1] : null),
  );
}

/// 關掉幾個標籤（例如一組方案）：正在看的若在裡面，接著看哪一個——關掉的那幾個最右邊那個的右邊，沒有就最左邊那個的左邊。
({TabState state, String? next}) closeTabs(TabState state, List<String> ids) {
  final gone = {
    for (final id in ids)
      if (state.ids.contains(id)) id,
  };
  if (gone.isEmpty) return (state: state, next: null);
  final positions = [
    for (final (at, id) in state.ids.indexed)
      if (gone.contains(id)) at,
  ];
  final first = positions.first;
  final last = positions.last;
  final right = state.ids.skip(last + 1).where((id) => !gone.contains(id)).firstOrNull;
  final left = state.ids.take(first).toList().reversed.where((id) => !gone.contains(id)).firstOrNull;
  return (
    state: TabState([
      for (final id in state.ids)
        if (!gone.contains(id)) id,
    ], state.preview != null && gone.contains(state.preview) ? null : state.preview),
    next: right ?? left,
  );
}

/// 只留下這幾個（例如一組方案的標籤，或某個標籤和它左邊的）。
TabState keepTabs(TabState state, List<String> ids) {
  final kept = [
    for (final id in state.ids)
      if (ids.contains(id)) id,
  ];
  if (kept.length == state.ids.length) return state;
  return TabState(kept, state.preview != null && kept.contains(state.preview) ? state.preview : null);
}

/// 拖動排序：把幾個標籤（一組方案）一起移到第 [index] 個位置（照拿掉它們之後的位置算）。
TabState moveTabs(TabState state, List<String> ids, int index) {
  final moving = [
    for (final id in state.ids)
      if (ids.contains(id)) id,
  ];
  if (moving.isEmpty) return state;
  final rest = [
    for (final id in state.ids)
      if (!ids.contains(id)) id,
  ];
  rest.insertAll(math.max(0, math.min(index, rest.length)), moving);
  return TabState(rest, state.preview != null && ids.contains(state.preview) ? null : state.preview);
}

/// 只留下這一個。
TabState closeOthers(TabState state, String id) {
  if (!state.ids.contains(id)) return state;
  return TabState([id], state.preview == id ? id : null);
}

/// 關掉右邊的標籤。
TabState closeRight(TabState state, String id) {
  final index = state.ids.indexOf(id);
  if (index < 0) return state;
  final ids = state.ids.sublist(0, index + 1);
  return TabState(ids, state.preview != null && ids.contains(state.preview) ? state.preview : null);
}

/// 拖動排序：把標籤移到第 [index] 個位置（拖動過的預覽標籤會固定）。
TabState moveTab(TabState state, String id, int index) {
  final from = state.ids.indexOf(id);
  if (from < 0) return state;
  final ids = [
    for (final item in state.ids)
      if (item != id) item,
  ];
  ids.insert(math.max(0, math.min(index, ids.length)), id);
  return TabState(ids, state.preview == id ? null : state.preview);
}

/// 恢復對話時新的執行取代舊的：標籤原地換成新的，並固定。
TabState replaceTab(TabState state, String old, String id) {
  if (!state.ids.contains(old)) return state;
  final ids = [
    for (final item in state.ids)
      if (item != id) item == old ? id : item,
  ];
  return TabState(ids, state.preview == old || state.preview == id ? null : state.preview);
}

/// 刪掉或隱藏的會話不再有標籤；[keep] 回傳 false 的移除。沒變時回傳原物件。
TabState pruneTabs(TabState state, bool Function(String id) keep) {
  final ids = state.ids.where(keep).toList();
  if (ids.length == state.ids.length) return state;
  return TabState(ids, state.preview != null && ids.contains(state.preview) ? state.preview : null);
}

/// 標籤列上的一項：一個會話，或同一組方案（開著的收成一個標籤）。[members] 是這一組開著標籤的會話，[plans] 是這一組
/// 看得到的全部方案（標籤上的 A、B、C，沒開的點了才打開）；一般的會話沒有 [plans]。[lead] 是這一組統籌的會話（標籤上
/// A、B、C 前面的「统」）。
class TabEntry {
  TabEntry({required this.key, required this.members, this.plans, this.lead});

  final String key;
  final List<Session> members;
  final List<Session>? plans;
  final Session? lead;
}

int _byPlan(Session a, Session b) {
  final order = (a.compare?.plan ?? '').compareTo(b.compare?.plan ?? '');
  return order != 0 ? order : a.createdAt - b.createdAt;
}

/// 開著的會話（照標籤的順序）收成標籤列的各項：同一組方案（看得到的方案加統籌至少兩個）收成一項，放在組裡第一個打開的
/// 位置；組裡的順序是統籌在前，再來 A、B、C。
List<TabEntry> tabEntries(List<Session> open, List<Session> all, String? activeId) {
  final groups = <String, List<Session>>{};
  final known = <String, ({List<Session> plans, Session? lead})>{};
  final entries = <TabEntry>[];
  for (final session in open) {
    final id = session.compare?.id;
    var group = id == null ? null : known[id];
    if (id != null && group == null) {
      group = (plans: planGroup(all, id, activeId), lead: groupLead(all, id, activeId));
      known[id] = group;
    }
    if (id == null || group == null || group.plans.length + (group.lead != null ? 1 : 0) < 2) {
      entries.add(TabEntry(key: session.id, members: [session]));
      continue;
    }
    final members = groups[id];
    if (members != null) {
      members.add(session);
      continue;
    }
    final list = [session];
    groups[id] = list;
    entries.add(TabEntry(key: 'compare:$id', members: list, plans: group.plans, lead: group.lead));
  }
  // 組裡的順序：統籌的在前，再來 A、B、C。
  for (final entry in entries) {
    entry.members.sortStable((a, b) {
      final lead = (b.compare?.lead == true ? 1 : 0) - (a.compare?.lead == true ? 1 : 0);
      return lead != 0 ? lead : _byPlan(a, b);
    });
  }
  return entries;
}

/// 標籤的寬度（tabbar.css）：一般的 200、放不下時縮到 148；一組方案的 264、最少 160。
const tabBasis = 200.0;
const tabMin = 148.0;
const plansBasis = 264.0;
const plansMin = 160.0;

/// 照 CSS 的 flex（`flex: 0 1 auto`、各自的 min-width）分寬度：放得下時照原本的寬；放不下時照原本的寬按比例縮，縮到最小
/// 寬的那幾個停住、其餘的再分；連最小寬都放不下時都是最小寬（這一段左右捲）。[room] 是這一段的寬（不含左右的留白），
/// [gap] 是標籤之間的空隙。
List<double> tabWidths(List<({double basis, double min})> tabs, double room, double gap) {
  if (tabs.isEmpty) return const [];
  final free = room - gap * (tabs.length - 1);
  final total = tabs.fold(0.0, (sum, tab) => sum + tab.basis);
  if (total <= free) return [for (final tab in tabs) tab.basis];
  final sizes = <double?>[for (final _ in tabs) null];
  while (true) {
    final fixed = sizes.fold(0.0, (sum, size) => sum + (size ?? 0));
    final open = [
      for (final (at, size) in sizes.indexed)
        if (size == null) at,
    ];
    if (open.isEmpty) break;
    final basis = open.fold(0.0, (sum, at) => sum + tabs[at].basis);
    final left = free - fixed - basis;
    // 每個照原本的寬按比例縮（flex-shrink 1 乘上原本的寬）。
    final targets = {for (final at in open) at: tabs[at].basis + left * tabs[at].basis / basis};
    final short = [
      for (final at in open)
        if (targets[at]! < tabs[at].min) at,
    ];
    if (short.isEmpty) {
      for (final at in open) {
        sizes[at] = targets[at];
      }
      break;
    }
    for (final at in short) {
      sizes[at] = tabs[at].min;
    }
  }
  return [for (final size in sizes) size!];
}

/// 拖動中的標籤：手指（滑鼠）移了 [raw]，標籤跟著移多少（不拖出第一個與最後一個標籤的範圍），排到第幾個（中心越過哪幾個
/// 標籤的中線，就排到它們後面；右邊的到了中線就算、左邊的要越過，拖到底排到最後、拖到最前面排到第一個，照 tabs.ts 的
/// dragTarget）。[rects] 是每個標籤開始拖時的左右緣（照標籤列的座標）。對應 TabBar.tsx 的 move。
({double dx, int target}) tabDrag(List<({double left, double right})> rects, int index, double raw) {
  final own = rects[index];
  final dx = math.max(rects.first.left - own.left, math.min(rects.last.right - own.right, raw));
  final center = own.left + (own.right - own.left) / 2 + dx;
  var target = 0;
  for (final (at, rect) in rects.indexed) {
    if (at == index) continue;
    final mid = rect.left + (rect.right - rect.left) / 2;
    if (at > index ? mid <= center : mid < center) target++;
  }
  return (dx: dx, target: target);
}

/// 拖動中其他標籤讓位：被越過的往反方向挪一個標籤寬（拖的那一個寬加上它與右邊那一個的空隙）。對應 TabBar.tsx 的 offset。
double tabShift(List<({double left, double right})> rects, int index, int target, double dx, int at) {
  if (at == index) return dx;
  final width =
      (rects[index].right - rects[index].left) +
      (index + 1 < rects.length ? rects[index + 1].left - rects[index].right : 0);
  if (index < target && at > index && at <= target) return -width;
  if (target < index && at >= target && at < index) return width;
  return 0;
}

/// 放開時要移到標籤清單裡的哪個位置：拖的是第幾項（一組方案算一項），換成拿掉它之後、排在它前面那幾項一共幾個會話。
int tabMoveIndex(List<TabEntry> entries, int index, int target) {
  var before = 0;
  var seen = 0;
  for (final (at, entry) in entries.indexed) {
    if (at == index) continue;
    if (seen >= target) break;
    before += entry.members.length;
    seen++;
  }
  return before;
}
