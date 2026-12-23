// 同時做幾個方案（參考 Codex 一次做幾個版本再挑）：新會話首頁選了 2／3 個方案時，每個方案各開一個 worktree 裡的
// 會話、做同一件事；同一組的會話帶著同樣的 compare.id（後端存在會話資料裡，恢復時沿用）。統籌的會話等各方案做完
// 第一輪才收到那段說明（後端 queue.rs 的 release_briefs）。
// 對應 web/src/plans.ts 裡新會話首頁用到的：PLAN_LETTERS、PLAN_LEAD、dropPlan、editingPlan、planWorktreeName、
// planNameProblem、newCompareId、BriefPlan、leadBrief；比較面板（CompareSheet.tsx）用到的 planGroup、planLead（這裡叫
// groupLead，planLead 是統籌的位置）、groupTitle 與方案的狀態（usePlanState）；會話欄的方案組（NavEntry、bundlePlans）。
// 電腦標籤列的 tabEntries 還沒搬。
import 'dart:math' as math;

import '../api/models.dart' show Session;
import 'format.dart' show RowStatus, RowTone, rowStatus;
import 'session_list.dart' show visibleSessions;
import 'stable_sort.dart';
import 'title.dart' show displayTitle;
import 'worktree.dart';

/// 最多三個方案：方案 A、B、C。
const planLetters = ['A', 'B', 'C'];

/// 新會話首頁的方案設定清單裡統籌的位置：排在方案 A、B、C 之後。
const planLead = 3;

/// 方案設定清單的長度：方案 A、B、C 與統籌。
const planSlots = planLead + 1;

/// 移除第 `index` 個方案：後面的方案往前遞補，統籌的設定（[planLead]）不受影響。網頁端的稀疏陣列在這裡是固定
/// [planSlots] 格、沒設定過的是 null。
List<T?> dropPlan<T>(List<T?> list, int index) {
  final next = List<T?>.generate(math.max(list.length, planSlots), (at) => at < list.length ? list[at] : null);
  for (var at = index; at < planLead - 1; at++) {
    next[at] = next[at + 1];
  }
  next[planLead - 1] = null;
  return next;
}

/// 新會話首頁下方那一排設定哪一個方案：單一會話時是 0（方案 A）；選了統籌但統籌已移除時回到方案 A；選中的方案
/// 已被移除時取最後一個。
int editingPlan(bool planned, int selected, int plans, bool lead) {
  if (!planned) return 0;
  if (selected == planLead) return lead ? planLead : 0;
  return math.max(0, math.min(selected, plans - 1));
}

/// 方案的 worktree 名稱：你填的名稱後面加 -a、-b、-c。
String planWorktreeName(String name, int index) => '${name.trim()}-${planLetters[index].toLowerCase()}';

/// 名稱的規則跟一般的 worktree 一樣，只是要留兩個字元給後面的 -a。
String? planNameProblem(String name) {
  final problem = worktreeNameProblem(name);
  if (problem != null) return problem;
  return name.trim().length > worktreeNameLimit - 2 ? '名称最多 ${worktreeNameLimit - 2} 个字符（后面还要加 -a、-b）' : null;
}

/// 一組方案的代號（後端只收英文字母、數字與 -，最多 64 個字）：照 UUID v4 的寫法，用系統的安全亂數。
String newCompareId([math.Random? random]) {
  final source = random ?? math.Random.secure();
  final bytes = [for (var i = 0; i < 16; i++) source.nextInt(256)];
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')].join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
      '${hex.substring(20)}';
}

/// 統籌會話要知道的一個方案：用哪個 CLI 與設定、在哪個目錄與分支。
typedef BriefPlan = ({String letter, String setup, String dir, String branch});

/// 統籌會話等各方案做完才送出的那段話：任務、每個方案在哪裡，以及怎麼評估、怎麼做出最終版本。`start` 是各方案開出來
/// 時的提交（看它們的全部改動，包括還沒提交的）。
String leadBrief(String task, List<BriefPlan> plans, String base, String start, String branch) {
  final list = plans.map((plan) => '- 方案 ${plan.letter}（${plan.setup}）：目录 ${plan.dir}，分支 ${plan.branch}').join('\n');
  return [
    '同一个任务交给了 ${plans.length} 个方案，各在自己的 worktree 里做完了。请你统筹评估，决定最终做法，在你现在的 worktree 里做出最终版本。',
    '',
    '任务：',
    task.trim(),
    '',
    '方案：',
    list,
    '',
    '请这样做：',
    '1. 看每个方案相对 $base 的全部改动，包括还没提交的：在各方案的目录里运行 `git diff $start` 和 `git status`（新文件直接读），需要时跑它们的测试。',
    '2. 比较各方案的思路、完整度、正确性与风险，列出各自的长处和问题。',
    '3. 在当前 worktree（分支 $branch，从 $base 开出来）里做出最终版本：以最好的方案为主，吸收其他方案的长处；可以直接搬代码，也可以重写。不要改动各方案的目录。',
    '4. 跑测试确认可以用，然后提交到当前分支。',
    '5. 最后说明：以哪个方案为主、从其他方案吸收了什么、为什么。',
  ].join('\n');
}

int _byPlan(Session a, Session b) {
  final order = (a.compare?.plan ?? '').compareTo(b.compare?.plan ?? '');
  return order != 0 ? order : a.createdAt - b.createdAt;
}

/// 同一組的方案，照 A、B、C 排。被「恢復」接續的舊執行與隱藏的會話不算（跟會話欄一樣）。
List<Session> planGroup(List<Session> sessions, String id, String? activeId) => [
  for (final session in visibleSessions(sessions, activeId))
    if (session.compare?.id == id && !session.compare!.lead) session,
]..sortStable(_byPlan);

/// 這一組統籌各方案的會話（沒有就是 null；有好幾個時取最新的）。
Session? groupLead(List<Session> sessions, String id, String? activeId) {
  Session? lead;
  for (final session in visibleSessions(sessions, activeId)) {
    if (session.compare?.id != id || !session.compare!.lead) continue;
    if (lead == null || session.createdAt > lead.createdAt) lead = session;
  }
  return lead;
}

/// 一組方案的名字：方案 A 的對話主題；還沒有主題（剛開始、CLI 還沒取）時用統籌的名字裡的任務（「统筹：…」後面那一段）。
String groupTitle(List<Session> plans, Session? lead) {
  final first = plans.isNotEmpty ? displayTitle(plans.first) : '';
  if (first.isNotEmpty && first != '未命名对话') return first;
  final task = lead?.name?.replaceFirst(RegExp('^统筹：'), '').trim() ?? '';
  if (task.isNotEmpty) return task;
  if (first.isNotEmpty) return first;
  return lead != null ? displayTitle(lead) : '未命名对话';
}

/// 會話欄資料夾裡的一項：一個會話（[NavSession]），或同一組方案（[NavPlans]，收成一項：統籌的會話是上面那一列，下面
/// 再列出 A、B、C）。
sealed class NavEntry {
  const NavEntry();
}

class NavSession extends NavEntry {
  const NavSession(this.session);

  final Session session;
}

class NavPlans extends NavEntry {
  const NavPlans({required this.id, required this.sessions, required this.lead});

  /// 這一組的 compare.id。
  final String id;

  /// 各方案，照 A、B、C 排（不含統籌）。
  final List<Session> sessions;

  /// 統籌的會話（沒有就是 null）。
  final Session? lead;
}

/// 資料夾裡的會話（新的在上）：同一組方案收成一項，放在組裡最新的那個會話的位置。組裡只剩一個會話（其他的刪了、藏了、
/// 置頂了在上面）就照一般的會話列。
List<NavEntry> bundlePlans(List<Session> sessions) {
  String? idOf(Session session) {
    final id = session.compare?.id;
    return id == null || id.isEmpty ? null : id;
  }

  final groups = <String, List<Session>>{};
  for (final session in sessions) {
    final id = idOf(session);
    if (id != null) (groups[id] ??= []).add(session);
  }
  final entries = <NavEntry>[];
  for (final session in sessions) {
    final id = idOf(session);
    final list = id == null ? null : groups[id];
    if (id == null || list == null || list.length < 2) {
      entries.add(NavSession(session));
    } else if (identical(list.first, session)) {
      entries.add(
        NavPlans(
          id: id,
          sessions: [
            for (final item in list)
              if (!(item.compare?.lead ?? false)) item,
          ]..sortStable(_byPlan),
          lead: list.where((item) => item.compare?.lead ?? false).firstOrNull,
        ),
      );
    }
  }
  return entries;
}

/// 方案現在怎麼樣（CompareSheet.tsx 的 usePlanState）：跟會話欄一樣（工作中、等你、排隊），其餘寫空閒或已結束。
RowStatus planState(Session session, int now) {
  if (session.status != 'running') return (tone: RowTone.idle, text: '已结束');
  return rowStatus(session, now, false) ?? (tone: RowTone.idle, text: '空闲');
}

/// 比較面板上方那段話裡合併回哪裡：各方案的 base 都一樣時寫「 main」，不一樣（或都沒有）時寫「去」。
String compareBase(List<Session> sessions) {
  final bases = {
    for (final session in sessions)
      if (session.worktree?.base case final base? when base.isNotEmpty) base,
  };
  return bases.length == 1 ? ' ${bases.first}' : '去';
}

/// 比較面板的欄數（`.compare-grid` 的 `repeat(auto-fit, minmax(210px, 1fr))`、間距 [gap]）：寬度放得下幾欄，空的欄
/// 收掉（auto-fit），方案只有兩個就分兩欄。統籌的那一張在格線外面獨佔一列，不算在內
/// （若放進格線跨整列，auto-fit 會留出空欄導致兩個方案無法佔滿兩欄）。
int compareColumns(double width, int plans, {double min = 210, double gap = 10}) {
  final fit = math.max(1, ((width + gap) / (min + gap)).floor());
  return math.max(1, math.min(fit, plans));
}
