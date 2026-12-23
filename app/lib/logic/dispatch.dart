// 派工：在一個會話的輸入卡把一件事交給新的會話做（多半在自己的 worktree 裡），你留在原處。新會話記著
// 是從哪個會話派出來的（`origin`，見 server sessions.rs），頁面把它掛在那個會話底下：會話欄裡縮排列在
// 它下面，那個會話的輸入卡上方列出「派出去的任务」。派它的會話常常恢復成新的執行（ID 變了），所以照
// 接替的鏈找它現在是哪一個。
// 對應 web/src/dispatch.ts 的純函式。跟著會話清單更新的那幾個（publishSessions、useDispatched、useLatestReview、
// currentSession、useTaskStatus）是 React 的訂閱，畫面那一層（lib/pages/session/dispatch_dock.dart）直接聽那台的清單。
import 'dart:math';

import '../api/models.dart';
import '../cli/index.dart';
import '../cli/session.dart' show LastSettings;
import 'agent_kinds.dart' show isShell;
import 'format.dart';
import 'git.dart' show BranchChanges;
import 'queue_source.dart' show userQueue;
import 'session_actions.dart' show recovery;
import 'session_list.dart';
import 'stable_sort.dart';
import 'title.dart';

/// 派它的會話現在是哪一個（恢復過的照接替的找）；不是派出來的是 null。
String? originOf(List<Session> sessions, Session session) {
  final origin = session.origin;
  if (origin == null || origin.isEmpty) return null;
  return latestOf(sessions, origin)?.id ?? origin;
}

/// 「升级为团队协作…」給不給：派出過子會話（不算順便問）的會話才給，跟後端 `teams.rs` 的 `from_session` 同一個條件
/// （派出之後原會話恢復過也算，照接替的鏈找），終端不給（避免對未派出子會話的普通會話顯示入口後觸發後端報錯）。
/// 已在團隊裡的由呼叫的一方另外看。
bool canUpgradeToTeam(List<Session> sessions, Session session) =>
    !isShell(session.agent) &&
    sessions.any((other) => other.id != session.id && !other.aside && originOf(sessions, other) == session.id);

/// 從這個會話派出去的（會話欄看得到的，照派出的先後）。
List<Session> dispatchedFrom(List<Session> sessions, String id, String? activeId) => [
  for (final session in visibleSessions(sessions, activeId))
    if (session.id != id && originOf(sessions, session) == id) session,
]..sortStable((a, b) => a.createdAt - b.createdAt);

/// 還在做（剛開、還沒收到那句話、工作中、等子代理、等你）：還沒有結果。排著的話還沒送進去也算（CLI 剛
/// 啟動時那句話先排著）。
bool taskWorking(Session session) {
  final cli = session.cli;
  return session.status == 'running' &&
      (cli == null || cli.state != 'idle' || session.queue.any((item) => item.state != 'failed'));
}

/// 「派出去的任务」一列的第二行：跟會話欄同一個寫法，只是做完了一直寫「完成了 · 最後說的話」（看過了也
/// 是：這裡就是看結果的地方）。還沒做過事的（那句話沒送進去）寫空閒。
RowStatus taskStatus(Session session, int now) {
  if (session.status != 'running') return (tone: RowTone.idle, text: '已结束');
  final cli = session.cli;
  final finished = !taskWorking(session) && (cli?.step != null || cli?.workedMs != null);
  return rowStatus(session, now, finished) ?? (tone: RowTone.idle, text: '空闲');
}

/// 標題列寫什麼：派出去的任務幾個、順便問幾個、子代理幾個（只有一種時只寫那一種，並存時用 · 接起來）。
/// 任務／順便問與子代理並存時，若提供 [busyTasks]／[busyAsides]／[runningSubagents]，各段在括號內標明在跑數，
/// 避免右側多個計數分不清歸屬。
String dockLabel(
  int tasks,
  int asides, {
  int subagents = 0,
  int busyTasks = 0,
  int busyAsides = 0,
  int runningSubagents = 0,
}) {
  final mixed = (tasks + asides) > 0 && subagents > 0;
  String part(String name, int count, int busy, String verb) =>
      mixed && busy > 0 ? '$name $count 个（$busy 个$verb）' : '$name $count 个';
  final parts = <String>[
    if (tasks > 0) part('派出去的任务', tasks, busyTasks, '在做'),
    if (asides > 0) part('顺便问', asides, busyAsides, '在做'),
    if (subagents > 0) part('子代理', subagents, runningSubagents, '在运行'),
  ];
  return parts.join(' · ');
}

/// 標題列右側品牌色運行摘要：純任務維持「M 个在做」，純子代理為「M 个在运行」；並存時改標於各段括號內，此處為空。
String dockBusyLabel({int busyTasks = 0, int runningSubagents = 0, bool mixed = false}) {
  if (mixed) return '';
  final parts = <String>[if (busyTasks > 0) '$busyTasks 个在做', if (runningSubagents > 0) '$runningSubagents 个在运行'];
  return parts.join(' · ');
}

/// 任務叫什麼：會話的標題；CLI 還沒取名時寫交給它的那句話（還排著、還沒送進去的時候）。
String taskTitle(Session session) {
  final title = displayTitle(session);
  if (title != '未命名对话') return title;
  // 取使用者交給它的那句話；自動送出的團隊通知不當標題。
  final asked = userQueue(session.queue).firstOrNull?.text.trim().split('\n')[0].trim();
  return asked != null && asked.isNotEmpty ? asked.substring(0, min(80, asked.length)) : title;
}

/// 派給新會話時帶的參數：跟這個會話一樣的設定（原本的啟動參數、最後用的模型、審批模式與思考強度），但開一段新的
/// 對話（不接著原本的）。派給別的 CLI 時照那個 CLI 的預設。
List<String> freshArgs(Session session, String agent, [LastSettings last = const LastSettings()]) {
  final cli = cliOf(session.agent);
  if (agent != session.agent || cli == null) return const [];
  return cli.freshArgs(recovery(session, last).args);
}

/// 改了幾個檔案、加減幾行（web/src/plans.ts 的 changeTotals）。
({int files, int added, int removed}) changeTotals(BranchChanges changes) {
  var added = 0;
  var removed = 0;
  for (final file in changes.files) {
    added += file.added;
    removed += file.removed;
  }
  return (files: changes.files.length, added: added, removed: removed);
}

/// 派工的 worktree 名稱：`task-月日-四個字`（分支是 tap/task-…），同一天派好幾個也不撞名。
/// `now`（毫秒）省略時是這一刻，`random` 省略時用亂數（0 到 1，跟 JS 的 Math.random 一樣）。
String dispatchWorktreeName([int? now, double Function()? random]) {
  final date = DateTime.fromMillisecondsSinceEpoch(now ?? DateTime.now().millisecondsSinceEpoch);
  final next = random ?? Random().nextDouble;
  final day = '${'${date.month}'.padLeft(2, '0')}${'${date.day}'.padLeft(2, '0')}';
  final tail = [for (var index = 0; index < 4; index++) (next() * 36).floor().toRadixString(36)].join();
  return 'task-$day-$tail';
}

/// 會話欄資料夾裡的一串會話：派出去的移到派它的會話正下方（縮排列著，見 `nested`），各自照原本的
/// 順序；派它的會話不在這一串裡（在別的資料夾、置頂、已結束收著）時照原位。
({List<Session> order, Set<String> nested}) nestDispatched(List<Session> list, List<Session> sessions) {
  final here = {for (final session in list) session.id};
  final children = <String, List<Session>>{};
  final nested = <String>{};
  for (final session in list) {
    final origin = originOf(sessions, session);
    if (origin == null || origin == session.id || !here.contains(origin)) continue;
    (children[origin] ??= []).add(session);
    nested.add(session.id);
  }
  final order = <Session>[];
  void place(Session session, int depth) {
    order.add(session);
    // 派出去的會話又派了別的：一樣接在它下面（只縮一層）。
    if (depth > 8) return;
    for (final child in children[session.id] ?? const <Session>[]) {
      place(child, depth + 1);
    }
  }

  for (final session in list) {
    if (!nested.contains(session.id)) place(session, 0);
  }
  return (order: order, nested: nested);
}

/// 會話欄一串會話裡，下面直接接著派出去的會話的那幾個：樹線從它的圖示正下方往下拉，接到派出去的那幾列。
Set<String> treeParents(List<Session> items, Set<String> nested) {
  final parents = <String>{};
  for (final (index, session) in items.indexed) {
    final next = index + 1 < items.length ? items[index + 1] : null;
    if (next != null && !nested.contains(session.id) && nested.contains(next.id)) parents.add(session.id);
  }
  return parents;
}
