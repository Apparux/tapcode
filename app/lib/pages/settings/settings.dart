// 設定。對應 web/src/Settings.tsx：兩層分類。手機上從右推入一頁，先列出分類與目前的值，點進去推入那一類（標題列左邊
// 寫著上一層、右邊關閉，往右滑回上一層）；電腦上是一個寬的對話框，左邊是分類清單（可搜尋），右邊是那一類的設定。
// 最上面選伺服器（連上了其他伺服器才有，web/src/SettingsServer.tsx）：Agent、对话解析、执行机器、关于与更新、日志
// 換成那台的，其他類停用。
// 改了就存，沒有「保存」：外觀、輸入這些這台裝置的偏好改了馬上寫進偏好（lib/logic/settings_draft.dart 列出是哪幾項），
// 插件設定頁與 CLI 的設定各自改了就存、狀態寫在頁頭；伺服器、裝置與憑據的設定是操作，按了就做。
// 分類的名稱、搜尋與摘要在 lib/logic/settings_nav.dart，共用的列與分組在 parts.dart，各類的頁在同一個資料夾。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/events.dart' show Link;
import '../../api/models.dart' show Session;
import '../../logic/agent_kinds.dart' show isShell;
import '../../logic/agent_launch.dart' show staleSessions;
import '../../logic/backend_info.dart';
import '../../logic/compat.dart';
import '../../logic/local_service.dart' show isLocalLanAccessEnabled;
import '../../logic/notify_channels.dart';
import '../../logic/pool.dart' show PoolReplica;
import '../../logic/servers.dart';
import '../../logic/settings_draft.dart';
import '../../logic/settings_nav.dart';
import '../../logic/team.dart' show TeamSummary;
import '../../logic/themes.dart' show ThemeList, installedThemes, themeName;
import '../../logic/update.dart' show ClientRelease, clientNewerBrief;
import '../../platform/page.dart' as page;
import '../../platform/platform.dart' show isWebApp;
import '../../state/client_update.dart';
import '../../state/desktop_notices.dart' show DesktopNotices;
import '../../state/direct_client_updater.dart';
import '../../state/member_limits.dart' show supportsMemberLimits;
import '../../state/notice_feeds.dart' show UpdateFeed, nativeClientPlatform, updateFeedOf;
import '../../state/prefs.dart';
import '../../state/self_update.dart';
import '../../state/servers.dart';
import '../../state/themes.dart';
import '../../state/web_update_feed.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/context_menu.dart';
import '../../ui/controls.dart';
import '../../ui/css_lines.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/form.dart' show cssPx, hitOf;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/page_sheet.dart';
import '../../ui/press_fill.dart';
import '../../ui/pull_up.dart';
import '../../ui/sheet.dart';
import '../../ui/status_slot.dart';
import '../../ui/ui_scale.dart';
import '../usage_sheet.dart' show showUsageSheet;
import 'agent_detail.dart' show agentTrail, searchableAgentPages;
import 'appearance_page.dart' show SectionOpener;
import 'parts.dart';
import 'plugin_pages.dart';
import 'sections.dart';
import '../../platform/text_input.dart';
import 'update_page.dart' show clientKind;

/// 各分類的圖示（Settings.tsx 的 ICONS）。
const sectionIcons = <SectionId, TapIcon>{
  SectionId.appearance: TapIcon.palette,
  SectionId.input: TapIcon.keyboard,
  SectionId.notify: TapIcon.bell,
  SectionId.performance: TapIcon.gauge,
  SectionId.localDevice: TapIcon.smartphone,
  SectionId.savedServers: TapIcon.plug,
  SectionId.about: TapIcon.info,
  SectionId.themes: TapIcon.store,
  SectionId.plugins: TapIcon.puzzle,
  SectionId.notifyChannels: TapIcon.bellRing,
  SectionId.agents: TapIcon.bot,
  SectionId.parser: TapIcon.stethoscope,
  SectionId.machine: TapIcon.cpu,
  SectionId.memory: TapIcon.shieldCheck,
  SectionId.sharedFolders: TapIcon.folderTree,
  SectionId.lan: TapIcon.qrCode,
  SectionId.device: TapIcon.keyRound,
  SectionId.servers: TapIcon.network,
  SectionId.connection: TapIcon.locateFixed,
  SectionId.update: TapIcon.cloudDownload,
  SectionId.metrics: TapIcon.activity,
  SectionId.logs: TapIcon.scrollText,
};

/// 四組大區的圖示（與 [SettingCategoryId] 一一對應，避免與所屬小類圖示重複）。
const categoryIcons = <SettingCategoryId, TapIcon>{
  SettingCategoryId.device: TapIcon.monitorSmartphone,
  SettingCategoryId.agent: TapIcon.messagesSquare,
  SettingCategoryId.kernel: TapIcon.server,
  SettingCategoryId.access: TapIcon.globe,
};

/// 選了其他伺服器時換成那台的幾類（SettingsServer.tsx 的 SERVER_SECTIONS）。
const serverSections = {
  SectionId.agents,
  SectionId.parser,
  SectionId.machine,
  SectionId.memory,
  SectionId.sharedFolders,
  SectionId.update,
  SectionId.metrics,
  SectionId.logs,
};
const _directOnly = '仅直接连接可用';

/// 設定開著時共用的東西：工作區（本機與連上的其他伺服器）、偏好、記住的伺服器、最上面選的伺服器、偏好的草稿。
class SettingsController extends ChangeNotifier {
  SettingsController({
    required this.workspace,
    required this.prefs,
    required this.servers,
    required this.touch,
    this.allowDirectConnect = directConnect,
  }) {
    workspace.addListener(notifyListeners);
    servers.addListener(notifyListeners);
    DirectClientUpdater.instance.attach(prefs: prefs, servers: servers);
    if (!isWebApp && nativeClientPlatform() != null) {
      SelfUpdateController.instance.ensureSynced();
    }
    // 主題清單讀到了、裝了或卸載了：第一層的摘要（「默认 · 浅色」「已装 2 个主题」）跟著換。
    _themes = themeStoreOf(localApi)..addListener(notifyListeners);
    loadInfo();
  }

  late final ThemeStore _themes;

  /// 原生版：目前根伺服器的更新摘要（僅供內核狀態同步）；原生用戶端自身新版本一律由 [DirectClientUpdater] 直連 GitHub 判定。
  UpdateFeed? get clientUpdates =>
      nativeClientPlatform() == null ? null : updateFeedOf(localApi, backendId: local.server.id);

  /// 各台的相容摘要：與側欄、頂欄的「有新版本」提示同一套（[knownCompatServersOf]）。
  List<ServerCompatSummary> get knownCompatServers => knownCompatServersOf(workspace);

  bool get _isLocalIncompatible {
    final info = localInfo;
    return info != null &&
        assessServerCompat(
          compat: info.compat,
          protocolVersion: info.protocolVersion,
          coreVersion: info.version,
          isWeb: !allowDirectConnect,
        ).isBlocked;
  }

  /// 原生用戶端直連 GitHub 判定出的新版本提示（依此裝置獨立選擇的用戶端更新頻道）；網頁版或無新版時為 null。
  ClientRelease? get clientRelease {
    if (nativeClientPlatform() == null) return null;
    return DirectClientUpdater.instance.noticeRelease(
      knownServers: knownCompatServers,
      isServerIncompatible: _isLocalIncompatible,
    );
  }

  /// 原生用戶端直連 GitHub 的升級或跨頻道切換提案（含相容回退版，完全不依賴執行內核）。
  ClientOffer? get clientOffer {
    if (nativeClientPlatform() == null) return null;
    return DirectClientUpdater.instance.offerFor(
      targetChannel: prefs.clientUpdateChannel,
      knownServers: knownCompatServers,
      isServerIncompatible: _isLocalIncompatible,
    );
  }

  final Workspace workspace;
  final Prefs prefs;
  final Servers servers;
  final searchFocus = FocusNode();

  /// 觸控為主的裝置（偏好的預設值不同：介面 13、終端 12…）。
  final bool touch;

  /// 是否支援在此裝置保存多台直連伺服器（原生版為 true，網頁版為 false；測試可覆寫）。
  final bool allowDirectConnect;

  List<SettingCategory> get categories => settingCategoriesFor(
    directServers: allowDirectConnect,
    connectionGuidance: connectionGuidance,
    kernelPool: kernelPool,
  );

  /// 目前根伺服器經原網址提供連線引導（`capabilities.connectionGuidance`）：經中轉或附近入口開啟時是 false，「连接方式」
  /// 整類不顯示。
  bool get connectionGuidance => localInfo?.can('connectionGuidance') ?? false;

  /// 目前所選伺服器是否開啟核心池（`capabilities.kernelPool`）：未開啟或舊版後端不顯示「共享文件夹」入口。
  bool get kernelPool => scopedInfo?.can('kernelPool') ?? false;

  var _poolHasConflict = false;

  /// 目前所選伺服器是否存在未處理的核心池寫回衝突（供設定側欄顯示 9px 琥珀圓點）。
  bool get poolHasConflict => _poolHasConflict;

  void setPoolHasConflict(bool hasConflict) {
    if (_poolHasConflict == hasConflict) return;
    _poolHasConflict = hasConflict;
    notifyListeners();
  }

  /// 本機：目前選擇的根伺服器。
  ServerSpace get local => workspace.spaces.first;
  Api get localApi => local.api;

  /// 網頁版：提供這個頁面的執行內核的網頁端更新狀態（與「版本与更新」、側欄、頂欄同一份）；不管理網頁端更新時是 null。
  WebUpdateFeed? get pageWebUpdate =>
      workspaceWebUpdateFeed(localApi, backendId: local.server.id.isNotEmpty ? local.server.id : localInfo?.backendId);

  /// 目前根轉發的其他伺服器，主動斷開的不算（網頁端 useConnectedServers）。
  List<RemoteServer> get _relays => [for (final space in workspace.groups) ?space.remote];
  List<RemoteServer> get connected => _relays.where((item) => item.state != 'disconnected').toList();

  String? _picked;
  String? _pickedName;

  /// 最上面選的伺服器（直連是 null）。遠端斷線後仍留在中轉，以免把下一個操作送到直連伺服器。
  String? get viewed => _picked;
  ServerSpace? get _viewedSpace => workspace.groups.where((space) => space.relay == viewed).firstOrNull;
  RemoteServer? get _viewedRelay => _viewedSpace?.remote;
  String? get viewedName => _viewedRelay?.name ?? _pickedName;
  bool get viewingRelay => viewed != null;
  bool get showServerPicker => viewingRelay || connected.isNotEmpty;
  bool canOpen(SectionId id) {
    final target = legacySectionRedirects[id] ?? id;
    if (target == SectionId.connection && (!connectionGuidance || viewingRelay)) return false;
    if (target == SectionId.sharedFolders && !kernelPool) return false;
    if (target == SectionId.themes && viewingRelay) return false;
    if (target == SectionId.servers) return true;
    return !viewingRelay || categoryOf(target).id == SettingCategoryId.device || serverSections.contains(target);
  }

  /// 目前「服务器」大區標頭所對應的伺服器名稱（中轉查看時顯示中轉目標伺服器名稱）。
  String get serverScopeName => resolveServerScopeName(
    viewingRelay: viewingRelay,
    viewedName: viewedName,
    localInfoName: localInfo?.name,
    localHost: localInfo?.host,
    savedServerName: local.server.name,
  );

  String categoryLabelOf(SettingCategory category) => categoryTitle(category, serverName: serverScopeName);

  /// 設定搜尋是否可導向當前所選伺服器的「用量统计 → 模型价格」（舊後端無 `prices` 能力或中轉離線時不提供）。
  bool get canSearchUsagePrices => relayUnavailable == null && (scopedInfo?.can('prices') ?? true);

  String? get relayUnavailable {
    if (!viewingRelay) return null;
    final space = _viewedSpace;
    final remote = space?.remote;
    if (remote == null) return '此中转连接已移除。';
    final listed = switch (remote.state) {
      'disconnected' => remote.error ?? '此中转连接已断开。',
      'offline' => remote.error ?? '无法连接此中转服务器。',
      'unauthorized' => remote.error ?? '此中转连接的登录已失效。',
      _ => null,
    };
    // 轉發的事件連線先收到斷開訊號；清單隨後才會重讀，先停用舊的畫面。
    return listed ??
        switch (space?.link) {
          Link.disconnected => space?.linkReason ?? '此中转连接已断开。',
          Link.offline => space?.linkReason ?? '无法连接此中转服务器。',
          Link.denied => space?.linkReason ?? '此中转连接的登录已失效。',
          _ => null,
        };
  }

  void pick(String? server) {
    if (_picked == server) return;
    final next = connected.where((item) => item.id == server).firstOrNull;
    if (server != null && next == null) return;
    _pickedName = next?.name;
    _picked = next?.id;
    _poolHasConflict = false;
    parserBriefs = null;
    agentUpdates = null;
    if (server != null && !_remote.containsKey(server)) {
      loadInfo(server);
    } else {
      unawaited(_loadBriefs(server));
      if (infoFor(server) case final info?) unawaited(_loadUpdates(server, info));
    }
    notifyListeners();
  }

  /// 到中轉伺服器的請求經目前根轉發（`/api/v1/servers/<那台>/api`）；null 是目前根。
  Api apiFor(String? server) {
    if (server == null) return localApi;
    return workspace.relays.where((space) => space.relay == server).firstOrNull?.api ??
        Api(
          local.server.connectAddress,
          local.server.token,
          '/api/v1/servers/${Uri.encodeComponent(server)}/api',
          local.transport,
        );
  }

  /// 那幾類（Agent、对话解析…）的請求照最上面選的伺服器。
  Api get scopedApi => apiFor(viewed);

  // ---------------------------------------------------------------------------------------------------------------
  // /info：本機的與選了的那台的（讀到之前那幾類寫「正在读取…」）。

  BackendInfo? localInfo;
  String? localError;
  final _remote = <String, BackendInfo>{};
  final _remoteError = <String, String>{};

  BackendInfo? get scopedInfo => infoFor(viewed);

  /// 設定自己還沒問到時沿用工作區讀到的：剛打開就能照功能旗標直接進指定的那一類（手機上第一格就推入，不等 `/info`）。
  BackendInfo? infoFor(String? server) => (server == null ? localInfo : _remote[server]) ?? spaceFor(server)?.info;

  /// 那台的工作區（本機或經本機轉的那台）。
  ServerSpace? spaceFor(String? server) => server == null
      ? local
      : workspace.relays.where((space) => space.relay == server || space.remote?.id == server).firstOrNull;

  /// 那台的會話（設定 → Agent 的「仍在使用旧配置的会话」照它列）。
  List<Session> sessionsFor(String? server) => spaceFor(server)?.sessions ?? const [];

  /// 那台的團隊（「使用此配置」切換正在運行的會話時，分開算團隊成員）。
  List<TeamSummary> teamsFor(String? server) => spaceFor(server)?.teams ?? const [];

  /// 打開清單裡的會話（關掉設定）；沒接上時那幾列按不下。
  void Function(Session session)? onOpenSession;

  /// 從「来自其他执行内核」帶著共享副本進入新會話（關掉設定）。
  void Function(PoolReplica replica)? onNewReplicaSession;

  String? _pendingPoolReplicaId;

  /// 一次性取出待展開的共享副本詳情 ID（由會話狀態列浮層「查看同步详情」帶入）。
  String? takePendingPoolReplicaId() {
    final id = _pendingPoolReplicaId;
    _pendingPoolReplicaId = null;
    return id;
  }

  ({String id, String name, bool conflict})? _pendingPoolShare;

  /// 一次性取出待展開的 A 端共享詳情（由 A 端遠端會話同步浮層「共享详情」或通知帶入）；`conflict` 時有待處理的寫回衝突就
  /// 接著打開處理頁。
  ({String id, String name, bool conflict})? takePendingPoolShare() {
    final share = _pendingPoolShare;
    _pendingPoolShare = null;
    return share;
  }

  /// 清單裡換上（或加上）一個 CLI（agentLaunch.ts 的 withAgent）：已經有的原地換掉（沒給的欄位照舊）；新加的放在其他
  /// 加進來的後面、終端前面（跟後端列出的順序一樣）。
  void putAgent(String? server, Map<String, dynamic> agent) {
    final info = infoFor(server);
    if (info == null) return;
    final id = agent['id'];
    final list = info.agents;
    final List<AgentInfo> next;
    if (list.any((item) => item.id == id)) {
      next = [
        for (final item in list) item.id == id ? AgentInfo.fromJson({...item.json, ...agent}) : item,
      ];
    } else {
      final shell = list.indexWhere((item) => isShell(item.id));
      final added = AgentInfo.fromJson(agent);
      next = shell < 0 ? [...list, added] : [...list.sublist(0, shell), added, ...list.sublist(shell)];
    }
    _setAgents(server, info.withAgents(next));
    // 新會話頁照工作區那一份挑預設的配置：一起換上。
    spaceFor(server)?.putAgent(agent);
  }

  void removeAgent(String? server, String id) {
    final info = infoFor(server);
    if (info == null) return;
    _setAgents(
      server,
      info.withAgents([
        for (final item in info.agents)
          if (item.id != id) item,
      ]),
    );
  }

  void _setAgents(String? server, BackendInfo info) {
    if (server == null) {
      localInfo = info;
    } else {
      _remote[server] = info;
    }
    if (!_disposed) notifyListeners();
  }

  String? get scopedError => viewed == null ? localError : _remoteError[viewed];

  Future<void> loadInfo([String? server]) async {
    try {
      final json = await apiFor(server).get<Map<String, dynamic>>('/info');
      final info = BackendInfo.fromJson(json);
      if (server == viewed) {
        unawaited(_loadBriefs(server));
        unawaited(_loadUpdates(server, info));
      }
      if (server == null) {
        localInfo = info;
        localError = null;
        unawaited(loadChannels());
      } else {
        _remote[server] = info;
        _remoteError.remove(server);
      }
    } catch (error) {
      if (server == null) {
        localError = '$error';
      } else {
        _remoteError[server] = '$error';
      }
    }
    if (!_disposed) notifyListeners();
  }

  /// 對話解析的摘要（第一層「对话解析」那一列；後端每 6 小時自動體檢）。
  Future<void> _loadBriefs(String? server) async {
    try {
      final list = await apiFor(server).get<List<dynamic>>('/parsers');
      if (server != viewed || _disposed) return;
      parserBriefs = [
        for (final item in list)
          if (item is Map)
            (
              agent: item['agent'] as String? ?? '',
              version: (item['version'] as num?)?.toInt() ?? 0,
              at: (item['at'] as num?)?.toInt(),
              unknown: [
                for (final kind in item['unknown'] as List? ?? const [])
                  if (kind is Map) kind['name'] as String? ?? '',
              ],
            ),
      ];
      notifyListeners();
    } catch (_) {}
  }

  /// 有新版本的 CLI（第一層 Agent 那一類的摘要寫「可更新：Claude Code 2.1.325」，AgentVersion.tsx 的 useAgentUpdates）：
  /// 後端查得了新版本時，照清單的順序問每個找到的 CLI（後端記著查過的結果一小時，不必點進 Agent 才知道）。
  Future<void> _loadUpdates(String? server, BackendInfo info) async {
    if (!info.can('agentRelease')) return;
    final agents = [
      for (final agent in info.agents)
        if (agent.available && !isShell(agent.id)) agent,
    ];
    final api = apiFor(server);
    final releases = await Future.wait([
      for (final agent in agents)
        api
            .get<Map<String, dynamic>>('/agents/${Uri.encodeComponent(agent.id)}/release')
            .then<Map<String, dynamic>?>((release) => release, onError: (Object _) => null),
    ]);
    if (server != viewed || _disposed) return;
    agentUpdates = [
      for (final (index, agent) in agents.indexed)
        if (releases[index] case {'newer': true, 'latest': final String latest} when latest.isNotEmpty)
          '${agentLabel(agent.id, agent.name)} $latest',
    ];
    notifyListeners();
  }

  /// 換掉本機的資訊（「本机」那一頁改了名稱、圖示）。
  void setLocalInfo(BackendInfo info) {
    localInfo = info;
    notifyListeners();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 這台裝置的偏好（外觀、輸入）：改了馬上寫進偏好。

  /// 保存的值（偏好裡現在的）。
  Object saved(DraftPref key) => switch (key) {
    DraftPref.theme => prefs.theme,
    DraftPref.themeVariants => prefs.themeVariants,
    DraftPref.terminalColors => prefs.terminalColors,
    DraftPref.uiSize => prefs.uiSize(touch: touch),
    DraftPref.uiFont => prefs.uiFont,
    DraftPref.fontWeight => prefs.fontWeight,
    DraftPref.chatSize => prefs.chatSize(touch: touch),
    DraftPref.chatFont => prefs.chatFont,
    DraftPref.chatWidth => prefs.chatWidth,
    DraftPref.fontSize => prefs.terminalFontSize(touch: touch),
    DraftPref.monoFont => prefs.monoFont(touch: touch),
    DraftPref.shellDock => prefs.shellDock,
    DraftPref.enterSends => prefs.enterSends(touch: touch),
    DraftPref.keybar => prefs.keybar(touch: touch),
    DraftPref.mascots => prefs.mascots,
    DraftPref.weave => prefs.weave,
    DraftPref.weaveCloth => prefs.weaveCloth,
  };

  /// 頁面上顯示的值。
  T value<T extends Object>(DraftPref key) => saved(key) as T;

  void _applyPref(DraftPref key, Object value) {
    switch (key) {
      case DraftPref.theme:
        prefs.theme = value as String;
      case DraftPref.themeVariants:
        prefs.themeVariants = (value as Map).cast<String, String>();
      case DraftPref.terminalColors:
        prefs.terminalColors = (value as Map).cast<String, bool>();
      case DraftPref.uiSize:
        prefs.uiSizeValue = value as int;
      case DraftPref.uiFont:
        prefs.uiFont = value as String;
      case DraftPref.fontWeight:
        prefs.fontWeight = value as String;
      case DraftPref.chatSize:
        prefs.chatSizeValue = value as int;
      case DraftPref.chatFont:
        prefs.chatFont = value as String;
      case DraftPref.chatWidth:
        prefs.chatWidth = value as String;
      case DraftPref.fontSize:
        prefs.terminalFontSizeValue = value as int;
      case DraftPref.monoFont:
        prefs.monoFontValue = value as String;
      case DraftPref.shellDock:
        prefs.shellDock = value as String;
      case DraftPref.enterSends:
        prefs.enterSendsValue = value as bool;
      case DraftPref.keybar:
        prefs.keybarValue = value as bool;
      case DraftPref.mascots:
        prefs.mascots = value as bool;
      case DraftPref.weave:
        prefs.weave = value as bool;
      case DraftPref.weaveCloth:
        prefs.weaveCloth = value as bool;
    }
  }

  /// 改一項偏好，馬上生效（跟現在的一樣就不動）。
  void stage(DraftPref key, Object value) {
    if (sameDraft(value, saved(key))) return;
    _applyPref(key, value);
    notifyListeners();
  }

  /// 設定搜尋命中後的目標項 id 與序號（用於自動捲動與 1.5 秒柔和閃亮高亮）。
  String? _highlightId;
  int _highlightSeq = 0;
  Timer? _highlightTimer;
  String? get highlightId => _highlightId;
  int get highlightSeq => _highlightSeq;

  /// 觸發長頁定位與 1.5 秒 `c.brandSoft` 高亮。
  void highlightItem(String? id) {
    _highlightTimer?.cancel();
    _highlightId = id;
    if (id == null) {
      if (!_disposed) notifyListeners();
      return;
    }
    _highlightSeq++;
    _highlightTimer = Timer(const Duration(milliseconds: 1500), () {
      if (_disposed || _highlightId != id) return;
      _highlightId = null;
      notifyListeners();
    });
    if (!_disposed) notifyListeners();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 第一層的摘要（Settings.tsx 的 summarize 那一段）。各頁讀到的東西（對話解析的體檢、CLI 的新版本、主題與插件的
  // 數量）由各頁放進來。

  List<ParserBrief>? parserBriefs;
  List<String>? agentUpdates;

  /// 通知渠道（本機後端的，設定 → 通知；第一層「通知」的摘要與通知頁共用這一份，網頁端是同一個查詢的快取）：讀到之前是
  /// null，[channelsError] 是讀不到的原因。後端舊的沒有這項時不讀。
  List<NotifyChannel>? notifyChannels;
  String? channelsError;

  Future<void> loadChannels() async {
    if (localInfo?.can('notifyChannels') != true) return;
    try {
      final body = await localApi.get<Map<String, dynamic>>('/push/channels');
      notifyChannels = [
        for (final item in body['channels'] as List? ?? const [])
          if (item is Map) NotifyChannel.fromJson(item.cast<String, dynamic>()),
      ];
      channelsError = null;
    } catch (error) {
      channelsError = '$error';
    }
    if (!_disposed) notifyListeners();
  }

  /// 套用事件連線推送的最新通知渠道清單。
  void applyChannels(List<NotifyChannel> list) {
    notifyChannels = list;
    channelsError = null;
    if (!_disposed) notifyListeners();
  }

  /// 存好、加好的那一個換進清單（網頁端的 setQueryData）；[removed] 是刪掉的。
  void putChannel(NotifyChannel channel, {bool removed = false}) {
    final list = [...?notifyChannels];
    final index = list.indexWhere((item) => item.id == channel.id);
    if (removed) {
      if (index >= 0) list.removeAt(index);
    } else if (index >= 0) {
      list[index] = channel;
    } else {
      list.add(channel);
    }
    notifyChannels = list;
    if (!_disposed) notifyListeners();
  }

  void note(VoidCallback change) {
    change();
    notifyListeners();
  }

  /// 本機的主題清單（主题商店、外观與第一層的摘要共用；讀到之前照這台裝置上次記下的）。
  ThemeStore get themes => themeStoreOf(localApi);
  ThemeList? get themeList => themes.list ?? ThemeHost.shared.list;

  Map<SectionId, List<String>> get summaryParts {
    final info = scopedInfo;
    final list = themeList;
    final plugins = pluginSummary(this);
    final listenAddr = (localInfo?.listenAddress ?? local.info?.listenAddress ?? '').trim();
    final lanSummary = listenAddr.isEmpty
        ? null
        : isLocalLanAccessEnabled(listenAddr, running: true)
        ? '对外监听 $listenAddr'
        : '仅本机 $listenAddr';
    final state = SummaryState(
      servers: workspace.groups.length,
      savedServers: allowDirectConnect ? servers.list.length : null,
      lanSummary: lanSummary,
      prefs: SummaryPrefs(
        uiSize: prefs.uiSize(touch: touch),
        chatSize: prefs.chatSize(touch: touch),
        fontSize: prefs.terminalFontSize(touch: touch),
        enterSends: prefs.enterSends(touch: touch),
        keybar: prefs.keybar(touch: touch),
        notify: prefs.notify,
        gpu: false,
        virtualList: false,
      ),
      gpu: GpuState.off,
      remembered: servers.remembered(local.server.id),
      themeName: themeName(prefs.theme, list, prefs.themeVariants),
      themesInstalled: installedThemes(list).length,
      pluginsInstalled: plugins.installed,
      pluginPages: plugins.pages,
      pluginsPaused: plugins.paused,
      // 網頁版照這個瀏覽器（頁面關著時不能推送的不能打開，算成不支持，見 notify_setting.dart）。
      notice: isWebApp
          ? (
              supported: page.notificationsSupported && page.pushUnavailable() == null,
              permission: page.notificationPermission,
              push: page.pushUnavailable() == null,
              app: false,
            )
          : (supported: false, permission: 'denied', push: false, app: false),
      host: info?.host,
      agents: [
        for (final agent in info?.agents ?? const <AgentInfo>[])
          (id: agent.id, available: agent.available, name: agent.name),
      ],
      user: info?.user,
      version: info?.version,
      versionChannel: info?.compat.channel,
      // 還在用舊的 Agent 設定、要重新連接才生效的執行中會話（Settings.tsx 的 reconnect）。
      reconnect: staleSessions(sessionsFor(viewed)).length,
      updates: agentUpdates,
      parsers: parserBriefs,
      client: clientKind(),
    );
    final parts = summarize(state);
    return {
      ...parts,
      // 原生版的客户端有待繼續安裝或新版本：「版本与更新」底下接著寫；網頁版有待刷新或獨立更新時一併提示。
      if (!isWebApp && SelfUpdateController.instance.hasPendingInstall)
        SectionId.update: [...?parts[SectionId.update], '继续安装']
      else if (clientRelease case final release?)
        SectionId.update: [...?parts[SectionId.update], clientNewerBrief(release)]
      else if (DirectClientUpdater.instance.setupNotice case final notice?)
        SectionId.update: [...?parts[SectionId.update], notice]
      else if (isWebApp && (ClientUpdate.instance.ready || (pageWebUpdate?.hasUpdateNotice ?? false)))
        SectionId.update: [...?parts[SectionId.update], '网页客户端可更新'],
      SectionId.performance: prefs.performanceMonitor
          ? [prefs.compactPerformanceMonitor ? '仅显示 FPS' : '显示性能监看']
          : const ['未开启帧率监看'],
      SectionId.metrics: const ['延迟与资源占用'],
      SectionId.notify: isWebApp
          ? (parts[SectionId.notify] ?? const ['未开启'])
          : DesktopNotices.instance.supported
          ? [
              switch (DesktopNotices.instance.permission) {
                'denied' => '未获得通知权限',
                'granted' when prefs.notify => '已开启',
                _ => '未开启',
              },
            ]
          : const ['此客户端不显示系统通知'],
      SectionId.notifyChannels: localInfo?.can('notifyChannels') == true
          ? [
              switch (notifyChannels) {
                final list? => channelsSummary(list) ?? '尚未添加',
                null => 'Bark 与 Webhook',
              },
            ]
          : const ['CLI 提醒'],
    };
  }

  /// 設定開著時各頁共用、跟著設定一起收掉的東西（設定 → Agent 每個 CLI 一份的 AgentScope）。
  final extras = <Object, ChangeNotifier>{};

  var _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    for (final extra in extras.values) {
      extra.dispose();
    }
    extras.clear();
    searchFocus.dispose();
    _highlightTimer?.cancel();
    workspace.removeListener(notifyListeners);
    _themes.removeListener(notifyListeners);
    servers.removeListener(notifyListeners);
    super.dispose();
  }
}

/// 原生版：直連 GitHub 用戶端更新狀態變更時重畫（[SettingsController.clientRelease]）。
/// 網頁版不顯示原生安裝包提示，[builder] 拿到 null。
class WatchClientRelease extends StatelessWidget {
  const WatchClientRelease({super.key, required this.builder});

  final Widget Function(BuildContext context, ClientRelease? release) builder;

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    if (nativeClientPlatform() == null) {
      if (!isWebApp) return builder(context, null);
      return ListenableBuilder(
        listenable: Listenable.merge([ClientUpdate.instance, ?controller.pageWebUpdate]),
        builder: (context, _) => builder(context, null),
      );
    }
    return ListenableBuilder(
      listenable: Listenable.merge([DirectClientUpdater.instance, SelfUpdateController.instance, controller.prefs]),
      builder: (context, _) => builder(context, controller.clientRelease),
    );
  }
}

/// 原生版：直連 GitHub 用戶端更新狀態變更時重畫，並回傳完整的 [ClientOffer]（含跨頻道切換與相容回退版）。
class WatchClientOffer extends StatelessWidget {
  const WatchClientOffer({super.key, required this.builder});

  final Widget Function(BuildContext context, ClientOffer? offer) builder;

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    if (nativeClientPlatform() == null) return builder(context, null);
    return ListenableBuilder(
      listenable: Listenable.merge([DirectClientUpdater.instance, controller.prefs]),
      builder: (context, _) => builder(context, controller.clientOffer),
    );
  }
}

/// 設定頁裡拿到共用的東西（[SettingsController]）。
class SettingsScope extends InheritedNotifier<SettingsController> {
  const SettingsScope({super.key, required SettingsController controller, required super.child})
    : super(notifier: controller);

  static SettingsController of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SettingsScope>()!.notifier!;

  static SettingsController? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SettingsScope>()?.notifier;

  /// 只拿、不跟著重畫（按鈕裡用）。
  static SettingsController read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<SettingsScope>()!.notifier!;
}

/// 設定搜尋命中後的自動捲動與 1.5 秒柔和閃亮高亮外殼：
/// 命中 [ids] 中任一 id 時，在頁面完成排程後自動 `Scrollable.ensureVisible`，並以 `c.brandSoft` 柔和閃亮高亮 1.5 秒。
class SettingAnchor extends StatefulWidget {
  const SettingAnchor({super.key, required this.ids, required this.child, this.radius});

  final Set<String> ids;
  final Widget child;
  final double? radius;

  @override
  State<SettingAnchor> createState() => _SettingAnchorState();
}

class _SettingAnchorState extends State<SettingAnchor> {
  var _lastSeq = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncHighlight();
  }

  @override
  void didUpdateWidget(covariant SettingAnchor oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncHighlight();
  }

  void _syncHighlight() {
    final controller = SettingsScope.maybeOf(context);
    if (controller == null) return;
    final id = controller.highlightId;
    final seq = controller.highlightSeq;
    if (id != null && widget.ids.contains(id) && _lastSeq != seq) {
      _lastSeq = seq;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        Scrollable.ensureVisible(context, duration: const Duration(milliseconds: 260), curve: tapEase, alignment: 0.2);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.maybeOf(context);
    final active = controller?.highlightId != null && widget.ids.contains(controller!.highlightId);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final r = widget.radius ?? TapSizes.radiusMd * k;
    return AnimatedContainer(
      duration: TapMotion.panel,
      curve: tapEase,
      foregroundDecoration: BoxDecoration(
        color: active ? c.brandSoft : const Color(0x00000000),
        border: Border.all(color: active ? c.brand.withValues(alpha: 0.4) : const Color(0x00000000), width: 1.5 * k),
        borderRadius: BorderRadius.circular(r),
      ),
      child: widget.child,
    );
  }
}

/// 打開設定（會話欄的「设置」）。[section] 直接打開某一類；[server] 是「服务器」裡直接打開的那一台（會話欄那台一組
/// 的「管理服务器…」）；[viewed] 是最上面先選好的那台中轉；[parser] 是「对话解析」裡直接打開的那個 CLI（會話欄底部「有未识别的记录」那一行）。
Future<void> showSettings(
  BuildContext context, {
  required Workspace workspace,
  required Prefs prefs,
  required Servers servers,
  SectionId? section,
  String? targetId,
  String? server,
  String? parser,
  String? viewed,
  String? poolReplicaId,
  ({String id, String name, bool conflict})? poolShare,
  void Function(Session session)? onOpenSession,
  void Function(PoolReplica replica)? onNewReplicaSession,
  ValueChanged<SettingsController>? onReady,
  bool? allowDirectConnect,
}) async {
  if (workspace.spaces.isEmpty) return;
  final effectiveDirect = allowDirectConnect ?? directConnect;
  final root = workspace.spaces.first;
  // 已指定分類時，targetId 就是該分類裡的設定項；只給 targetId 時由下面解析出分類與設定項。
  String? highlightItemId = section == null ? null : targetId;
  if (section == null && targetId != null) {
    final resolved = resolveSettingTarget(
      targetId,
      hasMemoryGuard: root.info?.hasMemoryGuard ?? true,
      hasMemberLimits: root.info == null ? true : supportsMemberLimits(root.info!.capabilities),
      hasPrices: root.capabilities.isEmpty || root.capabilities['prices'] == true,
      directServers: effectiveDirect,
      connectionGuidance: root.capabilities['connectionGuidance'] == true,
      kernelPool: root.capabilities['kernelPool'] == true,
    );
    if (resolved is UsagePricesTarget) {
      await showUsageSheet(context, space: root, scrollToPrices: true);
      return;
    }
    if (resolved is SettingSectionTarget) {
      section = resolved.section;
      highlightItemId = resolved.itemId;
    }
  }
  if (section != null) section = legacySectionRedirects[section] ?? section;
  final controller =
      SettingsController(
          workspace: workspace,
          prefs: prefs,
          servers: servers,
          touch: UiScale.touchOf(context),
          allowDirectConnect: effectiveDirect,
        )
        ..onOpenSession = onOpenSession
        ..onNewReplicaSession = onNewReplicaSession
        .._pendingPoolReplicaId = poolReplicaId
        .._pendingPoolShare = poolShare;
  if (viewed != null) controller.pick(viewed);
  String? initialPlugin;
  if (section == SectionId.plugins && highlightItemId != null) {
    initialPlugin = pluginForSettingItem(controller, highlightItemId);
  }
  if (initialPlugin == null && highlightItemId != null) {
    controller.highlightItem(highlightItemId);
  }
  onReady?.call(controller);
  try {
    if (UiScale.mobileOf(context)) {
      await _openMobile(context, controller, section: section, server: server, parser: parser, plugin: initialPlugin);
    } else {
      final savedTarget = resolveSettingTarget(
        prefs.settingsSection,
        directServers: effectiveDirect,
        connectionGuidance: root.capabilities['connectionGuidance'] == true,
        kernelPool: root.capabilities['kernelPool'] == true,
      );
      final savedSection = savedTarget is SettingSectionTarget ? savedTarget.section : null;
      final first = section ?? savedSection ?? SectionId.appearance;
      await showSheet<void>(
        context,
        title: '设置',
        width: 860,
        height: 680,
        builder: (_) => SettingsScope(
          controller: controller,
          child: _SettingsSplit(initial: first, server: server, parser: parser, plugin: initialPlugin),
        ),
      );
    }
  } finally {
    // 收起的動畫做完才放掉（頁面還在畫時不能 dispose）。
    Future<void>.delayed(const Duration(milliseconds: 400), controller.dispose);
  }
}

// ---------------------------------------------------------------------------------------------------------------------
// 手機：第一層的分類清單，點進去推入那一類。

Future<void> _openMobile(
  BuildContext context,
  SettingsController controller, {
  SectionId? section,
  String? server,
  String? parser,
  String? plugin,
}) {
  final navigator = Navigator.of(context);
  ModalRoute<Object?>? home;
  BuildContext? innerContext;
  final opened = showPageSheet<void>(
    context,
    title: '设置',
    builder: (context) {
      home ??= ModalRoute.of(context);
      innerContext = context;
      return SettingsScope(
        controller: controller,
        child: _MobileHome(
          onClose: () => _closeAll(navigator, () => home),
          onOpen: (id, {String? server, String? plugin, String? agent}) => pushSection(
            context,
            controller,
            id,
            onClose: () => _closeAll(navigator, () => home),
            server: server,
            plugin: plugin,
            agent: agent,
          ),
        ),
      );
    },
  );
  if (section != null) {
    // 直接打開某一類（會話欄的「管理服务器…」）：第一層先在底下，返回時回到分類清單。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final homeContext = innerContext;
      if (homeContext != null && homeContext.mounted) {
        pushSection(
          homeContext,
          controller,
          section,
          onClose: () => _closeAll(navigator, () => home),
          server: server,
          parser: parser,
          plugin: plugin,
        );
      }
    });
  }
  return opened;
}

/// 收起整疊設定：有沒保存的更改時先問（第一層的 PopScope 處理）。
void _closeAll(NavigatorState navigator, ModalRoute<Object?>? Function() home) {
  final route = home();
  if (route == null || !route.isActive) return;
  navigator.popUntil((item) => item == route);
  navigator.maybePop();
}

/// 推入一類（手機）。上一層預設是「设置」；[onClose] 收起整疊。
/// 從一類的頁裡換到另一類（[home] 是設定首頁那一頁）：推入後收掉中間各頁，返回回到設定首頁，跟電腦上左邊換了分類一樣；
/// 主題商店是「外观」的下一層，照樣疊在上面。[agent] 是搜尋直達的 CLI 小頁（「claude/model」）。
Future<void> pushSection(
  BuildContext context,
  SettingsController controller,
  SectionId rawId, {
  required VoidCallback onClose,
  String back = '设置',
  String? server,
  String? parser,
  String? plugin,
  String? agent,
  ModalRoute<Object?>? home,
}) {
  final id = legacySectionRedirects[rawId] ?? rawId;
  if (!controller.canOpen(id)) return Future<void>.value();
  if (id != SectionId.themes && (!controller.viewingRelay || categoryOf(id).id == SettingCategoryId.device)) {
    controller.prefs.settingsSection = id.name;
  }
  final parentOpener = SectionOpener.of(context);
  final homeRoute = home ?? ModalRoute.of(context);
  final replace = home != null && id != SectionId.themes;
  return showPageSheet<void>(
    context,
    title: sections[id]!.label,
    back: back,
    onClose: onClose,
    removeUntil: replace ? (route) => identical(route, home) : null,
    builder: (sectionContext) {
      final sectionRoute = ModalRoute.of(sectionContext);
      return SettingsScope(
        controller: controller,
        child: SettingsLevel(
          onClose: onClose,
          // 「共享文件夹」頁與其子頁已有專屬中轉只讀橫幅，不重複顯示頁首 ServerNote。
          remote: controller.viewingRelay && serverSections.contains(id) && id != SectionId.sharedFolders,
          child: SettingsTrail(
            names: [sections[id]!.label],
            child: SectionOpener(
              open: (next, {String? parser}) {
                if (next == id && sectionRoute != null) {
                  Navigator.of(sectionContext).popUntil((route) => identical(route, sectionRoute));
                  return;
                }
                if (id == SectionId.themes && next == SectionId.appearance && parentOpener != null) {
                  parentOpener(next);
                  return;
                }
                pushSection(
                  sectionContext,
                  controller,
                  next,
                  onClose: onClose,
                  back: next == SectionId.themes ? sections[id]!.label : '设置',
                  parser: parser,
                  home: homeRoute,
                );
              },
              child: SectionPane(id: id, server: server, parser: parser, plugin: plugin, agent: agent),
            ),
          ),
        ),
      );
    },
  );
}

/// 手機上這一頁之前的各層名稱（從這一類開始）：深處的一頁在標題下面寫出上面幾層，見 [pushLevel]。
class SettingsTrail extends InheritedWidget {
  const SettingsTrail({super.key, required this.names, required super.child});

  final List<String> names;

  static List<String> of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<SettingsTrail>()?.names ?? const [];

  @override
  bool updateShouldNotify(SettingsTrail old) => false;
}

/// 推入設定裡的下一層（手機：插件、主題、Agent 的 CLI 與它的小頁）：標題列左邊寫上一層的名稱、右邊關閉整疊；
/// 電腦上在右邊那一欄裡換（由呼叫的一方處理）。
Future<void> pushLevel(
  BuildContext context, {
  required String title,
  required String back,
  required WidgetBuilder builder,
}) {
  if (!context.mounted) return Future<void>.value();
  final controller = SettingsScope.read(context);
  final level = SettingsLevel.of(context);
  final opener = SectionOpener.of(context);
  final trail = SettingsTrail.of(context);
  // 分類本身由返回鍵與首頁看得出來：分類以下還有兩層以上時才寫（「Claude Code · 多组配置」）。
  final above = trail.skip(1).toList();
  return showPageSheet<void>(
    context,
    title: title,
    back: back,
    path: above.length >= 2 ? above.join(' · ') : null,
    onClose: level?.onClose,
    builder: (inner) {
      Widget content = Builder(
        builder: (context) {
          final ctrl = SettingsScope.of(context);
          if (ctrl.relayUnavailable case final error?) {
            return SettingsScroll(child: SettingsEmpty(error, inCard: false));
          }
          final page = builder(context);
          final remoteName = (level?.remote ?? false) && ctrl.viewingRelay ? ctrl.viewedName : null;
          if (remoteName == null) return page;
          final k = cssPx(context);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(20 * k, 12 * k, 20 * k, 0),
                child: ServerNote(name: remoteName, compact: true),
              ),
              Expanded(child: page),
            ],
          );
        },
      );
      if (opener != null) {
        content = SectionOpener(open: opener, child: content);
      }
      return SettingsScope(
        controller: controller,
        child: SettingsLevel(
          onClose: level?.onClose ?? () {},
          remote: level?.remote ?? false,
          child: SettingsTrail(
            names: [...trail, title],
            // 自動保存的那一行吸在標題列下面（長頁捲到下面仍看得到保存結果與「撤销」）。
            child: StatusSlotPage(bar: _phoneStatusBar, child: content),
          ),
        ),
      );
    },
  );
}

/// 手機上標題列下面那一條保存狀態：頁面的底色、底下一條接縫。
Widget _phoneStatusBar(BuildContext context, Widget status) {
  final c = TapTheme.colorsOf(context);
  return Container(
    // 左邊與卡片裡的字對齊（頁面內距 16 加卡片的 setX 與框 1）。
    padding: const EdgeInsets.fromLTRB(16 + setX + 1, 8, 16, 8),
    decoration: BoxDecoration(
      color: c.bg,
      border: Border(bottom: BorderSide(color: c.border)),
    ),
    alignment: Alignment.centerLeft,
    child: status,
  );
}

/// 設定裡的一層（手機）：記著怎麼收起整疊，下一層照樣有右上角的「关闭」與中轉警示標記。
class SettingsLevel extends InheritedWidget {
  const SettingsLevel({super.key, required this.onClose, this.remote = false, required super.child});

  final VoidCallback onClose;
  final bool remote;

  static SettingsLevel? of(BuildContext context) => context.getInheritedWidgetOfExactType<SettingsLevel>();

  @override
  bool updateShouldNotify(SettingsLevel old) => old.remote != remote;
}

/// 依目前連線模式（直連／中轉）建出可供搜尋的設定項表（共用於手機首頁與電腦側欄）。
Map<SectionId, SectionMeta> _searchableSections(SettingsController controller) {
  final hasGuard = controller.scopedInfo?.hasMemoryGuard ?? false;
  final hasLimits = supportsMemberLimits(controller.scopedInfo?.capabilities);
  final hasChannels = controller.localInfo?.can('notifyChannels') ?? true;
  final relayReadOnlyUpdate = controller.viewingRelay && !(controller.scopedInfo?.can('relayAdmin') ?? false);
  final base = controller.viewingRelay
      ? {
          ...sections,
          if (relayReadOnlyUpdate)
            SectionId.update: const SectionMeta(
              label: '版本与更新',
              detail: '管理客户端的版本与更新，查看当前中转服务器的执行内核版本',
              keywords: 'about client tap code 客户端 客户端更新 版本与更新 执行内核 内核详情 version 版本 内核 backend',
              items: [
                SettingItem(
                  'client-about',
                  '客户端版本与更新',
                  'web app 客户端更新 版本 build 诊断信息 发布页面 新版本 下载 ipa dmg apk zip setup',
                ),
                SettingItem('version', '当前版本', '网页客户端 执行内核 web server'),
              ],
            ),
        }
      : withPluginPages(pluginPageMetas(controller));
  final hasLifecycle =
      !controller.allowDirectConnect &&
      !controller.viewingRelay &&
      ((controller.localInfo?.canCoreServiceStop ?? false) || (controller.localInfo?.canCoreServiceUninstall ?? false));
  return withAgentPageSettings(
    searchableAgentPages(controller),
    withKernelPoolSetting(
      controller.kernelPool,
      withServiceLifecycleSetting(
        hasLifecycle,
        withConnectionGuidanceSetting(
          controller.connectionGuidance && !controller.viewingRelay,
          withDirectServersSetting(
            controller.allowDirectConnect,
            withPricesSetting(
              controller.canSearchUsagePrices,
              withMemorySettings(
                withNotifyChannelsSetting(hasChannels, base),
                memoryGuard: hasGuard,
                memberLimits: hasLimits,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// 打不開的分類寫什麼：「连接方式」在直接連線時打不開，是 /info 還沒讀到或這台沒有提供，不是要切回直接連線。
String _closedNote(SettingsController controller, SectionId id) {
  if (id == SectionId.connection && !controller.viewingRelay) {
    if (controller.localInfo == null && controller.localError == null) return '正在读取…';
    return '此服务器尚未提供连接方式设置';
  }
  if (id == SectionId.sharedFolders) {
    if (controller.scopedInfo == null && controller.scopedError == null) return '正在读取…';
    return '当前执行内核尚未开启共享文件夹';
  }
  return '请切回直接连接后修改此设置。';
}

/// 從設定搜尋開啟當前所選伺服器（直連或中轉）的「用量统计 → 模型价格」區塊。
void _openUsagePrices(BuildContext context, SettingsController controller) {
  final target = controller.spaceFor(controller.viewed) ?? controller.local;
  unawaited(showUsageSheet(context, space: target, workspace: controller.workspace, scrollToPrices: true));
}

/// 手機的第一層（兩大區 → 小類清單）：最上面選伺服器與即時搜尋，下面依「本设备」「服务器 · <名稱>」呈現範圍說明與即時摘要。
class _MobileHome extends StatefulWidget {
  const _MobileHome({required this.onClose, required this.onOpen});

  final VoidCallback onClose;
  final void Function(SectionId id, {String? server, String? plugin, String? agent}) onOpen;

  @override
  State<_MobileHome> createState() => _MobileHomeState();
}

class _MobileHomeState extends State<_MobileHome> {
  final _query = TextEditingController();
  var _showRelayUnavailable = false;
  String? _lastViewed;

  @override
  void initState() {
    super.initState();
    _query.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  void _openHit(SettingsController controller, SearchHit hit) {
    if (agentPageOfHit(hit) case final target?) {
      widget.onOpen(SectionId.agents, agent: target);
      return;
    }
    String? pluginId;
    if (hit.id == SectionId.plugins) {
      for (final item in hit.items) {
        final found = pluginForSettingItem(controller, item.id);
        if (found != null) {
          pluginId = found;
          break;
        }
      }
    }
    controller.highlightItem(pluginId == null ? bestItemOf(hit, _query.text)?.id : null);
    widget.onOpen(hit.id, plugin: pluginId);
  }

  // 原生版的客户端有新版本時「客户端」那一列的摘要接著寫（[WatchClientRelease] 在摘要變更時重畫）。
  @override
  Widget build(BuildContext context) => WatchClientRelease(builder: (context, _) => _home(context));

  Widget _home(BuildContext context) {
    final controller = SettingsScope.of(context);
    final k = cssPx(context);
    if (controller.viewed != _lastViewed) {
      _lastViewed = controller.viewed;
      _showRelayUnavailable = false;
    }
    final summary = controller.summaryParts;
    final viewedName = controller.viewedName;
    final searching = _query.text.trim().isNotEmpty;
    final hits = searching
        ? searchSettings(
            _query.text,
            _searchableSections(controller),
            controller.serverScopeName,
          ).where((hit) => controller.canOpen(hit.id)).toList()
        : const <SearchHit>[];
    final priceHit = searching && matchesUsagePrices(_query.text, enabled: controller.canSearchUsagePrices);
    final totalHits = hits.length + (priceHit ? 1 : 0);

    Widget entryFor(SectionId id) => SettingsEntry(
      icon: sectionIcons[id],
      title: sections[id]!.label,
      // 選了其他伺服器時，屬於伺服器的那幾類（含「版本与更新」的執行內核）摘要前面寫是哪台；其他維持本機摘要。
      meta: !controller.canOpen(id)
          ? const [_directOnly]
          : viewedName != null && (categoryOf(id).id != SettingCategoryId.device || id == SectionId.update)
          ? [viewedName, ...?summary[id]]
          : summary[id] ?? const [],
      onTap: controller.canOpen(id) ? () => widget.onOpen(id) : null,
    );

    final relayUnavailable = controller.viewingRelay
        ? [
            for (final category in controller.categories)
              for (final id in category.sections)
                if (!controller.canOpen(id)) id,
          ]
        : const <SectionId>[];

    final sectionsList = <Widget>[];
    if (!searching) {
      var pickerInserted = false;
      for (final category in controller.categories) {
        final visible = controller.viewingRelay
            ? [
                for (final id in category.sections)
                  if (controller.canOpen(id)) id,
              ]
            : category.sections;
        if (!pickerInserted && category.id != SettingCategoryId.device) {
          pickerInserted = true;
          if (controller.showServerPicker) {
            sectionsList.add(ServerPicker(controller: controller));
          }
        }
        if (visible.isEmpty) continue;
        sectionsList.add(
          SettingsSection(
            title: controller.categoryLabelOf(category),
            subtitle: category.subtitle,
            icon: categoryIcons[category.id],
            children: [for (final id in visible) entryFor(id)],
          ),
        );
      }
      if (relayUnavailable.isNotEmpty) {
        sectionsList.add(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8 * k,
            children: [
              _RelayUnavailableToggle(
                count: relayUnavailable.length,
                expanded: _showRelayUnavailable,
                onToggle: () => setState(() => _showRelayUnavailable = !_showRelayUnavailable),
              ),
              AnimatedSize(
                duration: TapMotion.fast,
                curve: tapEase,
                alignment: Alignment.topCenter,
                child: _showRelayUnavailable
                    ? SettingsSection(children: [for (final id in relayUnavailable) entryFor(id)])
                    : const SizedBox.shrink(),
              ),
            ],
          ),
        );
      }
    }

    return SettingsScroll(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 14),
            child: _SearchField(
              controller: _query,
              focus: controller.searchFocus,
              onSubmit: hits.isNotEmpty
                  ? () => _openHit(controller, hits.first)
                  : priceHit
                  ? () => _openUsagePrices(context, controller)
                  : null,
            ),
          ),
          if (searching)
            totalHits == 0
                ? SettingsSection(
                    children: [const SettingsEmptyState('未找到匹配的设置项', hint: '请尝试其他关键词。', icon: TapIcon.search)],
                  )
                : SettingsSection(
                    title: '搜索结果（$totalHits）',
                    icon: TapIcon.search,
                    children: [
                      for (final hit in hits)
                        SettingsEntry(
                          icon: sectionIcons[hit.id],
                          title: sections[hit.id]!.label,
                          meta: [
                            controller.categoryLabelOf(categoryOf(hit.id)),
                            hit.items.map((item) => item.label).join('、'),
                          ],
                          onTap: () => _openHit(controller, hit),
                        ),
                      if (priceHit)
                        SettingsEntry(
                          icon: TapIcon.tag,
                          title: usagePricesItem.label,
                          meta: [?viewedName, '用量统计', 'API 标价同步与内置价格表'],
                          onTap: () => _openUsagePrices(context, controller),
                        ),
                    ],
                  )
          else
            SettingsSections(children: sectionsList),
        ],
      ),
    );
  }
}

/// 一頁設定的捲動區：手機左右 20、上面 16（`.settings-page`）、下面 20 加 Home 指示條；鍵盤打開時底下讓出鍵盤。
class SettingsScroll extends StatelessWidget {
  const SettingsScroll({super.key, required this.child, this.top = 16});

  final Widget child;

  /// 上面留多少（分類的頁 16；伺服器、裝置這類一頁由裡面的 `.cred-sheet` 自己留）。
  final double top;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final bottom = media.viewInsets.bottom > 0 ? media.viewInsets.bottom : media.padding.bottom;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20, top, 20, 20 + bottom),
      child: DefaultTextStyle.merge(
        style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
        child: child,
      ),
    );
  }
}

/// 一類的內容（手機推入的那一頁、電腦右邊那一欄共用）：屬於伺服器的那幾類最上面寫是哪台，讀到那台的資訊之前寫
/// 「正在读取…」（Settings.tsx 的 sectionContent）。
class SectionPane extends StatelessWidget {
  const SectionPane({
    super.key,
    required this.id,
    this.server,
    this.parser,
    this.plugin,
    this.agent,
    this.scroll = true,
  });

  final SectionId id;

  /// 「服务器」直接打開的那一台。
  final String? server;

  /// 「对话解析」直接打開的那個 CLI。
  final String? parser;

  /// 「插件」從搜尋直接打開的那個插件。
  final String? plugin;

  /// 「Agent」從搜尋直接打開的 CLI 小頁（「claude/model」，手機上依序推入）。
  final String? agent;

  /// 手機上自己捲；電腦上外面那一欄捲。
  final bool scroll;

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    Widget body;
    if (!controller.canOpen(id)) {
      body = SettingsEmpty(_closedNote(controller, id), inCard: false);
    } else if (id == SectionId.about || id == SectionId.update) {
      // 「版本与更新」的客戶端那一頁完全不依賴執行內核；中轉檢視時於頂部顯示中轉提示，執行內核那一頁自行處理讀取或離線狀態。
      final resolved = SectionId.update;
      final name = controller.viewingRelay ? controller.viewedName : null;
      final page = KeyedSubtree(
        key: ValueKey('${controller.local.server.id}:${controller.viewed ?? ''}'),
        child: sectionBody(context, resolved),
      );
      body = name == null
          ? page
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ServerNote(name: name),
                page,
              ],
            );
    } else if (id == SectionId.savedServers ||
        (id == SectionId.servers && (controller.allowDirectConnect || controller.viewingRelay))) {
      // 保存在此設備的直連伺服器憑據來自本機儲存與建置，不必等目前主機回應。
      body = sectionBody(context, id, server: server, parser: parser, plugin: plugin, agent: agent);
    } else if (serverSections.contains(id)) {
      final info = controller.scopedInfo;
      final unavailable = controller.relayUnavailable;
      final error = controller.scopedError;
      final name = controller.viewedName;
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 「共享文件夹」正常顯示時由頁面自身呈現中轉只讀橫幅，避免與頁首重複。
          if (name != null && (id != SectionId.sharedFolders || info == null || unavailable != null))
            ServerNote(name: name),
          if (unavailable != null)
            SettingsEmpty(unavailable, inCard: false)
          else if (info != null)
            KeyedSubtree(
              key: ValueKey(controller.viewed),
              child: sectionBody(context, id, server: server, parser: parser, plugin: plugin, agent: agent),
            )
          else if (error != null)
            SettingsEmpty('读取失败：$error', inCard: false)
          else
            const SettingsLoading(),
        ],
      );
    } else {
      body = controller.localInfo == null && controller.localError == null
          ? const SettingsLoading()
          : sectionBody(context, id, server: server, parser: parser, plugin: plugin, agent: agent);
    }
    if (scroll) {
      final relayReadOnlyUpdate = controller.viewingRelay && !(controller.scopedInfo?.can('relayAdmin') ?? false);
      final detail = relayReadOnlyUpdate && (id == SectionId.update || id == SectionId.about)
          ? '管理客户端的版本与更新，查看当前中转服务器的执行内核版本'
          : id == SectionId.plugins
          ? '管理服务器上的扩展插件与各自设置'
          : (sections[id]?.detail ?? '');
      if (detail.isNotEmpty) {
        final c = TapTheme.colorsOf(context);
        final k = cssPx(context);
        body = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.only(bottom: 12 * k),
              child: Text(detail, style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg)),
            ),
            body,
          ],
        );
      }
      return SettingsScroll(child: body);
    }
    return body;
  }
}

/// 最上面的伺服器選擇（SettingsServer.tsx 的 ServerPicker）：跟搜尋框同一種外框，伺服器圖示、「本机」或那台的名稱、右邊
/// 下箭頭；選了其他伺服器時框與圖示換成品牌色。點了從下面拉出選單（網頁端是瀏覽器的下拉選單）。
class ServerPicker extends StatelessWidget {
  const ServerPicker({super.key, required this.controller});

  final SettingsController controller;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final viewed = controller.viewed;
    final localName = controller.localInfo?.name;
    // 主機名稱可能很長（雲端主機的 ID），不寫；取過名的寫在後面。
    final local = localName != null && localName.isNotEmpty ? '本机（$localName）' : '本机';
    final label = viewed == null ? local : controller.viewedName ?? local;
    final remote = viewed != null;
    return FocusTap(
      onTap: () => _open(context, local),
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: '查看哪台服务器的设置',
        value: label,
        excludeSemantics: true,
        onTap: () => _open(context, local),
        child: Builder(
          builder: (anchor) => GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _open(anchor, local),
            child: Container(
              height: touch ? 40 : 32 * 13 / 14,
              padding: EdgeInsets.symmetric(horizontal: 9 * k),
              decoration: BoxDecoration(
                color: remote ? c.brandSoft : c.panelBg,
                border: Border.all(color: remote ? mix(c.brand, 0.45, const Color(0x00000000)) : c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                children: [
                  TapIconView(TapIcon.server, size: 15 * k, color: remote ? c.brand : c.mutedFg),
                  SizedBox(width: 6 * k),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(12.0714, height: 18.1071, color: c.fg),
                    ),
                  ),
                  TapIconView(TapIcon.chevronDown, size: 13 * k, stroke: 2, color: remote ? c.brand : c.mutedFg),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _open(BuildContext anchor, String local) {
    if (Navigator.maybeOf(anchor)?.userGestureInProgress ?? false) return;
    final rect = overlayRect(anchor);
    showContextMenu(
      anchor,
      x: rect.left,
      y: rect.bottom + 4,
      items: [
        MenuEntry(id: 'local', label: local, icon: TapIcon.server, run: () => controller.pick(null)),
        for (final server in controller.connected)
          MenuEntry(id: server.id, label: server.name, icon: serverIcon(server), run: () => controller.pick(server.id)),
      ],
    );
  }
}

/// 所選伺服器的那幾類最上面一行（SettingsServer.tsx 的 ServerNote）：品牌色薄染底，寫明是哪台的設定。
class ServerNote extends StatelessWidget {
  const ServerNote({super.key, required this.name, this.compact = false});

  final String name;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      margin: compact ? EdgeInsets.zero : EdgeInsets.only(bottom: 16 * k),
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
      decoration: BoxDecoration(color: c.brandSoft, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 2 * k),
            child: TapIconView(TapIcon.server, size: 14 * k, color: c.brand),
          ),
          Expanded(
            child: Text(
              '正在通过中转查看「$name」的设置。其余服务器分类仅在直接连接时可用。',
              style: TapText.sans(11.6071, height: 17.9911, color: c.fg2),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------------------------------------------------
// 電腦：左邊是分類（可搜尋），右邊是那一類；兩欄各自捲動。

class _SettingsSplit extends StatefulWidget {
  const _SettingsSplit({required this.initial, this.server, this.parser, this.plugin});

  final SectionId initial;
  final String? server;
  final String? parser;
  final String? plugin;

  @override
  State<_SettingsSplit> createState() => _SettingsSplitState();
}

class _SettingsSplitState extends State<_SettingsSplit> {
  late SectionId _shown = widget.initial == SectionId.themes
      ? SectionId.appearance
      : (legacySectionRedirects[widget.initial] ?? widget.initial);
  late String? _server = widget.server;
  late String? _parser = widget.parser;
  late String? _plugin = widget.plugin;
  String? _viewed;
  final _query = TextEditingController();

  /// 左側大類收合狀態（預設全部展開，點擊大類標頭可自由折疊）。
  final _collapsed = <SettingCategoryId>{};

  /// 中轉檢視時是否展開「仅直接连接可用」分頁。
  var _showRelayUnavailable = false;

  /// 推進去的各層（插件、主題、Agent 的 CLI 與它的小頁…）在右邊那一欄裡換，最上面是現在看的。路徑由目前的分類
  /// 加上這一疊算出來（「Agent › Claude Code › 模型」），各頁不必傳上一層叫什麼。
  final _levels = <_Level>[];

  /// 導航代數：換分類、換伺服器、推入、返回都加一。等過一格或等過請求才推入的（直接打開某個 CLI 的對話解析）
  /// 記著開始時的代數，對不上就不推：不會推進使用者已經換過去的另一類。
  var _epoch = 0;

  /// 吸頂頁頭右邊的保存狀態（小頁面的 SaveStatus 交到這裡）。
  final _status = StatusSlotController();

  /// 搜尋直達打開的 CLI 小頁（「claude/model」）與打開時的代數：之後推入、返回或換類就不再算是那一筆，
  /// 搜尋結果裡同屬 Agent 的幾筆才不會一起畫成選中。
  String? _openedPage;
  var _openedEpoch = -1;

  static _Level get _themesLevel =>
      _Level(sections[SectionId.themes]!.label, (_) => const SectionPane(id: SectionId.themes, scroll: false));

  @override
  void initState() {
    super.initState();
    if (widget.initial == SectionId.themes) _levels.add(_themesLevel);
    _query.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _query.dispose();
    _status.dispose();
    super.dispose();
  }

  void _setLevels(Iterable<_Level> levels) {
    _epoch++;
    _levels
      ..clear()
      ..addAll(levels);
  }

  /// [agent] 是搜尋直達的 CLI 小頁（「claude/model」）：總覽與小頁一次放進這一疊。
  void _open(SectionId rawId, {String? plugin, String? highlight, String? parser, String? agent}) {
    final id = legacySectionRedirects[rawId] ?? rawId;
    final controller = SettingsScope.read(context);
    if (!controller.canOpen(id)) return;
    controller.highlightItem(highlight);
    if (id == SectionId.themes) {
      controller.prefs.settingsSection = SectionId.appearance.name;
      setState(() {
        _shown = SectionId.appearance;
        _collapsed.remove(SettingCategoryId.device);
        _server = null;
        _parser = null;
        _plugin = null;
        _setLevels([_themesLevel]);
      });
      return;
    }
    if (!controller.viewingRelay || categoryOf(id).id == SettingCategoryId.device) {
      controller.prefs.settingsSection = id.name;
    }
    setState(() {
      _shown = id;
      _collapsed.remove(categoryOf(id).id);
      _server = null;
      _parser = parser;
      _plugin = plugin;
      _setLevels(
        id == SectionId.agents && agent != null
            ? [for (final (:title, :builder) in agentTrail(controller, agent)) _Level(title, builder)]
            : const [],
      );
      _openedPage = id == SectionId.agents ? agent : null;
      _openedEpoch = _epoch;
    });
  }

  void _popTo(int depth) => setState(() => _setLevels(_levels.take(depth).toList()));

  void _openHit(SearchHit hit) {
    final controller = SettingsScope.read(context);
    if (agentPageOfHit(hit) case final target?) {
      _open(SectionId.agents, agent: target);
      return;
    }
    String? pluginId;
    if (hit.id == SectionId.plugins) {
      for (final item in hit.items) {
        final found = pluginForSettingItem(controller, item.id);
        if (found != null) {
          pluginId = found;
          break;
        }
      }
    }
    _open(hit.id, plugin: pluginId, highlight: pluginId == null ? bestItemOf(hit, _query.text)?.id : null);
  }

  void _toggleCategory(SettingCategoryId id) {
    setState(() {
      if (!_collapsed.remove(id)) _collapsed.add(id);
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final viewedName = controller.viewedName;
    final viewed = controller.viewed;
    if (viewed != _viewed) {
      _viewed = viewed;
      // 子頁的讀取與修改綁定原來的伺服器，切換後從分類總覽開始。
      _setLevels(const []);
      _showRelayUnavailable = false;
      _server = null;
      _parser = null;
      _plugin = null;
      if (!controller.canOpen(_shown)) _shown = SectionId.update;
      _collapsed.remove(categoryOf(_shown).id);
    }
    final searching = _query.text.trim().isNotEmpty;
    final hits = searchSettings(
      _query.text,
      _searchableSections(controller),
      controller.serverScopeName,
    ).where((hit) => controller.canOpen(hit.id)).toList();
    final priceHit = searching && matchesUsagePrices(_query.text, enabled: controller.canSearchUsagePrices);
    final openedPage = _openedEpoch == _epoch ? _openedPage : null;
    Widget item(SectionId id, [List<SettingItem>? items, VoidCallback? onTap, String? page]) {
      // 搜尋結果裡同一類可有好幾筆（Agent 與各 CLI 的小頁）：只有現在看的那一筆算選中。
      final active = id == _shown && (onTap == null || page == openedPage);
      final enabled = controller.canOpen(id);
      Widget entry(String? small) => _NavItem(
        icon: sectionIcons[id]!,
        label: sections[id]!.label,
        small: small,
        readSmall: items != null,
        active: active,
        warning: id == SectionId.sharedFolders && controller.poolHasConflict,
        onTap: enabled ? (onTap ?? () => _open(id)) : null,
      );
      if (!enabled) return entry(_directOnly);
      if (items != null) return entry(items.map((item) => item.label).join('、'));
      if (id == SectionId.update) {
        return WatchClientRelease(
          builder: (context, release) {
            final webReady =
                isWebApp && (ClientUpdate.instance.ready || (controller.pageWebUpdate?.hasUpdateNotice ?? false));
            final pendingContinue = !isWebApp && SelfUpdateController.instance.hasPendingInstall;
            final clientHint = pendingContinue
                ? '继续安装'
                : release != null
                ? clientNewerBrief(release)
                : (webReady ? '网页客户端可更新' : DirectClientUpdater.instance.setupNotice);
            if (viewedName != null && clientHint != null) {
              return entry('$viewedName · $clientHint');
            }
            return entry(clientHint ?? viewedName);
          },
        );
      }
      if (categoryOf(id).id != SettingCategoryId.device) return entry(viewedName);
      return entry(null);
    }

    final relayUnavailable = controller.viewingRelay
        ? [
            for (final category in controller.categories)
              for (final id in category.sections)
                if (!controller.canOpen(id)) id,
          ]
        : const <SectionId>[];

    final navCategories = <Widget>[];
    if (!searching) {
      var pickerInserted = false;
      for (final (index, category) in controller.categories.indexed) {
        final visible = controller.viewingRelay
            ? [
                for (final id in category.sections)
                  if (controller.canOpen(id)) id,
              ]
            : category.sections;
        if (!pickerInserted && category.id != SettingCategoryId.device) {
          pickerInserted = true;
          navCategories.add(
            Container(
              height: k,
              margin: EdgeInsets.only(top: 10 * k, bottom: 10 * k),
              color: c.border,
            ),
          );
          if (controller.showServerPicker) {
            navCategories.add(
              Padding(
                padding: EdgeInsets.only(bottom: 10 * k),
                child: ServerPicker(controller: controller),
              ),
            );
          }
        } else if (index > 0 && visible.isNotEmpty) {
          navCategories.add(SizedBox(height: 10 * k));
        }
        if (visible.isEmpty) continue;
        navCategories.add(
          _CategoryHeader(
            icon: categoryIcons[category.id]!,
            label: controller.categoryLabelOf(category),
            subtitle: category.subtitle,
            count: visible.length,
            expanded: !_collapsed.contains(category.id),
            hasActive: visible.contains(_shown),
            onToggle: () => _toggleCategory(category.id),
          ),
        );
        navCategories.add(
          AnimatedSize(
            duration: TapMotion.fast,
            curve: tapEase,
            alignment: Alignment.topCenter,
            child: _collapsed.contains(category.id)
                ? const SizedBox.shrink()
                : Padding(
                    padding: EdgeInsets.only(top: 2 * k),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 2 * k,
                      children: [for (final id in visible) item(id)],
                    ),
                  ),
          ),
        );
      }
      if (relayUnavailable.isNotEmpty) {
        navCategories.add(SizedBox(height: 12 * k));
        navCategories.add(
          _RelayUnavailableToggle(
            count: relayUnavailable.length,
            expanded: _showRelayUnavailable,
            onToggle: () => setState(() => _showRelayUnavailable = !_showRelayUnavailable),
          ),
        );
        navCategories.add(
          AnimatedSize(
            duration: TapMotion.fast,
            curve: tapEase,
            alignment: Alignment.topCenter,
            child: _showRelayUnavailable
                ? Padding(
                    padding: EdgeInsets.only(top: 4 * k),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 2 * k,
                      children: [for (final id in relayUnavailable) item(id)],
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        );
      }
    }

    final nav = Container(
      width: 224 * 13 / 14,
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(
          right: BorderSide(color: c.border, width: k),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 搜尋框固定在左側欄頂端，伺服器選擇器置於「本设备」與伺服器分類之間以對齊作用域層級。
          ClipRect(
            child: Padding(
              padding: EdgeInsets.fromLTRB(10 * k, 12 * k, 10 * k, 12 * k),
              child: _SearchField(
                controller: _query,
                focus: controller.searchFocus,
                onSubmit: hits.isNotEmpty
                    ? () => _openHit(hits.first)
                    : priceHit
                    ? () => _openUsagePrices(context, controller)
                    : null,
              ),
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(10 * k, 0, 10 * k, 12 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (searching)
                    hits.isEmpty && !priceHit
                        ? const SettingsEmptyState('未找到匹配的设置项', hint: '请尝试其他关键词。', icon: TapIcon.search, inCard: false)
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 2 * k,
                            children: [
                              for (final hit in hits) item(hit.id, hit.items, () => _openHit(hit), agentPageOfHit(hit)),
                              if (priceHit)
                                _NavItem(
                                  icon: TapIcon.tag,
                                  label: usagePricesItem.label,
                                  small: viewedName != null ? '$viewedName · 用量统计 · API 标价同步' : '用量统计 · API 标价同步',
                                  active: false,
                                  onTap: () => _openUsagePrices(context, controller),
                                ),
                            ],
                          )
                  else
                    ...navCategories,
                ],
              ),
            ),
          ),
        ],
      ),
    );
    final level = controller.relayUnavailable == null ? _levels.lastOrNull : null;
    final currentCategory = categoryOf(_shown);
    final currentMeta = sections[_shown]!;
    final epoch = _epoch;
    final status = StatusSlotView(
      slot: _status,
      wrap: (child) => Padding(
        padding: EdgeInsets.only(left: 12 * k),
        child: child,
      ),
    );
    final content = level == null
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _PaneHeader(
                categoryIcon: categoryIcons[currentCategory.id]!,
                categoryLabel: categoryBreadcrumb(currentCategory, serverName: controller.serverScopeName),
                title: currentMeta.label,
                detail:
                    controller.viewingRelay &&
                        !(controller.scopedInfo?.can('relayAdmin') ?? false) &&
                        _shown == SectionId.update
                    ? '管理客户端的版本与更新，查看当前中转服务器的执行内核版本'
                    : currentMeta.detail,
                status: status,
              ),
              SectionPane(id: _shown, server: _server, parser: _parser, plugin: _plugin, scroll: false),
            ],
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (controller.viewingRelay &&
                  serverSections.contains(_shown) &&
                  _shown != SectionId.sharedFolders &&
                  viewedName != null)
                ServerNote(name: viewedName),
              Builder(builder: level.builder),
            ],
          );
    final pane = DefaultTextStyle.merge(
      style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
      child: SectionOpener(
        open: _open,
        child: SplitLevels(
          epoch: epoch,
          // 直接打開的那個 CLI（對話解析）或插件推進去了就算用過：返回時不再自己打開一次。
          push: (title, back, builder) {
            if (!mounted || epoch != _epoch) return;
            setState(() {
              _parser = null;
              _plugin = null;
              _setLevels([..._levels, _Level(title, builder)]);
            });
          },
          pop: () {
            if (mounted && _levels.isNotEmpty) _popTo(_levels.length - 1);
          },
          child: StatusSlot(
            slot: _status,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 推進去以後路徑那一列吸在頂上，右邊是自動保存的狀態：長頁捲到下面仍知道在哪裡、存好了沒有。
                if (level != null)
                  Padding(
                    padding: EdgeInsets.fromLTRB(28 * k, 20 * k, 28 * k, 0),
                    child: _PaneBack(
                      trail: [currentMeta.label, for (final item in _levels.take(_levels.length - 1)) item.title],
                      current: level.title,
                      onBack: () => _popTo(_levels.length - 1),
                      onPopTo: _popTo,
                      status: status,
                    ),
                  ),
                Expanded(
                  child: SingleChildScrollView(
                    key: ValueKey((viewed, _shown, _epoch)),
                    padding: EdgeInsets.fromLTRB(28 * k, level == null ? 20 * k : 14 * k, 28 * k, 28 * k),
                    child: content,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): () {
          controller.searchFocus.requestFocus();
          _query.selection = TextSelection(baseOffset: 0, extentOffset: _query.text.length);
        },
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
          controller.searchFocus.requestFocus();
          _query.selection = TextSelection(baseOffset: 0, extentOffset: _query.text.length);
        },
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (_query.text.isNotEmpty) {
            _query.clear();
          } else if (_levels.isNotEmpty) {
            _popTo(_levels.length - 1);
          } else {
            Navigator.of(context).maybePop();
          }
        },
      },
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Tab 先走完分類欄，再進右邊那一欄（網頁端的 DOM 順序；照畫面上的位置排會兩欄交錯）。
          FocusTraversalGroup(child: nav),
          Expanded(
            child: ColoredBox(
              color: c.bg,
              child: Semantics(
                container: true,
                label: sections[_shown]!.label,
                explicitChildNodes: true,
                child: FocusTraversalGroup(child: pane),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 右邊那一欄推進去的一層：名稱與內容。
class _Level {
  const _Level(this.title, this.builder);

  final String title;
  final WidgetBuilder builder;
}

/// 電腦上右邊那一欄的下一層：推入、返回由分割的那一欄處理（手機上是另一頁，見 [pushLevel]）。[epoch] 是這一欄
/// 現在的導航代數（見 [navEpochOf]）。
class SplitLevels extends InheritedWidget {
  const SplitLevels({super.key, required this.epoch, required this.push, required this.pop, required super.child});

  final int epoch;
  final void Function(String title, String back, WidgetBuilder builder) push;
  final VoidCallback pop;

  static SplitLevels? of(BuildContext context) => context.getInheritedWidgetOfExactType<SplitLevels>();

  @override
  bool updateShouldNotify(SplitLevels old) => false;
}

/// 電腦上右邊那一欄現在的導航代數（手機上是 null）：晚一點才推入的先記下，推入時帶給 [openLevel] 的 epoch。
int? navEpochOf(BuildContext context) => SplitLevels.of(context)?.epoch;

/// 打開設定裡的下一層：手機推入一頁（左上寫上一層），電腦在右邊那一欄裡換（上面一列是路徑）。
/// 打開它的那一頁已經收起、或 [epoch] 與現在的導航代數不同（等的時候換過分類或伺服器）時不推。
Future<void> openLevel(
  BuildContext context, {
  required String title,
  required String back,
  required WidgetBuilder builder,
  int? epoch,
}) async {
  if (!context.mounted) return;
  final split = SplitLevels.of(context);
  if (split != null) {
    if (epoch == null || epoch == split.epoch) split.push(title, back, builder);
    return;
  }
  await pushLevel(context, title: title, back: back, builder: builder);
}

/// 返回上一層：手機收起這一頁，電腦換回右邊那一欄的上一層。
void closeLevel(BuildContext context) {
  final split = SplitLevels.of(context);
  if (split != null) {
    split.pop();
  } else {
    Navigator.of(context).maybePop();
  }
}

/// 電腦右側內容頁頂部標頭：顯示「大類麵包屑 → 主標題 → 一句職責說明」，提供清晰的空間定位與呼吸感。
class _PaneHeader extends StatelessWidget {
  const _PaneHeader({
    required this.categoryIcon,
    required this.categoryLabel,
    required this.title,
    required this.detail,
    this.status,
  });

  final TapIcon categoryIcon;
  final String categoryLabel;
  final String title;
  final String detail;

  /// 右上角的保存狀態（分類本身少有，有時排在範圍說明那一行的最右邊）。
  final Widget? status;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      margin: EdgeInsets.only(bottom: 18 * k),
      padding: EdgeInsets.only(bottom: 14 * k),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: c.border, width: k),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Row(
                  spacing: 5 * k,
                  children: [
                    TapIconView(categoryIcon, size: 12 * k, color: c.mutedFg),
                    Flexible(
                      child: Text(
                        categoryLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.1429, height: 16.0, weight: FontWeight.w500, color: c.mutedFg),
                      ),
                    ),
                  ],
                ),
              ),
              ?status,
            ],
          ),
          SizedBox(height: 5 * k),
          Text(
            title,
            style: TapText.sans(17.6429, height: 24.0, weight: FontWeight.w600, color: c.fg),
          ),
          if (detail.isNotEmpty) ...[
            SizedBox(height: 4 * k),
            Text(detail, style: TapText.sans(11.6071, height: 17.5, color: c.fg2)),
          ],
        ],
      ),
    );
  }
}

/// 電腦左側欄的可收合大區標頭：顯示大區圖示、名稱（含伺服器名）、開頭影響範圍說明、小類數與展開箭頭。
class _CategoryHeader extends StatefulWidget {
  const _CategoryHeader({
    required this.icon,
    required this.label,
    required this.subtitle,
    required this.count,
    required this.expanded,
    required this.hasActive,
    required this.onToggle,
  });

  final TapIcon icon;
  final String label;
  final String subtitle;
  final int count;
  final bool expanded;
  final bool hasActive;
  final VoidCallback onToggle;

  @override
  State<_CategoryHeader> createState() => _CategoryHeaderState();
}

class _CategoryHeaderState extends State<_CategoryHeader> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final accent = widget.hasActive || _hover;
    return FocusTap(
      onTap: widget.onToggle,
      radius: TapSizes.radiusSm * k,
      unit: k,
      ring: RingStyle.inside,
      child: Semantics(
        container: true,
        button: true,
        expanded: widget.expanded,
        label: '分类：${widget.label}，${widget.count}项',
        excludeSemantics: true,
        onTap: widget.onToggle,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onToggle,
            child: AnimatedContainer(
              duration: TapMotion.fast,
              padding: EdgeInsets.fromLTRB(8 * k, 5 * k, 8 * k, 5 * k),
              decoration: BoxDecoration(
                color: _hover ? c.muted.withValues(alpha: 0.7) : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    spacing: 6 * k,
                    children: [
                      TapIconView(widget.icon, size: 12 * k, color: accent ? c.fg2 : c.mutedFg),
                      Expanded(
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(
                                widget.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(
                                  11.1429,
                                  height: 15.5,
                                  weight: FontWeight.w600,
                                  color: accent ? c.fg2 : c.mutedFg,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Text(
                        '${widget.count}',
                        style: TapText.mono(10.0, height: 14.0, color: c.mutedFg.withValues(alpha: 0.85)),
                      ),
                      AnimatedRotation(
                        turns: widget.expanded ? 0 : -0.25,
                        duration: TapMotion.fast,
                        curve: tapEase,
                        child: TapIconView(TapIcon.chevronDown, size: 12 * k, color: c.mutedFg),
                      ),
                    ],
                  ),
                  if (widget.subtitle.isNotEmpty)
                    Padding(
                      padding: EdgeInsets.only(left: 18 * k, top: 1.5 * k),
                      child: Text(
                        widget.subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(10.0, height: 14.2, color: c.mutedFg),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 中轉檢視底部收起的「仅直接连接可用」展開提示。
class _RelayUnavailableToggle extends StatefulWidget {
  const _RelayUnavailableToggle({required this.count, required this.expanded, required this.onToggle});

  final int count;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  State<_RelayUnavailableToggle> createState() => _RelayUnavailableToggleState();
}

class _RelayUnavailableToggleState extends State<_RelayUnavailableToggle> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final text = '还有 ${widget.count} 项仅直接连接可用';
    return FocusTap(
      onTap: widget.onToggle,
      radius: TapSizes.radiusSm * k,
      unit: k,
      ring: RingStyle.inside,
      child: Semantics(
        container: true,
        button: true,
        expanded: widget.expanded,
        label: text,
        excludeSemantics: true,
        onTap: widget.onToggle,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onToggle,
            child: AnimatedContainer(
              duration: TapMotion.fast,
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
              decoration: BoxDecoration(
                color: _hover ? c.muted.withValues(alpha: 0.7) : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                spacing: 6 * k,
                children: [
                  AnimatedRotation(
                    turns: widget.expanded ? 0 : -0.25,
                    duration: TapMotion.fast,
                    curve: tapEase,
                    child: TapIconView(TapIcon.chevronDown, size: 12 * k, color: c.mutedFg),
                  ),
                  Expanded(
                    child: Text(
                      text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.1429, height: 16.0, color: c.mutedFg),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 電腦上右邊那一欄推進去以後吸在頂上的路徑列：「‹」返回上一層，接著從分類開始的各層（點了回到那一層）與目前這一頁
/// （例如 `‹ Agent › Claude Code › 模型`），最右邊是自動保存的狀態。路徑一律由分類與推進去的那一疊算出來。
class _PaneBack extends StatelessWidget {
  const _PaneBack({
    required this.trail,
    required this.current,
    required this.onBack,
    required this.onPopTo,
    required this.status,
  });

  /// 目前這一頁之前的各層：第 i 個點了回到推進去 i 層的樣子（第 0 個是分類本身）。
  final List<String> trail;
  final String current;
  final VoidCallback onBack;
  final ValueChanged<int> onPopTo;
  final Widget status;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    Widget crumb(String label, VoidCallback onTap, Widget child) => FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: label,
        excludeSemantics: true,
        onTap: onTap,
        child: PressFill(onTap: onTap, child: child),
      ),
    );
    final bar = Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 2 * k,
      runSpacing: 4 * k,
      children: [
        crumb(
          '返回上一层',
          onBack,
          SizedBox(
            width: hitOf(context),
            height: hitOf(context),
            child: Center(
              child: TapIconView(TapIcon.chevronLeft, size: 16 * k, color: c.brand),
            ),
          ),
        ),
        for (final (depth, text) in trail.indexed) ...[
          crumb(
            '返回$text',
            () => onPopTo(depth),
            // 只置中、不撐開：在 Wrap 裡帶 alignment 的 Container 會撐滿整行，每一層各佔一行。
            Container(
              height: hitOf(context),
              padding: EdgeInsets.symmetric(horizontal: 6 * k),
              child: Center(
                widthFactor: 1,
                child: Text(
                  text,
                  style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.brand),
                ),
              ),
            ),
          ),
          TapIconView(TapIcon.chevronRight, size: 12 * k, color: c.mutedFg),
        ],
        Padding(
          padding: EdgeInsets.symmetric(horizontal: 6 * k),
          child: Text(
            current,
            style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w600, color: c.fg),
          ),
        ),
      ],
    );
    return Container(
      padding: EdgeInsets.only(bottom: 8 * k),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: c.border, width: k),
        ),
      ),
      child: PullUp(
        by: 4 * k,
        child: Row(
          children: [
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: Transform.translate(offset: Offset(-6 * k, 0), child: bar),
              ),
            ),
            // 保存狀態照內容寬、靠右，與頂層頁頭一樣；不加 IntrinsicWidth 時狀態列會撐滿 300，路徑被擠到第二行。
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 300 * k),
              child: IntrinsicWidth(child: status),
            ),
          ],
        ),
      ),
    );
  }
}

/// 分類欄的一列（`.settings-nav-item`）：左側 2.5px 品牌橘豎條、16 的圖示、名稱（13.5×縮放），選中以中性浮卡（`panelBg`）
/// 搭配品牌橘豎條與圖示呈現；搜尋時名稱下面一行寫符合的設定項。
class _NavItem extends StatefulWidget {
  const _NavItem({
    required this.icon,
    required this.label,
    this.small,
    this.readSmall = false,
    required this.active,
    this.warning = false,
    required this.onTap,
  });

  final TapIcon icon;
  final String label;
  final String? small;

  /// 讀屏也念出底下那一行（搜尋結果：同一類有幾筆時，只念「Agent」分不出是哪一頁）。
  final bool readSmall;
  final bool active;
  final bool warning;
  final VoidCallback? onTap;

  @override
  State<_NavItem> createState() => _NavItemState();
}

class _NavItemState extends State<_NavItem> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final active = widget.active;
    final enabled = widget.onTap != null;
    final small = widget.small;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      ring: RingStyle.inside,
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        selected: active,
        label: !enabled
            ? '${widget.label}，$_directOnly'
            : widget.warning
            ? '${widget.label}，有待处理的写回冲突'
            : widget.readSmall && widget.small != null
            ? '${widget.label}，${widget.small}'
            : widget.label,
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: AnimatedContainer(
              duration: TapMotion.fast,
              constraints: BoxConstraints(minHeight: 34 * k),
              padding: EdgeInsets.fromLTRB(5 * k, 0, 9 * k, 0),
              decoration: BoxDecoration(
                color: active
                    ? c.panelBg
                    : enabled && _hover
                    ? c.muted
                    : null,
                border: Border.all(color: active ? c.border : const Color(0x00000000), width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                boxShadow: active
                    ? (dark
                          ? [BoxShadow(color: const Color(0x28000000), offset: Offset(0, k), blurRadius: 2 * k)]
                          : [BoxShadow(color: const Color(0x14141413), offset: Offset(0, k), blurRadius: 2 * k)])
                    : null,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: 8 * k, right: 6 * k),
                    child: AnimatedContainer(
                      duration: TapMotion.fast,
                      width: 2.5 * k,
                      height: 15 * k,
                      decoration: BoxDecoration(
                        color: active ? c.brand : const Color(0x00000000),
                        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                      ),
                    ),
                  ),
                  Padding(
                    // 圖示對齊第一行文字的中線（搜尋時下面多一行符合的設定項）。
                    padding: EdgeInsets.only(top: 6 * k + (12.5357 * 1.5 - 16 * k) / 2, right: 9 * k),
                    child: TapIconView(
                      widget.icon,
                      size: 16 * k,
                      color: active
                          ? c.brand
                          : enabled
                          ? c.mutedFg
                          : c.mutedFg.withValues(alpha: 0.6),
                    ),
                  ),
                  Expanded(
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: 6 * k),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          CssLines(
                            lineHeight: 18.8036,
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    widget.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TapText.sans(
                                      12.5357,
                                      height: 18.8036,
                                      weight: active ? FontWeight.w600 : FontWeight.w400,
                                      color: !enabled
                                          ? c.mutedFg
                                          : active || _hover
                                          ? c.fg
                                          : c.fg2,
                                    ),
                                  ),
                                ),
                                if (enabled && widget.warning)
                                  Container(
                                    width: 9 * k,
                                    height: 9 * k,
                                    margin: EdgeInsets.only(left: 6 * k),
                                    decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
                                  ),
                              ],
                            ),
                          ),
                          if (small != null)
                            CssLines(
                              lineHeight: 16.0179,
                              child: Text(
                                small,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 分類欄與手機首頁共用的搜尋框（`.settings-search`）：左邊放大鏡，有字時右邊顯示清除鈕；Esc 先清掉搜尋，回車打開第一個結果。
class _SearchField extends StatefulWidget {
  const _SearchField({required this.controller, required this.focus, this.onSubmit});

  final TextEditingController controller;
  final FocusNode focus;
  final VoidCallback? onSubmit;

  @override
  State<_SearchField> createState() => _SearchFieldState();
}

class _SearchFieldState extends State<_SearchField> {
  @override
  void initState() {
    super.initState();
    widget.focus.addListener(_changed);
  }

  @override
  void dispose() {
    widget.focus.removeListener(_changed);
    super.dispose();
  }

  void _changed() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final focused = widget.focus.hasFocus;
    final hasText = widget.controller.text.isNotEmpty;
    final textStyle = TapText.sans(12.0714, height: 18.1071, color: c.fg);
    final placeholderStyle = TapText.sans(12.0714, height: 18.1071, color: c.mutedFg);
    final secondary = ModalRoute.of(context)?.secondaryAnimation;
    // 手機 PageSheetRoute 為支援毛玻璃透底設 opaque: false，推入子頁後底層首頁仍留在樹上；
    // 當被上層頁面完全蓋住時卸下底層輸入元件並排除語意，避免干擾子頁的無障礙語意與文字輸入定位（關閉上層後自動恢復）。
    // 不在外層重複包 Semantics(label/textField)，由 CupertinoTextField 提供唯一的文字欄位語意節點。
    Widget field({required bool covered}) => covered
        ? ExcludeSemantics(
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                hasText ? widget.controller.text : '搜索设置',
                maxLines: 1,
                overflow: TextOverflow.clip,
                style: hasText ? textStyle : placeholderStyle,
              ),
            ),
          )
        : CupertinoTextField(
            cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
            controller: widget.controller,
            focusNode: widget.focus,
            decoration: null,
            padding: EdgeInsets.zero,
            style: textStyle,
            placeholder: '搜索设置',
            placeholderStyle: placeholderStyle,
            cursorColor: c.brand,
            textInputAction: TextInputAction.search,
            autocorrect: false,
            enableSuggestions: platformEnableSuggestions(),
            onSubmitted: (_) => widget.onSubmit?.call(),
          );
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          // 先清掉搜尋，再按一次 Esc 才關閉設定。
          if (widget.controller.text.isNotEmpty) {
            widget.controller.clear();
          } else {
            Navigator.of(context).maybePop();
          }
        },
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.focus.requestFocus,
        // 搜尋框自成一個讀屏容器：電腦上右邊那一欄的節點從比搜尋框更高的地方開始，不包起來時放大鏡、輸入欄與分類欄、
        // 右邊那一欄排在同一層，Flutter 依中心點夾角排序。打第一個字多出「清除搜索」後，輸入欄會排到放大鏡前面，網頁引擎
        // 移動輸入欄的元素，瀏覽器隨即讓它失焦，第二個字起就打不進去。
        child: Semantics(
          container: true,
          child: Container(
            height: touch ? 38 : 32 * 13 / 14,
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: focused ? c.brand : c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              boxShadow: focused
                  ? [BoxShadow(color: mix(c.brand, 0.12, const Color(0x00000000)), spreadRadius: 3 * k)]
                  : null,
            ),
            child: Row(
              children: [
                Padding(
                  padding: EdgeInsets.only(left: 9 * k, right: 6 * k),
                  child: TapIconView(TapIcon.search, size: 15 * k, color: focused ? c.brand : c.mutedFg),
                ),
                Expanded(
                  child: secondary == null
                      ? field(covered: false)
                      : ListenableBuilder(
                          listenable: secondary,
                          builder: (context, _) => field(covered: secondary.status == AnimationStatus.completed),
                        ),
                ),
                if (hasText)
                  TouchHitPad(
                    minWidth: 38,
                    minHeight: 38,
                    child: Semantics(
                      container: true,
                      button: true,
                      label: '清除搜索',
                      excludeSemantics: true,
                      onTap: widget.controller.clear,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: widget.controller.clear,
                        child: Padding(
                          padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 4 * k),
                          child: TapIconView(TapIcon.x, size: 13.5 * k, color: c.mutedFg),
                        ),
                      ),
                    ),
                  )
                else
                  SizedBox(width: 10 * k),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
