// 工作區：每一台記住的伺服器各一份會話清單、專案、附屬終端與連線狀態，由事件連線即時更新。本機（第一台記住的）
// 在設定的「服务器」裡連上的其他伺服器也各一份，請求與事件連線經本機後端轉過去（`/api/v1/servers/<那台>/api/…`），
// 會話欄裡各成一組。記住的第二台起是「直接连接」的（設定的「服务器」裡加的，App 才有）：這台裝置自己連，憑據存在
// 這台裝置，本機連不上時照樣可用；在會話欄裡跟轉發的那幾台一樣各成一組，同一台既直接連接又經本機轉發時只列直接的。對應 web/src/useWorkspace.ts（合併各台的清單、其他伺服器的連線）與 web/src/serverOf.ts（記每個
// 會話、專案屬於哪台：這裡照它在哪一份工作區找）。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../platform/socket.dart' show SocketClosures;
import '../api/events.dart';
import '../api/models.dart';
import '../api/transport.dart';
import '../logic/backend_info.dart';
import '../logic/composer.dart' show HistoryState, emptyHistory;
import '../logic/format.dart' show isSessionBusy, sessionState;
import '../logic/machine.dart' show MemoryGuardIncident, MemoryGuardState, upsertMemoryGuardIncident;
import '../logic/pool.dart' show PoolArchiveConfirm, PoolArchiveReport, PoolPresync, poolCloneTimeout;
import '../logic/seen.dart' show needsYou;
import '../logic/servers.dart';
import '../logic/team.dart';
import '../logic/team_session.dart' show TeamSessionInfo, teamSessionIndex;
import '../logic/worktree_setup.dart'
    show
        WorktreeCreatePendingException,
        findAdoptedWorktreeSession,
        isWorktreeCreateIndeterminateError,
        worktreeCreateTimeout;
import 'notice_feeds.dart' show parserFeedOf, updateFeedOf;
import 'servers.dart';

/// 一台伺服器上的東西。
class ServerSpace extends ChangeNotifier {
  ServerSpace(
    this.server, {
    this.onUnauthorized,
    this.relay,
    this.onTrouble,
    this.onMemoryGuardLive,
    this.direct = false,
    ServerTransport? transport,
  }) : _given = transport;

  /// 收到即時 `memory-guard` 事故事件時通知上層工作區（初始快照 `memory-guard-incidents` 不觸發）。
  void Function(MemoryGuardIncident incident)? onMemoryGuardLive;

  /// 那台的網址與憑據。經本機轉過去的其他伺服器是本機的網址與憑據，ID 與名稱是那台的。網址與憑據不變（變了就換
  /// 一份工作區）；名稱、圖示改了時由工作區換上。
  Server server;

  /// 直接連接的第二台起（這台裝置自己連，不經本機）：會話與專案標上是哪台的，會話欄裡各成一組。
  final bool direct;

  /// 會話與專案標成哪一台的（會話欄照它分組）：經本機轉過去的是本機清單裡那台的 ID，直接連接的第二台起是它的
  /// backendId，本機是 null。
  String? get group => relay ?? (direct ? server.id : null);

  /// 那台的 /info（主機、名稱、圖示、版本、系統與 backendId）：直接連接的那台照它寫說明；經本機轉過去的那台照它的
  /// backendId 認出是不是同一台也直接連接了。
  BackendInfo? info;

  /// 這台裝置在那台的憑據失效了。
  final void Function(ServerSpace space)? onUnauthorized;

  /// 連上的其他伺服器（本機「服务器」清單裡那台的 ID）：請求、事件連線與會話串流經本機後端轉過去，會話與專案標上
  /// 是哪台的（會話欄照它分組）。直接連的是 null。
  final String? relay;

  /// 本機「服务器」清單裡那台現在的資料（名稱、圖示、狀態、連不上的原因）：工作區每次讀到清單時換上。直接連接的
  /// 那台沒有這份清單，照這台裝置記的名稱、圖示與現在的連線狀態寫成同一種資料，會話欄與設定用同一套畫法。
  RemoteServer? get remote => direct ? _self() : _remote;
  set remote(RemoteServer? value) => _remote = value;
  RemoteServer? _remote;

  RemoteServer _self() => RemoteServer(
    id: server.id,
    name: server.name,
    url: server.displayAddress,
    backendId: info?.backendId.isNotEmpty == true ? info!.backendId : null,
    host: info?.host,
    version: info?.version,
    os: info?.os,
    arch: info?.arch,
    icon: server.icon,
    remoteName: info?.name,
    remoteIcon: info?.icon,
    state: switch (link) {
      Link.online => 'online',
      Link.offline => 'offline',
      Link.denied => 'unauthorized',
      Link.disconnected => 'disconnected',
      Link.connecting => 'unknown',
    },
    error: link == Link.offline ? linkReason : null,
    waiting: sessions.where(needsYou).length,
    kernelPool: info?.kernelPool ?? false,
    kernelPoolReverse: info?.kernelPoolReverse ?? false,
  );

  /// 經本機轉過去的那台連不上、登入失效、被斷開了（事件連線說的）：工作區重讀「服务器」清單，狀態與原因照本機後端
  /// 記下的（網頁端 useWorkspace.ts 的 invalidateQueries(SERVERS_KEY)）。
  final VoidCallback? onTrouble;

  /// 請求與 WebSocket 的路徑前綴（web/src/serverRoute.ts 的 apiBase）。
  String get base => relay == null ? '/api/v1' : '/api/v1/servers/${Uri.encodeComponent(relay!)}/api';

  /// 連到那台的方式（api/transport.dart）：請求、事件連線、會話串流、下載與預覽都經它。經本機轉過去的其他伺服器用本機那台的
  /// （連的是本機的網址），由建立的一方給；直接連的照伺服器記下的路徑選（[Server.transport]）。網址與憑據不變，所以建一次就好。
  ServerTransport get transport => _given ?? (_own ??= server.transport);

  /// 建立的一方給的（經本機轉過去的用本機那台的）：不歸這一份管，收掉時不關。
  final ServerTransport? _given;

  /// 照伺服器自己取得的：這一份收掉時關掉（換路徑、移除伺服器時舊路徑的請求與 WebSocket 一併收掉，下次取得新的）。
  ServerTransport? _own;

  late final api = Api(server.connectAddress, server.token, base, transport);

  /// 收掉了（這台被換掉、移除，或整個工作區收掉）：還在路上的請求（/info、清單、本機用量…）回來時不再改狀態、
  /// 不再通知（避免經本機轉發的一份在讀 /info 期間被直連實例取代後仍觸發 notifyListeners 拋出已銷毀例外）。
  var _disposed = false;

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  int _structuralRevision = 0;

  /// 會話、專案或團隊清單發生結構或狀態變更時遞增；僅更新 `lastOutputAt` 且未翻轉忙碌態的 20Hz `output` 批次不遞增。
  int get structuralRevision => _structuralRevision;

  List<Session> _sessions = const [];
  List<Session> get sessions => _sessions;
  set sessions(List<Session> value) {
    if (identical(_sessions, value)) return;
    _sessions = value;
    _structuralRevision++;
  }

  List<Project> _projects = const [];
  List<Project> get projects => _projects;
  set projects(List<Project> value) {
    if (identical(_projects, value)) return;
    _projects = value;
    _structuralRevision++;
  }

  List<TeamSummary> _teams = const [];
  List<TeamSummary> get teams => _teams;
  set teams(List<TeamSummary> value) {
    if (identical(_teams, value)) return;
    _teams = value;
    _structuralRevision++;
  }

  /// 記錄事件連線或本機操作更新 `teams` 的代數，避免較舊的 HTTP `/teams` 回應蓋掉較新快照。
  int _teamsEpoch = 0;

  /// 剛建立或更新的團隊立即寫入清單（不必等事件連線下一次推送）。
  void putTeam(TeamSummary team) {
    final adopted = team.withServer(group);
    if (adopted.archived) {
      removeTeam(adopted.id);
      return;
    }
    _teamsEpoch++;
    final index = teams.indexWhere((item) => item.id == adopted.id);
    teams = index < 0 ? [adopted, ...teams] : ([...teams]..[index] = adopted);
    notifyListeners();
  }

  void removeTeam(String id) {
    if (!teams.any((item) => item.id == id)) return;
    _teamsEpoch++;
    teams = [
      for (final item in teams)
        if (item.id != id) item,
    ];
    notifyListeners();
  }

  static const _maxTransientHistories = 64;

  /// 輸入卡的送出歷史（↑、↓ 取回送過的訊息，logic/composer.dart 的 HistoryState）：照會話記在記憶體裡，切到別的會話再
  /// 回來還在，換伺服器、App 結束就沒有（網頁端 App.tsx 的 histories：一個頁面一份，重新載入就沒有）。沒有人聽，不必收掉。
  ValueNotifier<HistoryState> composerHistory(String session) {
    final existing = _histories.remove(session);
    if (existing != null) {
      _histories[session] = existing;
      return existing;
    }
    final created = ValueNotifier(emptyHistory());
    _histories[session] = created;
    if (_histories.length > sessions.length + _maxTransientHistories) {
      _pruneHistories();
    }
    return created;
  }

  final _histories = <String, ValueNotifier<HistoryState>>{};
  final _knownSessionIds = <String>{};

  void _applySessions(List<Session> list) {
    sessions = _adopt(list);
    _pruneHistories();
  }

  void _pruneHistories() {
    final activeSessions = <String>{for (final item in sessions) item.id};
    for (final gone in _knownSessionIds.difference(activeSessions)) {
      _histories.remove(gone);
    }
    _knownSessionIds
      ..clear()
      ..addAll(activeSessions);
    if (_histories.length <= activeSessions.length + _maxTransientHistories) return;
    final keep = <String>{
      ...activeSessions,
      ...shells.keys,
      for (final item in sessions)
        if (item.teamId case final tid?) 'team:$tid',
      for (final team in teams) 'team:${team.id}',
    };
    var excess = _histories.keys.where((k) => !keep.contains(k)).length - _maxTransientHistories;
    if (excess <= 0) return;
    for (final key in [..._histories.keys]) {
      if (excess <= 0) break;
      if (!keep.contains(key)) {
        _histories.remove(key);
        excess--;
      }
    }
  }

  /// 那台給的會話標上是哪台的（web/src/serverOf.ts 的 adoptSessions）；直接連的照原樣。
  List<Session> _adopt(List<Session> list) => group == null ? list : [for (final session in list) _adoptOne(session)];

  Session _adoptOne(Session session) =>
      group == null || session.server == group ? session : session.copyWith(server: group);

  List<Project> _adoptProjects(List<Project> list) => group == null
      ? list
      : [for (final project in list) Project(id: project.id, name: project.name, path: project.path, server: group)];

  /// 那台的 CLI 清單（/info 的 agents：id、name、available…）：新會話頁照它列出能用的 CLI。
  List<Map<String, dynamic>> agents = const [];

  /// 設定 → Agent 換上一個 CLI 的新內容（例如「使用此配置」改了 defaultProfile）：新會話頁照新的預選，不等下一次讀 /info。
  /// 清單裡沒有這個 CLI 時不加。
  void putAgent(Map<String, dynamic> agent) {
    final id = agent['id'];
    if (id is! String || !agents.any((item) => item['id'] == id)) return;
    agents = [
      for (final item in agents) item['id'] == id ? {...item, ...agent} : item,
    ];
    notifyListeners();
  }

  /// 那台的功能（/info 的 capabilities：history、browse…）：沒有的功能不顯示入口。
  Map<String, dynamic> capabilities = const {};

  var _wsResources = false;
  var _wsServers = false;
  var _wsUpdate = false;
  var _wsParsers = false;
  var _wsUsageToday = false;

  /// 後端是否支援透過事件連線按需推送系統資源、伺服器清單、更新摘要、解析器摘要與各頁狀態。
  bool get wsResources => _wsResources || capabilities['wsResources'] == true;
  bool get wsServers => _wsServers || capabilities['wsServers'] == true;
  bool get wsUpdate => _wsUpdate || capabilities['wsUpdate'] == true;
  bool get wsParsers => _wsParsers || capabilities['wsParsers'] == true;
  bool get wsUsageToday => _wsUsageToday || capabilities['wsUsageToday'] == true;
  bool get wsLogs => capabilities['wsLogs'] == true;
  bool get wsChannels => capabilities['wsChannels'] == true;
  bool get wsAgentJobs => capabilities['wsAgentJobs'] == true;
  bool get wsAccountSwitch => capabilities['wsAccountSwitch'] == true;
  bool get wsWorktreeChanges => capabilities['wsWorktreeChanges'] == true;
  bool get wsPr => capabilities['wsPr'] == true;

  final _prWatchers = <String, int>{};
  final _prCache = <String, Map<String, dynamic>>{};

  /// 最近一次經事件連線推送的指定會話 PR 與 CI 快照。
  Map<String, dynamic>? prCache(String sessionId) => _prCache[sessionId];

  /// 訂閱指定會話的 PR 與 CI 狀態（同會話多面板共用引用計數）；傳回停止訂閱的函式。
  VoidCallback watchPr(String sessionId) {
    final count = (_prWatchers[sessionId] ?? 0) + 1;
    _prWatchers[sessionId] = count;
    if (count == 1 && wsPr) {
      send({'type': 'pr', 'on': true, 'id': sessionId});
    }
    var stopped = false;
    return () {
      if (stopped) return;
      stopped = true;
      final left = (_prWatchers[sessionId] ?? 0) - 1;
      if (left <= 0) {
        _prWatchers.remove(sessionId);
        _prCache.remove(sessionId);
        if (wsPr) send({'type': 'pr', 'on': false, 'id': sessionId});
      } else {
        _prWatchers[sessionId] = left;
      }
    };
  }

  /// 要求後端立即重查指定會話的 PR 與 CI 狀態（僅於支援 wsPr 且存在訂閱時發送）。
  void refreshPr(String sessionId) {
    if (!wsPr || !_prWatchers.containsKey(sessionId)) return;
    send({'type': 'pr', 'on': true, 'id': sessionId, 'refresh': true});
  }

  /// 後端事件連線推送的完整中轉伺服器快照（含正在配對中的項目）。
  final remoteSnapshots = ValueNotifier<List<RemoteServer>?>(null);

  /// 正在移除中的項目 ID（禁止切換自動恢復與新建會話），以及逾時後持續核對項目是否已移除的背景檢查。
  final removingProjects = <String>{};
  final _removingPolls =
      <
        String,
        ({
          Timer periodic,
          Timer deadline,
          Set<String> beforeSessionIds,
          void Function(Set<String> removedIds) onGone,
          void Function(Set<String> removedIds) onTimeout,
        })
      >{};

  /// 移除請求逾時後重讀 `/projects` 的間隔與最長等待時間（預設每 2 秒一次，最長等待 60 秒；按經過時間截止，避免連不上時被單次請求逾時拖長）。
  static Duration projectRemovalPollInterval = const Duration(seconds: 2);
  static Duration projectRemovalMaxWait = const Duration(seconds: 60);

  /// 是否已從此伺服器載入過項目清單（`/projects` 回應或 `projects` 事件）；未載入前不將空清單誤判為項目已移除。
  var projectsLoaded = false;

  void _cancelRemovingPoll(String id) {
    final entry = _removingPolls.remove(id);
    entry?.periodic.cancel();
    entry?.deadline.cancel();
  }

  void beginRemovingProject(String id) {
    _cancelRemovingPoll(id);
    if (removingProjects.add(id)) notifyListeners();
  }

  void endRemovingProject(String id) {
    _cancelRemovingPoll(id);
    if (removingProjects.remove(id)) notifyListeners();
  }

  /// 移除請求因逾時或連線中斷拿到狀態碼 0 時，保留 `removingProjects` 並定期重讀清單，直到項目消失或達到等待時間上限。
  void pollProjectRemoval(
    String projectId, {
    required Set<String> beforeSessionIds,
    required void Function(Set<String> removedIds) onGone,
    required void Function(Set<String> removedIds) onTimeout,
  }) {
    _cancelRemovingPoll(projectId);
    if (_disposed) return;
    removingProjects.add(projectId);
    var busy = false;
    final periodic = Timer.periodic(projectRemovalPollInterval, (_) async {
      if (_disposed || !removingProjects.contains(projectId)) {
        _cancelRemovingPoll(projectId);
        return;
      }
      if (busy) return;
      busy = true;
      try {
        await Future.wait([reloadProjects(), refresh()]);
      } finally {
        busy = false;
      }
      if (_disposed || !removingProjects.contains(projectId)) return;
      _finishPollIfProjectGone(projectId);
    });
    final deadline = Timer(projectRemovalMaxWait, () {
      if (_disposed || !removingProjects.contains(projectId)) {
        _cancelRemovingPoll(projectId);
        return;
      }
      if (_finishPollIfProjectGone(projectId)) return;
      final entry = _removingPolls.remove(projectId);
      entry?.periodic.cancel();
      entry?.deadline.cancel();
      removingProjects.remove(projectId);
      final remaining = {for (final session in sessions) session.id};
      final gone = beforeSessionIds.difference(remaining);
      notifyListeners();
      entry?.onTimeout(gone);
    });
    _removingPolls[projectId] = (
      periodic: periodic,
      deadline: deadline,
      beforeSessionIds: beforeSessionIds,
      onGone: onGone,
      onTimeout: onTimeout,
    );
  }

  bool _finishPollIfProjectGone(String projectId) {
    if (!projectsLoaded || projects.any((project) => project.id == projectId)) return false;
    final entry = _removingPolls.remove(projectId);
    if (entry == null) return false;
    entry.periodic.cancel();
    entry.deadline.cancel();
    removingProjects.remove(projectId);
    final gone = {
      ...entry.beforeSessionIds,
      for (final session in sessions)
        if (session.projectId == projectId) session.id,
    };
    settle('delete', gone, DateTime.now().millisecondsSinceEpoch);
    notifyListeners();
    entry.onGone(gone);
    return true;
  }

  void _checkRemovingPolls() {
    if (_removingPolls.isEmpty || !projectsLoaded) return;
    for (final projectId in [..._removingPolls.keys]) {
      _finishPollIfProjectGone(projectId);
    }
  }

  void _cancelAllRemovingPolls() {
    for (final entry in _removingPolls.values) {
      entry.periodic.cancel();
      entry.deadline.cancel();
    }
    _removingPolls.clear();
  }

  bool isProjectRemoving(String projectId) => removingProjects.contains(projectId);

  bool isProjectMissing(String projectId) => projectsLoaded && !projects.any((project) => project.id == projectId);

  bool isProjectUnavailable(String projectId) => isProjectRemoving(projectId) || isProjectMissing(projectId);

  /// 那台這次啟動的時間（/info 的 bootedAt）：會話的 interruptedAt 跟它一樣，就是這次重啟停掉的（會話欄提示一鍵恢復，
  /// 見 state/restarts.dart）。舊的後端沒有。
  int? bootedAt;

  /// 事件連線連上過、之後斷了（重新連上時重讀 /info）；為了哪一次的啟動時間重讀過（清單裡有比它晚標成中斷的會話）。
  var _wasOnline = false;
  var _lost = false;
  int? _staleBoot;

  /// 後端重啟過：連線斷了又連上，或清單裡有比這次啟動還晚標成中斷的會話時，重新讀 /info（這次啟動的時間），才認得出
  /// 這次重啟停掉的會話（網頁端 App.tsx 的 linkSeen、staleBoot）。
  void _noteLink(Link state) {
    if (state == Link.online) {
      if (_lost) _readAgents();
      _wasOnline = true;
      _lost = false;
    } else if (_wasOnline) {
      _lost = true;
    }
  }

  void _checkBoot() {
    final booted = bootedAt;
    if (booted == null || _staleBoot == booted) return;
    if (sessions.any((session) => (session.interruptedAt ?? 0) > booted)) {
      _staleBoot = booted;
      _readAgents();
    }
  }

  /// 帳號的額度（事件連線推來的 quota，web/src/quotaState.ts）。
  final quota = ValueNotifier<List<Map<String, dynamic>>>(const []);

  /// 那台的 CPU、記憶體（事件連線按需推送，舊後端降級每 10 秒讀 /system/resources）。
  final machine = ValueNotifier<Map<String, dynamic>?>(null);

  /// 記憶體保護事故紀錄（按 incidentId 合併更新，供各會話時間軸呈現系統卡片）。
  final memoryGuardIncidents = ValueNotifier<List<MemoryGuardIncident>>(const []);

  /// 記憶體保護最新設定與生效狀態（由 `memory-guard-state` 事件即時推送，供設定頁自動刷新尚未生效狀態）。
  final memoryGuardState = ValueNotifier<MemoryGuardState?>(null);

  /// 寫入或合併單筆記憶體保護事故，同事故只更新同一筆且不倒退。
  void putMemoryGuardIncident(MemoryGuardIncident incident) {
    if (_disposed) return;
    memoryGuardIncidents.value = upsertMemoryGuardIncident(memoryGuardIncidents.value, incident);
  }

  /// 批次合併多筆記憶體保護事故（快照或會話補讀）。
  void mergeMemoryGuardIncidents(Iterable<MemoryGuardIncident> incidents) {
    if (_disposed) return;
    var next = memoryGuardIncidents.value;
    var changed = false;
    for (final item in incidents) {
      next = upsertMemoryGuardIncident(next, item);
      changed = true;
    }
    if (changed) memoryGuardIncidents.value = next;
  }

  /// 處理來自 `/api/v1/events` 的記憶體保護短橫線事件（嚴格只接受契約主格式）。
  bool applyMemoryGuardEvent(Map<String, dynamic> message) {
    if (_disposed) return false;
    switch (message['type']) {
      case 'memory-guard':
        if (message['incident'] is Map) {
          final parsed = MemoryGuardIncident.tryFromJson((message['incident'] as Map).cast<String, dynamic>());
          if (parsed != null) {
            putMemoryGuardIncident(parsed);
            final merged = memoryGuardIncidents.value.where((item) => item.incidentId == parsed.incidentId).firstOrNull;
            onMemoryGuardLive?.call(merged ?? parsed);
          }
        }
        return true;
      case 'memory-guard-incidents':
        if (message['incidents'] is List) {
          mergeMemoryGuardIncidents([
            for (final item in message['incidents'] as List)
              if (item is Map) ?MemoryGuardIncident.tryFromJson(item.cast<String, dynamic>()),
          ]);
        }
        return true;
      case 'memory-guard-state':
        if (message['state'] is Map) {
          final parsed = MemoryGuardState.fromJson((message['state'] as Map).cast<String, dynamic>());
          memoryGuardState.value = parsed;
          if (parsed.lastIncident case final incident?) {
            putMemoryGuardIncident(incident);
          }
        }
        return true;
      default:
        return false;
    }
  }

  /// 那台的完整資源與進程佔用（開著「本机」面板時按需訂閱 detail:true）。
  final machineDetail = ValueNotifier<Map<String, dynamic>?>(null);
  var _machineWatchers = 0;
  var _machineDetailWatchers = 0;
  bool? _sentResourceDetail;
  Timer? _machineTimer;

  void _syncResourcesWatch({bool force = false}) {
    if (_disposed || !wsResources) return;
    final bool? want = _machineDetailWatchers > 0
        ? true
        : _machineWatchers > 0
        ? false
        : null;
    if (!force && want == _sentResourceDetail) return;
    if (events == null) return;
    _sentResourceDetail = want;
    if (want == null) {
      events?.send(const {'type': 'resources', 'on': false});
    } else {
      events?.send({'type': 'resources', 'on': true, 'detail': want});
    }
  }

  /// 開始看本機的資源概覽；傳回停止看的函式。
  VoidCallback watchMachine() {
    _machineWatchers++;
    if (_machineWatchers == 1) {
      if (wsResources) {
        _syncResourcesWatch();
      } else {
        _readMachine();
        _machineTimer = Timer.periodic(const Duration(seconds: 10), (_) => _readMachine());
      }
    }
    var stopped = false;
    return () {
      if (stopped) return;
      stopped = true;
      _machineWatchers--;
      if (_machineWatchers == 0) {
        _machineTimer?.cancel();
        _machineTimer = null;
      }
      _syncResourcesWatch();
    };
  }

  /// 開始看本機的完整資源與進程明細；傳回停止看的函式。
  VoidCallback watchMachineDetail() {
    _machineDetailWatchers++;
    if (_machineDetailWatchers == 1) {
      _syncResourcesWatch();
    }
    var stopped = false;
    return () {
      if (stopped) return;
      stopped = true;
      _machineDetailWatchers--;
      _syncResourcesWatch();
    };
  }

  Future<void> _readMachine() async {
    try {
      final value = await api.get<Map<String, dynamic>>('/system/resources');
      if (!_disposed) machine.value = value;
    } catch (_) {
      // 讀不到就留著上一次的（剛啟動的後端第一次量只回時間）。
    }
  }

  /// 今天的花費（事件連線按需推送；舊後端降級每 5 分鐘讀 /usage?days=1）。
  final usageToday = ValueNotifier<Map<String, dynamic>?>(null);
  var _usageWatchers = 0;
  int? _sentUsageTz;
  Timer? _usageTimer;

  void _syncUsageWatch({bool force = false}) {
    if (_disposed || !wsUsageToday) return;
    final int? want = _usageWatchers > 0 ? DateTime.now().timeZoneOffset.inMinutes : null;
    if (!force && want == _sentUsageTz) return;
    if (events == null) return;
    _sentUsageTz = want;
    if (want == null) {
      events?.send(const {'type': 'usage-today', 'on': false});
    } else {
      events?.send({'type': 'usage-today', 'on': true, 'tz': want});
    }
  }

  VoidCallback watchUsage() {
    _usageWatchers++;
    if (_usageWatchers == 1) {
      if (wsUsageToday) {
        _syncUsageWatch();
      } else {
        _readUsage();
        _usageTimer = Timer.periodic(const Duration(minutes: 5), (_) => _readUsage());
      }
    }
    var stopped = false;
    return () {
      if (stopped) return;
      stopped = true;
      _usageWatchers--;
      if (_usageWatchers == 0) {
        _usageTimer?.cancel();
        _usageTimer = null;
      }
      _syncUsageWatch();
    };
  }

  Future<void> _readUsage() async {
    try {
      final zone = DateTime.now().timeZoneOffset.inMinutes;
      final value = await api.get<Map<String, dynamic>>('/usage?days=1&tz=$zone');
      if (!_disposed) usageToday.value = value;
    } catch (_) {}
  }

  /// 附屬終端（右側欄「终端」分頁開的），依所屬的會話分。
  Map<String, Session> shells = const {};

  /// 關掉的附屬終端（右側欄「终端」的關閉鍵）：先拿掉，不等事件連線推來。
  void removeShell(String id) {
    if (!shells.containsKey(id)) return;
    shells = {
      for (final MapEntry(:key, :value) in shells.entries)
        if (key != id) key: value,
    };
    notifyListeners();
  }

  /// 剛開好的附屬終端（專案動作開的，web/src/shells.ts 的 `shellStore.upsert`）：先記上，不等事件連線推來；[replaces]
  /// 是它取代的那一個（重新打開已結束的終端），一併拿掉。
  void putShell(Session shell, {String? replaces}) {
    shells = {
      for (final MapEntry(:key, :value) in shells.entries)
        if (key != replaces) key: value,
      shell.id: shell,
    };
    notifyListeners();
  }

  Link link = Link.connecting;
  String? linkReason;

  /// 頭一份清單讀到了沒（還沒讀到時會話欄不寫「没有会话」）。
  bool loaded = false;
  Events? events;

  /// 其他種類的推送（transcript、git…）：會話畫面登記自己要的。
  final _listeners = <void Function(Map<String, dynamic> message)>[];
  void listen(void Function(Map<String, dynamic> message) listener) => _listeners.add(listener);
  void unlisten(void Function(Map<String, dynamic> message) listener) => _listeners.remove(listener);

  /// 事件連線（重新）連上：登記過要看的東西（對話紀錄、git…）要重新登記。事件連線還沒建好時也能先登記。
  final _readyListeners = <VoidCallback>[];
  void onReady(VoidCallback listener) => _readyListeners.add(listener);
  void offReady(VoidCallback listener) => _readyListeners.remove(listener);

  /// 經事件連線送一則（follow、unfollow…）；還沒連上時不送，連上時由 [onReady] 的登記重送。
  void send(Map<String, Object?> message) => events?.send(message);

  /// 事件連線開著（[start] 之後、[idle] 之前）。
  bool get started => _started;
  var _started = false;
  var _generation = 0;

  /// 有了清單、或已經知道連不上（網頁端 useWorkspace.ts 的 settledPart）：清單裡沒有的會話就是真的不在了。
  bool get settled => loaded || link == Link.offline || link == Link.denied || link == Link.disconnected;

  Future<void> start() async {
    if (_started) return;
    _started = true;
    final generation = ++_generation;
    // 約定 2：App 重開後存下的附近／tailnet 路徑缺少執行期句柄，顯示「需要重新验证」、不自動連線、不退回直連。
    if (relay == null && server.needsReverify) {
      link = Link.offline;
      linkReason = Server.reverifyMessage;
      notifyListeners();
      return;
    }
    if (group != null && link != Link.connecting) {
      link = Link.connecting;
      linkReason = null;
      notifyListeners();
    }
    // 先用 HTTP 讀一次（事件連線連上前就有東西畫），將 /teams 一併拉回避免首屏團隊會話先閃進專案資料夾；
    // 對 /teams 設短等待上限，逾時則先顯示會話清單並建立事件連線，團隊清單稍後到達時（且 epoch 未變）再補上。
    final teamsEpoch = _teamsEpoch;
    final teamsRequest = _fetchTeams();
    final initialTeams = teamsRequest.timeout(
      initialTeamsTimeout,
      onTimeout: () {
        unawaited(
          teamsRequest.then((lateTeams) {
            if (lateTeams == null || !_started || generation != _generation || _disposed) return;
            if (_teamsEpoch != teamsEpoch) return;
            teams = lateTeams;
            notifyListeners();
          }),
        );
        return null;
      },
    );
    try {
      final results = await Future.wait([
        api.get<List<dynamic>>('/sessions'),
        api.get<List<dynamic>>('/projects'),
        initialTeams,
      ]);
      if (!_started || generation != _generation || _disposed) return;
      _applySessions([for (final item in results[0] as List<dynamic>) Session.fromJson((item as Map).cast())]);
      projects = _adoptProjects([
        for (final item in results[1] as List<dynamic>) Project.fromJson((item as Map).cast()),
      ]);
      projectsLoaded = true;
      final fetchedTeams = results[2] as List<TeamSummary>?;
      if (fetchedTeams != null && _teamsEpoch == teamsEpoch) {
        teams = fetchedTeams;
      }
      // CLI 清單晚一點到也沒關係（不阻擋會話清單首屏顯示）。
      _readAgents();
      loaded = true;
      notifyListeners();
    } on ApiError catch (error) {
      if (!_started || generation != _generation || _disposed) return;
      if (error.status == 401 && relay == null) {
        onUnauthorized?.call(this);
        return;
      }
      // 經本機轉過去的那台：本機後端說那台的登入失效、被斷開、連不上（server/src/servers.rs 的 forward），不是本機的
      // 憑據失效，不登出。
      final body = error.body;
      final code = body is Map ? body['code'] : null;
      link = switch (code) {
        'server_unauthorized' when relay != null => Link.denied,
        'server_disconnected' when relay != null => Link.disconnected,
        _ => Link.offline,
      };
      linkReason = error.message;
      notifyListeners();
      if (relay != null) onTrouble?.call();
    }
    if (!_started || generation != _generation || _disposed) return;
    events =
        Events(
          server.connectAddress,
          server.token,
          base: base,
          transport: transport,
          EventHandlers(
            sessions: (list) {
              _applySessions(list);
              loaded = true;
              notifyListeners();
              _checkBoot();
            },
            session: (session) {
              final adopted = _adoptOne(session);
              _knownSessionIds.add(adopted.id);
              final index = sessions.indexWhere((item) => item.id == adopted.id);
              sessions = index < 0 ? [adopted, ...sessions] : ([...sessions]..[index] = adopted);
              notifyListeners();
              _checkBoot();
            },
            output: (batch) {
              final now = DateTime.now().millisecondsSinceEpoch;
              var changed = false;
              var busyFlipped = false;
              final next = <Session>[
                for (final item in _sessions)
                  if (batch[item.id] case final at? when item.lastOutputAt != at)
                    () {
                      changed = true;
                      final updated = item.withOutput(at);
                      if (item.cli == null &&
                          (isSessionBusy(item, now) != isSessionBusy(updated, now) ||
                              sessionState(item, now) != sessionState(updated, now))) {
                        busyFlipped = true;
                      }
                      return updated;
                    }()
                  else
                    item,
              ];
              if (!changed) return;
              _sessions = next;
              if (busyFlipped) _structuralRevision++;
              notifyListeners();
            },
            projects: (list) {
              projects = _adoptProjects(list);
              projectsLoaded = true;
              notifyListeners();
              _checkRemovingPolls();
            },
            shells: (list, {required replace}) {
              shells = {if (!replace) ...shells, for (final shell in _adopt(list)) shell.id: shell};
              notifyListeners();
            },
            link: (state, [reason]) {
              _noteLink(state);
              if (state == Link.online && !projectsLoaded) {
                unawaited(reloadProjects());
              }
              // 會話欄裡各成一組的那幾台：斷線後重連的每一次不回到「连接中」（網頁端只在開新的連線時寫一次），照舊寫
              // 連不上與原因。
              if (group != null && state == Link.connecting && link != Link.connecting) return;
              // 斷線時先收到原因、再收到連線關閉（不帶原因）：留著原因。
              final why = reason ?? (link == state ? linkReason : null);
              if (link == state && linkReason == why) return;
              link = state;
              linkReason = why;
              notifyListeners();
              if (relay != null && (state == Link.offline || state == Link.denied || state == Link.disconnected)) {
                onTrouble?.call();
              }
            },
            // 經本機轉過去的那台說憑據失效：是本機的憑據，本機那一份會處理（登出），這裡不另外處理。
            unauthorized: () {
              if (relay == null) onUnauthorized?.call(this);
            },
            other: (message) {
              // 帳號的額度（各會話回報的、伺服器記著的最新一份）：狀態列的額度圈照它畫。
              if (message['type'] == 'quota' && message['windows'] is List) {
                quota.value = [
                  for (final item in message['windows'] as List)
                    if (item is Map) item.cast<String, dynamic>(),
                ];
              }
              if (message['type'] == 'teams' && message['teams'] is List) {
                _teamsEpoch++;
                teams = [
                  for (final item in message['teams'] as List)
                    if (item is Map) TeamSummary.fromJson(item.cast<String, dynamic>(), server: group),
                ];
                notifyListeners();
              }
              if (message['type'] == 'resources' && message['data'] is Map) {
                _wsResources = true;
                _machineTimer?.cancel();
                _machineTimer = null;
                final data = (message['data'] as Map).cast<String, dynamic>();
                machine.value = data;
                if (message['detail'] == true) {
                  machineDetail.value = data;
                }
              }
              if (message['type'] == 'servers' && message['servers'] is List) {
                _wsServers = true;
                remoteSnapshots.value = [
                  for (final item in message['servers'] as List)
                    if (item is Map) RemoteServer.fromJson(item.cast<String, dynamic>()),
                ];
              }
              if (message['type'] == 'update' && message['summary'] is Map) {
                _wsUpdate = true;
                updateFeedOf(api, backendId: server.id).applyPush((message['summary'] as Map).cast<String, dynamic>());
              }
              if (message['type'] == 'parsers' && message['parsers'] is List) {
                _wsParsers = true;
                parserFeedOf(api).applyPush(message['parsers'] as List);
              }
              if (message['type'] == 'usage-today' && message['report'] is Map) {
                _wsUsageToday = true;
                _usageTimer?.cancel();
                _usageTimer = null;
                usageToday.value = (message['report'] as Map).cast<String, dynamic>();
              }
              if (message['type'] == 'pr' && message['id'] is String && message['info'] is Map) {
                _prCache[message['id'] as String] = (message['info'] as Map).cast<String, dynamic>();
              }
              applyMemoryGuardEvent(message);
              for (final listener in [..._listeners]) {
                listener(message);
              }
            },
          ),
        )..onReady(() {
          _sentResourceDetail = null;
          _sentUsageTz = null;
          _syncResourcesWatch(force: true);
          _syncUsageWatch(force: true);
          if (wsPr) {
            for (final id in _prWatchers.keys) {
              send({'type': 'pr', 'on': true, 'id': id});
            }
          }
          for (final listener in [..._readyListeners]) {
            listener();
          }
        });
  }

  /// 上一次讀 /info 失敗的原因（讀到了就是 null）。還沒讀到的 [info] 是 null、這一欄也是 null 時表示還在讀：功能
  /// 未知，不能當成舊的後端。
  String? infoError;

  /// 再讀一次 /info（頁面上「重试」）。
  Future<void> rereadInfo() => _readAgents();

  /// 讀 /info：CLI 清單、功能與這次啟動的時間。
  Future<void> _readAgents() async {
    if (infoError != null) {
      infoError = null;
      notifyListeners();
    }
    try {
      final info = await api.get<Map<String, dynamic>>('/info');
      if (_disposed) return;
      this.info = BackendInfo.fromJson(info);
      infoError = null;
      final list = info['agents'];
      if (list is List) {
        agents = [
          for (final item in list)
            if (item is Map) item.cast<String, dynamic>(),
        ];
      }
      final features = info['capabilities'];
      if (features is Map) capabilities = features.cast<String, dynamic>();
      final booted = info['bootedAt'];
      if (booted is num) bootedAt = booted.toInt();
      if (wsResources) {
        _machineTimer?.cancel();
        _machineTimer = null;
        _syncResourcesWatch();
      }
      if (wsUsageToday) {
        _usageTimer?.cancel();
        _usageTimer = null;
        _syncUsageWatch();
      }
      if (wsUpdate) updateFeedOf(api, backendId: server.id).setWsMode(true);
      if (wsParsers) parserFeedOf(api).setWsMode(true);
      notifyListeners();
    } on ApiError catch (error) {
      // 讀不到：新會話頁照適配器列出接好的 CLI；需要功能旗標的入口照它說明、可以重試。
      if (_disposed) return;
      infoError = error.message;
      notifyListeners();
    }
  }

  /// 首次讀取 `/teams` 的等待上限：超過此時長便先顯示會話清單，避免 `/teams` 慢或卡住拖垮首屏。
  static Duration initialTeamsTimeout = const Duration(seconds: 2);

  /// 讀取該伺服器上的團隊清單（舊後端尚未支援 `/teams`、格式異常或暫時失敗時一律回傳 null，絕不影響會話清單）。
  Future<List<TeamSummary>?> _fetchTeams() async {
    try {
      final dynamic body = await api.get<Object?>('/teams?slim=1');
      if (body is! Map) return null;
      final list = body['teams'];
      if (list is! List) return const [];
      return [
        for (final item in list)
          if (item is Map) TeamSummary.fromJson(item.cast<String, dynamic>(), server: group),
      ];
    } catch (_) {
      // 較早版本的後端不支援團隊接口，或回傳格式異常：略過團隊不拖垮會話清單。
      return null;
    }
  }

  /// 不連（經本機轉過去的那台登入失效了、使用者主動斷開了）：關掉事件連線、照 `state` 寫狀態。`clear` 時連清單、
  /// 專案、附屬終端一起拿掉（斷開的那台不列它的會話，按「连接」後重新讀；網頁端 useWorkspace.ts 的 disconnected）。
  void idle(Link state, {bool clear = false}) {
    _started = false;
    _generation++;
    _machineTimer?.cancel();
    _usageTimer?.cancel();
    _sentResourceDetail = null;
    _sentUsageTz = null;
    events?.close();
    events = null;
    final changed = link != state || (clear && (sessions.isNotEmpty || projects.isNotEmpty || shells.isNotEmpty));
    link = state;
    linkReason = null;
    if (clear) {
      _cancelAllRemovingPolls();
      sessions = const [];
      projects = const [];
      teams = const [];
      shells = const {};
      remoteSnapshots.value = null;
      removingProjects.clear();
      _prCache.clear();
      _histories.clear();
      _knownSessionIds.clear();
      loaded = false;
      projectsLoaded = false;
    }
    if (changed) notifyListeners();
  }

  /// 照一次批次處理的結果先改好清單（事件斷線時要等一會兒才更新）：刪除的拿掉，隱藏、取消隱藏的換上隱藏的時間
  /// （網頁端 App.tsx 的 actions.batch）。
  void settle(String action, Set<String> done, int now) {
    if (!sessions.any((item) => done.contains(item.id))) return;
    if (action == 'delete') {
      for (final id in done) {
        _histories.remove(id);
        _knownSessionIds.remove(id);
      }
      sessions = [
        for (final item in sessions)
          if (!done.contains(item.id)) item,
      ];
    } else if (action == 'hide' || action == 'unhide') {
      final hiding = action == 'hide';
      sessions = [
        for (final item in sessions)
          done.contains(item.id) ? item.copyWith(hiddenAt: hiding ? now : null, clearHiddenAt: !hiding) : item,
      ];
    } else {
      return;
    }
    notifyListeners();
  }

  /// 在這台開一個會話（POST /sessions）。開好的會話也會從事件連線推來；先放進清單，畫面不必等。
  /// [worktree]：在新的 git worktree 裡工作（`base` 省略時用主工作目錄目前的分支）；[replaces]：接續的那段對話
  /// 以前在 Tap-Code 開過時，新的執行取代舊的那一筆；[compare]：同時做幾個方案的哪一組、第幾個（後端的
  /// storage::Compare）；[profile]：用設定 → Agent 的哪一組配置（省略時用預設的）。
  /// [onPoolPresync]：在已取得的副本開會話時，後端開始前檢查來源的結果（見 [PoolPresync]）。
  Future<Session> createSession({
    String? projectId,
    String? replicaId,
    required String agent,
    List<String> args = const [],
    ({String name, String? base})? worktree,
    String? replaces,
    Map<String, Object>? compare,
    String? profile,
    int? contextWindow,
    String? initialPrompt,
    // 其他欄位照原樣帶上（派工、順便問的 `origin`、`aside`、`name`，交叉審查的 `reviewOf`）。
    Map<String, Object?> extra = const {},
    PoolArchiveConfirm? archiveConfirm,
    String? idempotencyKey,
    void Function(PoolPresync presync)? onPoolPresync,
    void Function(PoolArchiveReport archived)? onPoolArchived,
  }) async {
    final useReplica = replicaId != null && replicaId.isNotEmpty;
    assert(useReplica || (projectId != null && projectId.isNotEmpty));
    final body = <String, Object?>{
      ...extra,
      if (useReplica) 'replicaId': replicaId else 'projectId': projectId!,
      'agent': agent,
      'args': args,
      if (!useReplica && worktree != null)
        'worktree': {'name': worktree.name, if (worktree.base != null) 'base': worktree.base},
      'replaces': ?replaces,
      'compare': ?compare,
      'profile': ?profile,
      if (contextWindow != null && contextWindow > 0) 'contextWindow': contextWindow,
      if (initialPrompt != null && initialPrompt.isNotEmpty) 'initialPrompt': initialPrompt,
      if (useReplica && archiveConfirm != null) 'archiveConfirm': archiveConfirm.toJson(),
      if (useReplica && idempotencyKey != null && idempotencyKey.isNotEmpty) 'idempotencyKey': idempotencyKey,
    };
    final withWorktree = !useReplica && worktree != null;
    final beforeIds = withWorktree ? {for (final item in sessions) item.id} : const <String>{};
    final startedAtMs = withWorktree ? DateTime.now().millisecondsSinceEpoch : 0;
    final Map<String, dynamic> json;
    if (useReplica) {
      json = await api.post<Map<String, dynamic>>('/sessions', body, poolCloneTimeout);
    } else if (withWorktree) {
      try {
        json = await api.post<Map<String, dynamic>>('/sessions', body, worktreeCreateTimeout);
      } catch (error) {
        if (!isWorktreeCreateIndeterminateError(error)) rethrow;
        var reloaded = false;
        try {
          final list = await api.get<List<dynamic>>('/sessions');
          reloaded = true;
          if (!_disposed) {
            _applySessions([for (final item in list) Session.fromJson((item as Map).cast())]);
            loaded = true;
            notifyListeners();
          }
        } catch (_) {
          // 重新讀取也失敗時，仍先看事件連線是否已推入該會話；若也沒有，原樣拋出原本的連線錯誤。
        }
        final adopted = findAdoptedWorktreeSession(
          sessions,
          projectId: projectId!,
          worktreeName: worktree.name,
          existingIds: beforeIds,
          startedAtMs: startedAtMs,
        );
        if (adopted != null) return adopted;
        if (!reloaded) rethrow;
        throw const WorktreeCreatePendingException();
      }
    } else {
      json = await api.post<Map<String, dynamic>>('/sessions', body);
    }
    final session = _adoptOne(Session.fromJson(json));
    _knownSessionIds.add(session.id);
    if (!sessions.any((item) => item.id == session.id)) {
      sessions = [session, ...sessions];
      notifyListeners();
    }
    if (useReplica) {
      unawaited(reloadProjects());
      if (PoolPresync.tryParse(json['poolPresync']) case final presync?) onPoolPresync?.call(presync);
      if (PoolArchiveReport.tryParse(json) case final archived?) onPoolArchived?.call(archived);
    }
    return session;
  }

  /// 休眠指定會話以釋放記憶體（終止底層 CLI 程序，保留原專案／置頂位置供之後直接發訊息自動喚醒）。
  Future<void> hibernateSession(String id) async {
    await api.post<Object?>('/sessions/${Uri.encodeComponent(id)}/terminate', const {'hibernate': true});
    final index = sessions.indexWhere((item) => item.id == id);
    if (index != -1 && !_disposed) {
      final current = sessions[index];
      final updated = current.copyWith(status: 'exited', hibernated: true);
      sessions = [...sessions.sublist(0, index), _adoptOne(updated), ...sessions.sublist(index + 1)];
      notifyListeners();
    }
  }

  /// 先把重新連接換上的新會話放進清單，不等事件連線推來（網頁端的 adoptSession）。事件連線多半已經先送來這一筆：
  /// 那一份帶著主題、活動這些執行中才有的欄位，接口傳回的只是存著的資料，換掉的話標題會變回「未命名对话」，所以
  /// 已經有了就留著它。照樣通知：接替的那段要照「這台按的」再判斷一次，提示一聲。
  void addSession(Session session) {
    _knownSessionIds.add(session.id);
    if (!sessions.any((item) => item.id == session.id)) sessions = [_adoptOne(session), ...sessions];
    notifyListeners();
  }

  /// 接收由主導端 `POST /pool/execute` 在此中轉／遠端內核上剛啟動的會話，立即注入清單並補齊首屏專案目錄。
  void acceptLaunchedSession(Session session, {Project? project}) {
    final adopted = _adoptOne(session);
    _knownSessionIds.add(adopted.id);
    if (project != null && project.id.isNotEmpty && !projects.any((p) => p.id == project.id)) {
      projects = [
        ...projects,
        ..._adoptProjects([project]),
      ];
    }
    final index = sessions.indexWhere((item) => item.id == adopted.id);
    if (index < 0) {
      sessions = [adopted, ...sessions];
    } else {
      final existing = sessions[index];
      sessions = [
        ...sessions.sublist(0, index),
        existing.copyWith(
          ownerBackendId: adopted.ownerBackendId,
          ownerProjectId: adopted.ownerProjectId,
          poolShareId: adopted.poolShareId,
          poolReplicaId: adopted.poolReplicaId,
        ),
        ...sessions.sublist(index + 1),
      ];
    }
    notifyListeners();
    if (!_disposed) {
      unawaited(reloadProjects());
    }
  }

  /// 在這台新增一個項目目錄（POST /projects）。新的清單也會從事件連線推來；先放進清單，畫面不必等。
  Future<Project> createProject({required String name, required String path}) async {
    final json = await api.post<Map<String, dynamic>>('/projects', {'name': name, 'path': path});
    final project = _adoptProjects([Project.fromJson(json)]).first;
    if (!projects.any((item) => item.id == project.id)) {
      projects = [...projects, project];
      notifyListeners();
    }
    return project;
  }

  var _projectsReloadFailed = false;

  /// 重讀項目清單（會話欄改名、移除項目之後；新的清單也會從事件連線推來，網頁端的 reloadProjects）。
  Future<void> reloadProjects() async {
    _projectsReloadFailed = false;
    try {
      final list = await api.get<List<dynamic>>('/projects');
      if (_disposed) return;
      projects = _adoptProjects([for (final item in list) Project.fromJson((item as Map).cast())]);
      projectsLoaded = true;
      notifyListeners();
      _checkRemovingPolls();
    } on ApiError {
      // 連不上：事件連線會自己重連、推來新的清單。
      _projectsReloadFailed = true;
    }
  }

  /// 重讀項目清單並確認指定項目確實已不在清單中；重讀失敗、尚未載入或項目仍在時傳回 `false`。
  Future<bool> confirmProjectGone(String projectId) async {
    await reloadProjects();
    return !_disposed && !_projectsReloadFailed && projectsLoaded && !projects.any((item) => item.id == projectId);
  }

  /// 重讀一次清單（下拉、從背景回來）。
  Future<void> refresh() async {
    try {
      final list = await api.get<List<dynamic>>('/sessions');
      _applySessions([for (final item in list) Session.fromJson((item as Map).cast())]);
      loaded = true;
      notifyListeners();
    } on ApiError {
      // 連不上：事件連線會自己重連，狀態寫在連線那裡。
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _started = false;
    _generation++;
    _cancelAllRemovingPolls();
    _machineTimer?.cancel();
    _usageTimer?.cancel();
    events?.close();
    // 自己取得的連線層一併關掉（預設實作是共用的，關閉什麼都不做）。
    if (_own case final own?) unawaited(SocketClosures.track(own.close()));
    quota.dispose();
    machine.dispose();
    memoryGuardIncidents.dispose();
    memoryGuardState.dispose();
    machineDetail.dispose();
    remoteSnapshots.dispose();
    usageToday.dispose();
    _histories.clear();
    _knownSessionIds.clear();
    super.dispose();
  }
}

/// 目前選擇的根伺服器，加上由它轉發的其他伺服器。其餘已保存的直連憑據不建立工作區。
class Workspace extends ChangeNotifier {
  Workspace(this.servers) {
    servers.addListener(_sync);
    _sync();
  }

  final Servers servers;
  final _spaces = <String, ServerSpace>{};

  /// 即時收到的記憶體保護事故事件（僅由 WS `memory-guard` 觸發，不含初始快照，供工作區彈出頁內提示）。
  final memoryGuardLive = ValueNotifier<({int seq, MemoryGuardIncident incident})?>(null);
  var _memoryGuardLiveSeq = 0;

  /// 送出即時記憶體保護事故通知（同時供單元與元件測試直接注入）。
  void emitMemoryGuardLive(MemoryGuardIncident incident) {
    if (_disposed) return;
    memoryGuardLive.value = (seq: ++_memoryGuardLiveSeq, incident: incident);
  }

  /// 收掉了：還在路上的「服务器」清單回來時不再處理（見 ServerSpace 的 `disposed`）。
  var _disposed = false;

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  /// 目前選擇的根伺服器空間（本機主導端）。不命名為 `local` 以避免與既有測試子類別的 `local` 欄位衝突。
  ServerSpace? get hostSpace => _host ?? spaces.firstOrNull;

  /// 依 `serverId`（中轉伺服器的 `relay` ID，或 `null` 表示本機根伺服器）尋找對應的 `ServerSpace`（含因閒置暫時斷開的中轉空間）。
  ServerSpace? spaceForServer(String? serverId) {
    if (serverId == null || serverId.isEmpty) return hostSpace;
    for (final space in relays) {
      if (space.relay == serverId || space.server.id == serverId) return space;
    }
    for (final space in spaces) {
      if (space.group == serverId || space.server.id == serverId) return space;
    }
    return null;
  }

  /// 若目標中轉伺服器僅因連續閒置（未打開會話）被自動斷開，在使用者選擇其作為執行位置或操作其同步時透明喚醒，免去手動點擊「连接」。
  Future<ServerSpace?> wakeRelayIfIdle(String serverId) async {
    final space = spaceForServer(serverId);
    if (space != null && isIdleDisconnected(space.remote)) {
      try {
        await setConnection(serverId, true);
      } catch (_) {
        // 後端已支援按需自動喚醒時，即便此請求暫時失敗亦不阻斷後續業務請求。
      }
      return spaceForServer(serverId);
    }
    return space;
  }

  /// 仅目前选择的根服务器与它自己的中转连线。记住的其他直连服务器不开工作区。
  List<ServerSpace> get spaces => [
    ?_host,
    for (final space in relays)
      if (space.remote?.state != 'disconnected') space,
  ];

  List<ServerSpace> get directs => const [];
  List<ServerSpace> get groups => relays;
  bool get switching => _switching;
  final changingRoot = ValueNotifier(false);
  bool get _switching => changingRoot.value;
  set _switching(bool value) {
    if (!_disposed) changingRoot.value = value;
  }

  String? switchError;
  Future<void> Function()? beforeRootChange;

  Future<void> _closeRoot({Future<void> Function()? unmount}) async {
    await (unmount ?? beforeRootChange)?.call();
    _remoteTimer?.cancel();
    _remoteSoon?.cancel();
    _remoteSoon = null;
    _remoteHost?.remoteSnapshots.removeListener(_onHostServers);
    _remoteHost?.removeListener(_onHostChanged);
    for (final space in [..._spaces.values, ..._relays.values]) {
      space.dispose();
    }
    _spaces.clear();
    _relays.clear();
    await SocketClosures.drain();
    _remoteHost = null;
    _remotes = const [];
    _remotesKnown = false;
  }

  Future<void> _replaceRoot() async {
    _switching = true;
    switchError = null;
    notifyListeners();
    try {
      await _closeRoot();
    } finally {
      _switching = false;
      _sync();
    }
  }

  /// 畫面先卸載所有會話串流，再關根事件連線與中轉，最後才啟動新的根伺服器。
  Future<void> switchTo(String id, {Future<void> Function()? unmount}) async {
    if (_switching || servers.active?.id == id || !servers.list.any((server) => server.id == id)) return;
    _switching = true;
    switchError = null;
    notifyListeners();
    try {
      await _closeRoot(unmount: unmount);
      await servers.select(id);
    } catch (error) {
      switchError = '切换失败：$error';
      rethrow;
    } finally {
      _switching = false;
      _sync();
    }
  }

  void retry() {
    final host = _host;
    if (host == null) return;
    host.idle(Link.connecting, clear: true);
    unawaited(host.start());
    unawaited(_readRemotes());
  }

  /// 網頁端登入失效時回到登入頁；原生 App 保留目前選擇與憑據，可重新登入或明確切換。
  void Function(Server server)? onUnauthorized;

  void _denied(ServerSpace space) {
    if (directConnect || space.direct) {
      space.idle(Link.denied);
    } else {
      onUnauthorized?.call(space.server);
    }
  }

  void _sync() {
    if (_disposed || _switching) return;
    final server = servers.active;
    if (_spaces.values.any(
      (space) =>
          server?.id != space.server.id ||
          server?.token != space.server.token ||
          server?.address != space.server.address ||
          server?.connectAddress != space.server.connectAddress ||
          server?.activeRouteKey != space.server.activeRouteKey ||
          server?.activeRoute != space.server.activeRoute,
    )) {
      // 移除目前根或重新登入更換憑據，同樣先卸載與關閉，不能繞過側欄切換使用的屏障。
      unawaited(_replaceRoot());
      return;
    }
    if (server != null) {
      var space = _spaces[server.id];
      if (space == null) {
        space = ServerSpace(server, onUnauthorized: _denied, onMemoryGuardLive: emitMemoryGuardLive)
          ..addListener(notifyListeners);
        _spaces[server.id] = space;
      }
      space.server = server;
    }
    _watchRemotes();
    final host = _host;
    if (host != null && !host.started && host.link != Link.denied) unawaited(host.start());
    _syncRelays();
    notifyListeners();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 連上的其他伺服器（設定的「服务器」）：本機後端的清單隔一會兒讀一次（網頁端 useWorkspace.ts 的 serverList：30 秒內
  // 算新的、每 60 秒重讀），每台一份工作區，經本機後端轉過去。

  /// 讀「服务器」清單的根伺服器，即目前選擇的那一台。
  ServerSpace? get _host => _spaces[servers.active?.id];

  /// 本機的「服务器」清單（還在添加的不算），照設定裡的順序。
  List<RemoteServer> _remotes = const [];
  final _relays = <String, ServerSpace>{};
  Timer? _remoteTimer;
  Timer? _remoteSoon;
  ServerSpace? _remoteHost;

  /// 上次讀到清單的時間；讀過一次（成功或失敗）才算知道有哪幾台。
  int _remoteAt = 0;
  var _remotesKnown = false;

  /// 本機連上的其他伺服器，各一份工作區（會話欄各成一組），照設定裡的順序，含主動斷開、登入失效的。同一台也直接
  /// 連接了的不列（見 [_same]）。
  List<ServerSpace> get relays => [
    for (final remote in _remotes)
      if (_relays[remote.id] case final space? when !_same(remote, space)) space,
  ];

  /// 本機清單裡的這一台，這台裝置也直接連接了（同一個網址，或那台的 /info 是同一個 backendId）：只列直接的那一份，
  /// 會話不重複。本機後端的清單不帶 backendId，所以網址不同（同一台的兩個網址）時要等那台的 /info 讀到才認得出來。
  bool _same(RemoteServer remote, ServerSpace space) {
    final url = remote.url.replaceFirst(RegExp(r'/+$'), '').toLowerCase();
    final id = space.info?.backendId ?? '';
    final server = servers.active;
    return server != null && (server.address == url || (id.isNotEmpty && server.id == id));
  }

  /// 目前根與中轉伺服器都讀到清單或確認連不上，才判斷上次會話是否仍存在。
  bool get settled {
    final host = _host;
    return !_switching &&
        host != null &&
        host.settled &&
        (_remotesKnown || (!host.loaded && host.settled)) &&
        relays.every((space) => space.settled);
  }

  void _watchRemotes() {
    final host = _host;
    if (host == _remoteHost) return;
    _remoteHost?.remoteSnapshots.removeListener(_onHostServers);
    _remoteHost?.removeListener(_onHostChanged);
    _remoteHost = host;
    _remoteTimer?.cancel();
    _remoteTimer = null;
    _remotes = const [];
    _remotesKnown = false;
    _syncRelays();
    if (host == null) return;
    host.remoteSnapshots.addListener(_onHostServers);
    host.addListener(_onHostChanged);
    if (host.remoteSnapshots.value != null) {
      _onHostServers();
    } else {
      _readRemotes();
      if (!host.wsServers) {
        _remoteTimer = Timer.periodic(const Duration(seconds: 60), (_) => _readRemotes());
      }
    }
  }

  void _onHostChanged() {
    final host = _remoteHost;
    if (_disposed || host == null || host != _host) return;
    if (host.wsServers) {
      _remoteTimer?.cancel();
      _remoteTimer = null;
    }
  }

  void _onHostServers() {
    final host = _remoteHost;
    if (_disposed || host == null || host != _host) return;
    final list = host.remoteSnapshots.value;
    if (list == null) return;
    _remoteTimer?.cancel();
    _remoteTimer = null;
    _remotes = [
      for (final server in list)
        if (server.state != 'pairing') server,
    ];
    _remoteAt = DateTime.now().millisecondsSinceEpoch;
    _remotesKnown = true;
    _syncRelays();
    notifyListeners();
  }

  /// 重讀「服务器」清單（添加、移除、重新連接、斷開都在本機後端，其他裝置也可能改）。
  Future<void> _readRemotes() async {
    final host = _host;
    if (host == null) return;
    try {
      final list = await host.api.get<List<dynamic>>('/servers');
      // 等清單時整個工作區收掉了：不再開轉發的工作區（開了就沒人收）、不再通知。
      if (_disposed || host != _host) return;
      _remotes = [
        for (final item in list)
          if (item is Map) RemoteServer.fromJson(item.cast<String, dynamic>()),
      ]..removeWhere((server) => server.state == 'pairing');
      _remoteAt = DateTime.now().millisecondsSinceEpoch;
    } catch (_) {
      // 舊的後端沒有這個接口、本機連不上：照上一次讀到的。
      if (_disposed || host != _host) return;
    }
    _remotesKnown = true;
    _syncRelays();
    notifyListeners();
  }

  /// 那台出了問題（事件連線說的）：舊後端馬上重讀清單（支援 wsServers 時由事件連線即時推送）。
  void _readRemotesSoon() {
    if (_host?.wsServers == true) return;
    _remoteSoon ??= Timer(const Duration(milliseconds: 300), () {
      _remoteSoon = null;
      _readRemotes();
    });
  }

  /// 照清單開、關各台的工作區：登入失效的不連（等重新連接），主動斷開的不連、不列它的會話，其他的連上；清單裡沒有
  /// 了的收掉。
  void _syncRelays() {
    final host = _host;
    final wanted = {for (final remote in _remotes) remote.id: remote};
    for (final id in [..._relays.keys]) {
      final space = _relays[id]!;
      if (host == null ||
          !wanted.containsKey(id) ||
          space.server.connectAddress != host.server.connectAddress ||
          space.server.token != host.server.token) {
        _relays.remove(id)!.dispose();
      }
    }
    if (host == null) return;
    for (final remote in _remotes) {
      var space = _relays[remote.id];
      if (space == null) {
        space = ServerSpace(
          Server(id: remote.id, name: remote.name, address: host.server.connectAddress, token: host.server.token),
          relay: remote.id,
          // 經本機轉過去：連的是本機那台，用它的連線層。
          transport: host.transport,
          onTrouble: _readRemotesSoon,
          onMemoryGuardLive: emitMemoryGuardLive,
        )..addListener(notifyListeners);
        _relays[remote.id] = space;
      }
      space.remote = remote;
      // 同一台也直接連接了：這一份不連（會話照直接的那一份列）。
      if (_same(remote, space)) {
        if (space.started) space.idle(Link.connecting, clear: true);
        continue;
      }
      switch (remote.state) {
        case 'unauthorized':
          space.idle(Link.denied);
        case 'disconnected':
          space.idle(Link.disconnected, clear: true);
        default:
          space.start();
      }
    }
  }

  /// 重讀「服务器」清單（設定的「服务器」裡添加、移除、改名、重新連接之後）。
  Future<void> reloadServers() => _readRemotes();

  /// 主動斷開或重新連上中轉伺服器，由目前根後端處理，再重讀清單。
  Future<void> setConnection(String server, bool connected) async {
    final host = _host;
    if (host == null) return;
    await host.api.put<Object?>('/servers/${Uri.encodeComponent(server)}/connection', {'connected': connected});
    await _readRemotes();
  }

  /// 所有的會話與團隊（各台合併）。
  List<Session> get sessions => [for (final space in spaces) ...space.sessions];
  List<Project> get projects => [for (final space in spaces) ...space.projects];
  List<TeamSummary> get teams => [for (final space in spaces) ...space.teams];

  bool isProjectRemoving(String projectId) => spaces.any((space) => space.isProjectRemoving(projectId));

  /// 檢查某個會話所屬的項目是否正在移除或已被移除。
  bool isSessionProjectUnavailable(Session session) {
    final space = spaceOf(session.id);
    if (space != null) return space.isProjectUnavailable(session.projectId);
    if (isProjectRemoving(session.projectId)) return true;
    final anyLoaded = spaces.any((s) => s.projectsLoaded);
    return anyLoaded && !projects.any((p) => p.id == session.projectId);
  }

  /// 會話屬於哪一台。
  ServerSpace? spaceOf(String sessionId) {
    for (final space in spaces) {
      if (space.sessions.any((session) => session.id == sessionId)) return space;
    }
    return null;
  }

  /// 團隊屬於哪一台伺服器。
  ServerSpace? spaceOfTeam(String teamId) {
    for (final space in spaces) {
      if (space.teams.any((team) => team.id == teamId)) return space;
    }
    return null;
  }

  TeamSummary? team(String id) {
    for (final space in spaces) {
      for (final item in space.teams) {
        if (item.id == id) return item;
      }
    }
    return null;
  }

  Map<String, TeamSessionInfo>? _teamIndexCache;
  List<(ServerSpace, int, List<TeamSummary>)> _teamIndexKey = const [];

  /// 嚴格單向血緣的團隊會話索引：依各伺服器的結構修訂號與 `teams` 清單參照快取，避免 20Hz 輸出時間戳更新反覆重算。
  Map<String, TeamSessionInfo> get teamIndex {
    final currentSpaces = spaces;
    final cached = _teamIndexCache;
    if (cached != null && currentSpaces.length == _teamIndexKey.length) {
      var same = true;
      for (var i = 0; i < currentSpaces.length; i++) {
        final space = currentSpaces[i];
        final prev = _teamIndexKey[i];
        if (!identical(space, prev.$1) || space.structuralRevision != prev.$2 || !identical(space.teams, prev.$3)) {
          same = false;
          break;
        }
      }
      if (same) return cached;
    }
    final next = teamSessionIndex(sessions, teams);
    _teamIndexKey = [for (final space in currentSpaces) (space, space.structuralRevision, space.teams)];
    _teamIndexCache = next;
    return next;
  }

  /// 查出某個原生會話所隸屬的團隊與成員資訊（使用快取的嚴格單向血緣索引）。
  TeamSessionInfo? teamInfoOfSession(String sessionId) => teamIndex[sessionId];

  /// 查出某個原生會話所隸屬的團隊（供原生會話頂部呈現「返回所屬團隊」麵包屑）。
  TeamSummary? teamOfSession(String sessionId) => teamInfoOfSession(sessionId)?.team;

  Session? session(String id) {
    for (final space in spaces) {
      for (final session in space.sessions) {
        if (session.id == id) return session;
      }
    }
    return null;
  }

  /// App 回到前景、到背景：告訴每一台（後端照它決定要不要推送系統通知），回到前景時順便確認連線還活著。正在看的
  /// 會話只報給它所在的那台（網頁端 workspaceEvents.ts 的 report）。回到前景時「服务器」清單 30 秒前讀的就重讀。
  void foreground(bool visible, {String? viewing}) {
    for (final space in spaces) {
      final here = viewing == null || viewing.isEmpty || space.sessions.any((session) => session.id == viewing);
      space.events?.report(visible: visible, viewing: here ? viewing : '');
      if (visible) space.events?.wake();
    }
    if (visible && _host != null && !_host!.wsServers && DateTime.now().millisecondsSinceEpoch - _remoteAt > 30000) {
      _readRemotes();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    servers.removeListener(_sync);
    _remoteHost?.remoteSnapshots.removeListener(_onHostServers);
    _remoteHost?.removeListener(_onHostChanged);
    changingRoot.dispose();
    memoryGuardLive.dispose();
    _remoteTimer?.cancel();
    _remoteSoon?.cancel();
    for (final space in [..._spaces.values, ..._relays.values]) {
      space.dispose();
    }
    super.dispose();
  }
}
