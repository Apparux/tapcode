// 會話欄的分組與由上而下的順序、上下一列、在等你的下一個、最近打開的。對應 web/src/sessionOrder.ts，
// lastActive 對應 web/src/useWorkspace.ts 的同名函式。
import 'dart:math' as math;

import '../api/models.dart';
import 'agent_kinds.dart' show agentNameOf, terminalLike;
import 'dispatch.dart';
import 'seen.dart';
import 'session_list.dart';
import 'stable_sort.dart';

/// 最近一次活動的時間：最後輸出的時間，沒有輸出過時是建立的時間。
int lastActive(Session session) => session.activity?.lastOutputAt ?? session.createdAt;

/// 項目分組「按活跃排序」用的時間：執行中的會話取最近一段工作的起點（你交給它一件事的時候，見 [CliState.workingSince]）。
/// 不用 [lastActive]：工作中的 CLI 一直在輸出，多個項目同時執行時最後輸出的時間輪流超前，項目次序會不停跳動。
/// 空閒時後端改送這一段做了多久（[CliState.workedMs]），由 `since` 往回推即同一個起點，做完時項目也不換位置。
/// 這次執行還沒做過事、或看不出工作狀態的（例如終端）取建立時間；已結束的不再輸出，照最後輸出的時間。
int workStartedAt(Session session) {
  if (!session.running) return lastActive(session);
  final cli = session.cli;
  if (cli == null) return session.createdAt;
  if (cli.state != 'idle') return cli.workingSince ?? session.createdAt;
  final worked = cli.workedMs;
  return worked == null ? session.createdAt : cli.since - worked;
}

bool _isAsciiDigit(int code) => code >= 0x30 && code <= 0x39;

/// 不區分大小寫的自然字串比較：連續數字按數值位數與大小比較（避免大整數溢位），同值時以原字大小寫決勝。
int naturalCompareIgnoreCase(String a, String b) {
  if (a == b) return 0;
  final la = a.toLowerCase();
  final lb = b.toLowerCase();
  var ia = 0;
  var ib = 0;
  while (ia < la.length && ib < lb.length) {
    final ca = la.codeUnitAt(ia);
    final cb = lb.codeUnitAt(ib);
    if (_isAsciiDigit(ca) && _isAsciiDigit(cb)) {
      var za = ia;
      while (za < la.length && la.codeUnitAt(za) == 0x30) {
        za++;
      }
      var ea = za;
      while (ea < la.length && _isAsciiDigit(la.codeUnitAt(ea))) {
        ea++;
      }
      var zb = ib;
      while (zb < lb.length && lb.codeUnitAt(zb) == 0x30) {
        zb++;
      }
      var eb = zb;
      while (eb < lb.length && _isAsciiDigit(lb.codeUnitAt(eb))) {
        eb++;
      }
      final lenA = ea - za;
      final lenB = eb - zb;
      if (lenA != lenB) return lenA.compareTo(lenB);
      for (var k = 0; k < lenA; k++) {
        final da = la.codeUnitAt(za + k);
        final db = lb.codeUnitAt(zb + k);
        if (da != db) return da.compareTo(db);
      }
      final rawLenDiff = (ea - ia).compareTo(eb - ib);
      if (rawLenDiff != 0) return rawLenDiff;
      ia = ea;
      ib = eb;
      continue;
    }
    if (ca != cb) return ca.compareTo(cb);
    ia++;
    ib++;
  }
  if (ia != la.length || ib != lb.length) {
    return (la.length - ia).compareTo(lb.length - ib);
  }
  return a.compareTo(b);
}

/// 資料夾內排序用的穩定會話名稱：依序取自訂名稱、對話主題；終端類會話退回建立時的固定標題，其餘為「未命名对话」，
/// 不讀執行期間頻繁變動的 terminalTitle，避免多個會話同時運行時列順序跳動。
String sessionSortName(Session session) {
  final name = session.name?.trim() ?? '';
  if (name.isNotEmpty) return name;
  final topic = session.topic?.trim() ?? '';
  if (topic.isNotEmpty) return topic;
  if (terminalLike(session.agent)) {
    final title = session.title.trim();
    return title.isNotEmpty ? title : agentNameOf(session.agent);
  }
  return '未命名对话';
}

/// 沿接替鏈（`replaces`）回溯最初建立時間：重新連接、切換模型或恢復對話後仍保持原建立次序。
int rootCreatedAt(Session session, [Map<String, Session> lineage = const {}]) {
  if (lineage.isEmpty) return session.createdAt;
  var current = session;
  final seen = <String>{current.id};
  for (var hop = 0; hop < 32; hop++) {
    final prevId = current.replaces;
    if (prevId == null || prevId.isEmpty || !seen.add(prevId)) break;
    final prev = lineage[prevId];
    if (prev == null) break;
    current = prev;
  }
  return current.createdAt;
}

String _stablePlanGroupTitle(List<Session> plans, Session? lead) {
  final first = plans.isNotEmpty ? sessionSortName(plans.first) : '';
  if (first.isNotEmpty && first != '未命名对话') return first;
  final task = lead?.name?.replaceFirst(RegExp('^统筹：'), '').trim() ?? '';
  if (task.isNotEmpty) return task;
  if (first.isNotEmpty) return first;
  return lead != null ? sessionSortName(lead) : '未命名对话';
}

int _compareSortTuple(
  ({String name, String agent, int createdAt, String id}) a,
  ({String name, String agent, int createdAt, String id}) b,
) {
  final byName = naturalCompareIgnoreCase(a.name, b.name);
  if (byName != 0) return byName;
  final byAgentLabel = naturalCompareIgnoreCase(agentNameOf(a.agent), agentNameOf(b.agent));
  if (byAgentLabel != 0) return byAgentLabel;
  final byAgentId = naturalCompareIgnoreCase(a.agent, b.agent);
  if (byAgentId != 0) return byAgentId;
  final byCreated = a.createdAt.compareTo(b.createdAt);
  if (byCreated != 0) return byCreated;
  return a.id.compareTo(b.id);
}

/// 單一專案資料夾內的會話穩定排序：一律依「會話名 → agent → 建立時間（升序）」排列；
/// 同一組多方案（`compare.id`）保持聚攏並以方案組標題參與排序。
void sortFolderSessions(List<Session> sessions, {Map<String, Session> lineage = const {}}) {
  if (sessions.length < 2) return;
  final compareBuckets = <String, List<Session>>{};
  for (final session in sessions) {
    final cid = session.compare?.id;
    if (cid != null && cid.isNotEmpty) {
      (compareBuckets[cid] ??= []).add(session);
    }
  }
  final units = <({({String name, String agent, int createdAt, String id}) key, List<Session> items})>[];
  final emittedCompare = <String>{};
  for (final session in sessions) {
    final cid = session.compare?.id;
    final bucket = (cid != null && cid.isNotEmpty) ? compareBuckets[cid] : null;
    if (cid == null || bucket == null || bucket.length < 2) {
      units.add((
        key: (
          name: sessionSortName(session),
          agent: session.agent,
          createdAt: rootCreatedAt(session, lineage),
          id: session.id,
        ),
        items: [session],
      ));
      continue;
    }
    if (!emittedCompare.add(cid)) continue;
    final lead = bucket.where((s) => s.compare?.lead ?? false).firstOrNull;
    final plans =
        [
          for (final s in bucket)
            if (!(s.compare?.lead ?? false)) s,
        ]..sortStable((a, b) {
          final byPlan = (a.compare?.plan ?? '').compareTo(b.compare?.plan ?? '');
          return byPlan != 0 ? byPlan : rootCreatedAt(a, lineage).compareTo(rootCreatedAt(b, lineage));
        });
    final ordered = [?lead, ...plans];
    final representative = lead ?? ordered.first;
    final earliest = ordered.fold<int>(
      rootCreatedAt(ordered.first, lineage),
      (acc, s) => math.min(acc, rootCreatedAt(s, lineage)),
    );
    units.add((
      key: (
        name: _stablePlanGroupTitle(plans, lead),
        agent: representative.agent,
        createdAt: earliest,
        id: representative.id,
      ),
      items: ordered,
    ));
  }
  units.sortStable((a, b) => _compareSortTuple(a.key, b.key));
  sessions
    ..clear()
    ..addAll([for (final unit in units) ...unit.items]);
}

class NavGroup {
  NavGroup({required this.key, this.project, this.server, required this.sessions});

  final String key;
  final Project? project;

  /// 其他伺服器的資料夾是哪一台的（本機的沒有）。
  final String? server;
  final List<Session> sessions;
}

class NavLayout {
  const NavLayout({required this.pinned, required this.groups});

  /// 置頂區：最近置頂的在前（含其他伺服器的）。
  final List<Session> pinned;

  /// 各資料夾（項目）：本機的在前，其他伺服器的照 `servers` 的順序各成一組接在後面；同一台的項目可按最近活躍或固定項目順序排，
  /// 資料夾裡的會話一律按「會話名 + agent + 建立時間」穩定排列，空項目保留在後面。
  final List<NavGroup> groups;
}

/// 收起整台伺服器那一組時記在 collapsed 裡的鍵（資料夾的鍵是項目 ID）。
String serverKey(String server) => 'server:$server';

/// 會話欄的排序與分組模式：
/// - [active]：預設，項目分組依最近一段工作的起點（[workStartedAt]）由新到舊排列，項目內的會話按會話名、agent、建立時間穩定排列；
/// - [project]：固定項目順序，項目內的會話按會話名、agent、建立時間穩定排列；
/// - [timeline]：扁平時間線（不依項目分組），直接按最近活躍排序。
enum NavSort { active, project, timeline }

/// 會話欄的分組：置頂的只列在頂端那一區，不在資料夾裡重複；[includeEmpty] 為 true 時保留尚未有可見會話的項目
/// （排除 [excludeEmpty] 中已由其他區塊呈現的純團隊項目）。
/// [hidePinnedOnlyEmpty] 為 true 時，若某項目的所有可見會話都已被置頂，則不另外顯示空的專案資料夾。
NavLayout navLayout(
  List<Session> shown,
  List<Project> projects, [
  List<String> servers = const [],
  bool includeEmpty = true,
  Set<String> excludeEmpty = const {},
  NavSort sort = NavSort.active,
  bool hidePinnedOnlyEmpty = false,
  List<Session>? allSessions,
]) {
  final byProject = <String, NavGroup>{};
  final pinnedProjects = <String>{};
  final rehomedRemoteProjects = <String>{};

  Project? findLocalOwnerProject(Session session) {
    final server = session.server;
    final ownerId = session.ownerProjectId;
    if (server == null || server.isEmpty || ownerId == null || ownerId.isEmpty) return null;
    return projects.where((p) => (p.server == null || p.server!.isEmpty) && p.id == ownerId).firstOrNull;
  }

  for (final session in shown) {
    final ownerProj = findLocalOwnerProject(session);
    if (ownerProj != null && session.projectId.isNotEmpty) {
      rehomedRemoteProjects.add('${session.server}:${session.projectId}');
    }
    if ((session.pinnedAt ?? 0) != 0) {
      if (ownerProj != null) pinnedProjects.add(ownerProj.id);
      if (session.projectId.isNotEmpty) pinnedProjects.add(session.projectId);
      continue;
    }
    if (ownerProj != null) {
      final key = ownerProj.id;
      final group = byProject[key] ?? NavGroup(key: key, project: ownerProj, server: null, sessions: []);
      group.sessions.add(session);
      byProject[key] = group;
      continue;
    }
    final project =
        projects
            .where((item) => item.id == session.projectId && (item.server ?? '') == (session.server ?? ''))
            .firstOrNull ??
        projects.where((item) => item.id == session.projectId).firstOrNull;
    final server = session.server;
    // 找不到項目的各台各一組（項目 ID 是 UUID，各台不會撞）。
    final key = project != null && project.id.isNotEmpty
        ? project.id
        : (server != null && server.isNotEmpty ? 'unknown:$server' : 'unknown');
    final group = byProject[key] ?? NavGroup(key: key, project: project, server: server, sessions: []);
    group.sessions.add(session);
    byProject[key] = group;
  }
  final lineage = <String, Session>{for (final s in allSessions ?? shown) s.id: s, for (final s in shown) s.id: s};
  for (final group in byProject.values) {
    sortFolderSessions(group.sessions, lineage: lineage);
  }
  if (includeEmpty) {
    final hasLocalProjects = projects.any((p) => p.server == null || p.server!.isEmpty);
    for (final project in projects) {
      if (project.id.isEmpty || byProject.containsKey(project.id) || excludeEmpty.contains(project.id)) continue;
      if (hidePinnedOnlyEmpty && pinnedProjects.contains(project.id)) continue;
      if (hasLocalProjects && project.server != null && project.server!.isNotEmpty) {
        final normPath = project.path.replaceAll(r'\', '/');
        final isReplicaDir = normPath.contains('/pool/replicas/');
        final wasRehomed = rehomedRemoteProjects.contains('${project.server}:${project.id}');
        if (isReplicaDir || wasRehomed) continue;
      }
      byProject[project.id] = NavGroup(key: project.id, project: project, server: project.server, sessions: []);
    }
  }
  final projectIndex = {for (final (index, project) in projects.indexed) project.id: index};
  // 本機在前，其他伺服器照設定裡的順序接在後面。
  int rank(NavGroup group) {
    final server = group.server;
    if (server == null || server.isEmpty) return 0;
    final index = servers.indexOf(server);
    return index == -1 ? servers.length + 1 : index + 1;
  }

  int groupActive(NavGroup group) => group.sessions.fold<int>(-1, (best, s) => math.max(best, workStartedAt(s)));

  return NavLayout(
    pinned: [
      for (final session in shown)
        if ((session.pinnedAt ?? 0) != 0) session,
    ]..sortStable((a, b) => (b.pinnedAt ?? 0) - (a.pinnedAt ?? 0)),
    groups: [...byProject.values]
      ..sortStable((a, b) {
        final order = rank(a) - rank(b);
        if (order != 0) return order;
        if (sort == NavSort.project) {
          final ai = projectIndex[a.key] ?? projects.length;
          final bi = projectIndex[b.key] ?? projects.length;
          return ai - bi;
        }
        return groupActive(b) - groupActive(a);
      }),
  );
}

/// 扁平時間線：全部非置頂會話直接按最近活躍時間降序排列（同時間按建立時間）。
List<Session> flatTimeline(List<Session> shown) =>
    [
      for (final session in shown)
        if ((session.pinnedAt ?? 0) == 0) session,
    ]..sortStable((a, b) {
      final byActive = lastActive(b) - lastActive(a);
      return byActive != 0 ? byActive : b.createdAt - a.createdAt;
    });

/// 會話欄收起的資料夾（項目 ID）與展開了「已结束」的資料夾：這台裝置記著（網頁端 prefs 的 collapsed、endedOpen），
/// 會話欄與頂欄的左右滑換會話共用一份。孤兒分組（「已删除的项目」）預設展開，手動收起時以 [orphanClosedKey] 記錄。
typedef NavFolds = ({Set<String> collapsed, Set<String> endedOpen});

String orphanClosedKey(String groupKey) => 'closed:$groupKey';

class NavState {
  const NavState({
    required this.sessions,
    required this.projects,
    required this.activeId,
    required this.collapsed,
    this.endedOpen = const [],
    this.servers = const [],
    this.excludeIds = const {},
    this.sort = NavSort.active,
  });

  final List<Session> sessions;
  final List<Project> projects;
  final String? activeId;

  /// 收起的資料夾（項目 ID）與整台收起的伺服器（serverKey）。
  final List<String> collapsed;

  /// 展開了「已结束 N 个」的資料夾（項目 ID）；沒列的收著。
  final List<String> endedOpen;

  /// 連上的其他伺服器，照會話欄的順序。
  final List<String> servers;

  /// 在 [visibleSessions] 之後排除的會話 ID（例如團隊會話），避免被取代的一般舊紀錄重新冒出來。
  final Set<String> excludeIds;

  /// 會話欄目前的排序模式。
  final NavSort sort;
}

/// 會話是否仍屬於活躍專案樹（執行中，或主動休眠保留原位待喚醒）。
bool isLiveSession(Session session) => session.status == 'running' || session.hibernated;

/// 資料夾裡的會話分成一直列著的（`live`）與收在「已结束」裡的（`ended`），各自照原本的
/// 順序。主動休眠（`hibernated`）的會話留在原專案位置，不掃入 `ended`。同一組方案整組算：組裡還有在跑或休眠的就整組列在上面。
/// 正在看的已結束會話：收著時列在上面（看得到自己在哪），展開時留在原處（點了不會跳走）。
({List<Session> live, List<Session> ended}) splitEnded(List<Session> sessions, String? activeId, bool open) {
  final groups = <String, List<Session>>{};
  String keyOf(Session session) => session.compare?.id ?? session.id;
  for (final session in sessions) {
    (groups[keyOf(session)] ??= []).add(session);
  }
  final live = <Session>[];
  final ended = <Session>[];
  for (final session in sessions) {
    final group = groups[keyOf(session)]!;
    final over = group.every((item) => !isLiveSession(item));
    final here = !open && group.any((item) => item.id == activeId);
    (over && !here ? ended : live).add(session);
  }
  return (live: live, ended: ended);
}

class NavOrder {
  const NavOrder({required this.all, required this.visible, required this.pinned});

  final List<Session> all;
  final Set<String> visible;
  final List<Session> pinned;
}

/// 會話欄由上而下的會話：`all` 是置頂區加上各資料夾裡的全部會話（含收起的資料夾裡的），
/// `visible` 是其中畫面上看得到的。頂端「等你回应」那一區只是重複列出，不算在順序裡。
NavOrder navOrder(NavState state) {
  final visibleAll = visibleSessions(state.sessions, state.activeId);
  final shown = state.excludeIds.isEmpty
      ? visibleAll
      : [
          for (final session in visibleAll)
            if (!state.excludeIds.contains(session.id)) session,
        ];
  final layout = navLayout(shown, state.projects, state.servers, true, const {}, state.sort, false, state.sessions);
  if (state.sort == NavSort.timeline) {
    final timeline = flatTimeline(shown);
    final all = [...layout.pinned, ...timeline];
    return NavOrder(all: all, visible: {for (final session in all) session.id}, pinned: layout.pinned);
  }
  // 資料夾裡先是一直列著的，再來是「已结束 N 个」裡的（收著時看不到）；收起的資料夾裡的都看不到。
  final visible = {for (final session in layout.pinned) session.id};
  final all = [...layout.pinned];
  for (final group in layout.groups) {
    final open = group.project == null
        ? !state.endedOpen.contains(orphanClosedKey(group.key))
        : state.endedOpen.contains(group.key);
    final split = splitEnded(group.sessions, state.activeId, open);
    // 派出去的會話接在派它的會話正下方（見 dispatch.dart）。
    final live = nestDispatched(split.live, state.sessions).order;
    final ended = split.ended;
    all.addAll([...live, ...ended]);
    if (state.collapsed.contains(group.key)) continue;
    final server = group.server;
    if (server != null && server.isNotEmpty && state.collapsed.contains(serverKey(server))) continue;
    for (final session in open ? [...live, ...ended] : live) {
      visible.add(session.id);
    }
  }
  return NavOrder(all: all, visible: visible, pinned: layout.pinned);
}

/// 往上（-1）或往下（+1）一列，只走看得到的列；到頭了是 null（不繞回去）。正在看的會話
/// 在收起的資料夾裡時，從它原本的位置往前後找；沒有正在看的會話時從頭（或從尾）開始。
String? stepSession(List<Session> all, Set<String> visible, String? current, int delta) {
  final rows = [
    for (final session in all)
      if (visible.contains(session.id) || session.id == current) session.id,
  ];
  final index = current == null ? -1 : rows.indexOf(current);
  if (index == -1) {
    final ends = rows.where((id) => id != current).toList();
    return delta > 0 ? ends.firstOrNull : ends.lastOrNull;
  }
  final next = index + delta;
  return next >= 0 && next < rows.length ? rows[next] : null;
}

/// 在等你（權限確認、提問）或做完了還沒看的會話。
bool calling(Session session) => needsYou(session) || isUnread(session);

/// 下一個（或上一個）在等你、有新回复的會話，依會話欄的順序，到頭了繞回另一頭；
/// 收起的資料夾裡的也算（資料夾標題上亮著點）。正在看的那個不算。
String? nextCalling(List<Session> all, String? current, int delta) {
  final start = current == null ? -1 : all.indexWhere((session) => session.id == current);
  final count = all.length;
  for (var step = 1; step <= count; step++) {
    // 沒有起點時，往下從第一個開始、往上從最後一個開始。
    final index = start == -1
        ? (delta > 0 ? step - 1 : count - step)
        : (((start + delta * step) % count) + count) % count;
    final session = all[index];
    if (session.id != current && calling(session)) return session.id;
  }
  return null;
}

/// 最近打開的會話（新的在前），最多留幾個。
List<String> rememberRecent(List<String> list, String id, [int max = 50]) =>
    [id, ...list.where((item) => item != id)].take(max).toList();

/// ⌘K 的會話清單：最近打開過的在前（依打開的先後），沒打開過的依最近的活動；
/// 正在看的那個排最後，切換時不必跳過它。
List<Session> byRecent(List<Session> sessions, List<String> recent, String? activeId) {
  final rank = {for (final (index, id) in recent.indexed) id: index};
  num order(Session session) => session.id == activeId ? double.infinity : (rank[session.id] ?? recent.length);
  return [...sessions]..sortStable((a, b) {
    final left = order(a);
    final right = order(b);
    if (left != right) return left < right ? -1 : 1;
    return lastActive(b) - lastActive(a);
  });
}
