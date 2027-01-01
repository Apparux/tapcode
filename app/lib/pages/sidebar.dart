// 會話欄（手機上是抽屜）。對應 web/src/Sidebar.tsx：頂端的品牌與關閉、搜尋與幾顆快捷鈕、「会话」標題（右邊是
// 「选择多个会话」）、置頂區、連上的其他伺服器各一組（標題寫連線狀態與在等你的數量，「⋯」裡斷開或連接）、本機的
// 各專案資料夾（正在跑的數量、⋯、+）與裡面的會話列（CLI 圖示與狀態點、標題、未讀點、時間、第二行的狀態）、
// 「已结束 N 个」（右邊一次隱藏它們）、底部的「新会话」與一列小工具（设置、用量统计、本机、連線）。
// 「选择多个」（標題右邊的按鈕，電腦上 ⌘／Ctrl 點一下或 Shift 點選）之後每列換成勾選框，資料夾標題可以整個選，
// 底部換成動作列（selection_bar.dart）：置頂、恢復、隱藏、結束、刪除，各台的會話各自送到那台。
// 後端重啟停掉了會話時，清單最上面一塊提示與「全部恢复」（RestartNote，狀態在 state/restarts.dart）。
// 數字照網頁端手機版量的（app/tool/spec/measure.mjs 的 sidebar、servers、restart 情境，sidebar.mjs 的 nav 情境）；規則在
// lib/logic/（照網頁端搬的）。
//
// - 「等你回应」：在等你的會話另外列在最上面（同一個會話同時也在資料夾裡）。
// - 長按（觸控）、右鍵（滑鼠）、電腦上滑過那一列右邊的「⋯」打開那一列的選單（ui/context_menu.dart）：置顶、标为已读、
//   重命名（那一列直接換成輸入框）、管理会话、在这个项目新建会话、恢复、选择多个、比较方案、worktree、关闭、隐藏，危險的
//   （结束并隐藏、结束、删除）排在最後或收進「结束或删除…」那一層，點了先確認。資料夾標題的「⋯」與右鍵：從歷史對話繼續、
//   重命名项目（標題換成輸入框）、移除项目。
// - 同一組方案（同時做的幾個）在資料夾裡收成一項：組名那一列（有統籌時就是它）、「比较方案」，下面一列一個方案。派出去的
//   會話接在派它的會話正下方、縮排列著。
// - 清單最下面「接着之前的对话」（CLI 裡最近、還沒在 Tap-Code 開著的對話，預設收著，這台裝置記著展開了沒有），再下面
//   「已隐藏 N 个」打開「已隐藏的会话」（hidden_sessions.dart）；剛隱藏時底部浮出「已隐藏…  撤销」，6 秒後消失。
// - 在自己的 worktree 裡工作的會話：標題後面一個小標記（分支圖示加名稱，放不下時省略前面；worktree_sheets.dart 的
//   WorktreeBadge）。
// - 第一次在手機上打開會話欄：最上面那一列往右露一下動作（只示範一次，記在這台）。
// - 底部（「新会话」上面）：本機有新版本、對話解析有未識別的紀錄時各一行（sidebar_notices.dart）。
import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport, ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/events.dart';
import '../api/models.dart';
import '../cli/index.dart' show clis;
import '../logic/agent_kinds.dart' show agentNameOf, hasTranscript;
import '../logic/automations.dart' show inbox, needsLook;
import '../logic/compat.dart' show assessServerCompat;
import '../logic/context_detail.dart' show contextDetailFor;
import '../logic/dispatch.dart' show nestDispatched, treeParents;
import '../logic/format.dart';
import '../logic/machine.dart' show percentText;
import '../logic/new_draft.dart' show mergeHistory, openRecents;
import '../logic/new_session.dart' show HistoryItem, basename, historyItems, resumeArgs;
import '../logic/plans.dart';
import '../logic/pool.dart'
    show
        PoolApi,
        PoolEvent,
        PoolReplica,
        PoolReplicaIndex,
        PoolShareIndex,
        PoolSidebarBadge,
        PoolSidebarBadgeTone,
        poolPickHighestBadge,
        poolReplicaSidebarBadge,
        poolShareSidebarBadge;
import '../logic/team.dart';
import '../logic/team_flow_diagram.dart' show teamFlowDiagramSupported;
import '../logic/team_member_row.dart';
import '../logic/team_session.dart'
    show
        FallbackTeamGroup,
        excludeTeamSessions,
        fallbackTeamGroupsFromVisible,
        teamFolderDisplayName,
        teamInfoForRecord;
import '../logic/scroll_reveal.dart';
import '../logic/seen.dart';
import '../logic/selection.dart';
import '../logic/servers.dart';
import '../logic/session_actions.dart' show recovery;
import '../logic/session_list.dart';
import '../logic/session_manage.dart' show worktreeDeleteNote;
import '../logic/session_order.dart';
import '../logic/stable_sort.dart';
import '../logic/status_overview.dart' show teamWaitingCount, waitingSessions;
import '../logic/title.dart';
import '../logic/update.dart' show NoticeRunning;
import '../logic/worktree.dart' show WorktreeKind, liveWorktree, sessionWorkPath;
import '../platform/platform.dart' show isWebApp;
import '../platform/window_chrome.dart';
import '../state/client_update.dart';
import '../state/direct_client_updater.dart';
import '../state/notice_feeds.dart';
import '../state/prefs.dart';
import '../state/restarts.dart';
import '../state/self_update.dart';
import '../state/session_handles.dart';
import '../state/session_ops.dart';
import '../state/transcript_snapshot_cache.dart';
import '../state/update_all_controller.dart';
import '../state/workspace.dart';
import '../theme/color_mix.dart' show MixSpace;
import '../theme/theme.dart';
import '../ui/agent_icon.dart';
import '../ui/context_menu.dart';
import '../ui/controls.dart';
import '../ui/cursor_blink.dart';
import '../ui/drawer.dart' show TapDrawer;
import '../ui/float_portal.dart' show RouteBackScope;
import '../ui/glyph.dart';
import '../ui/harness_theme.dart';
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/menu_focus.dart' show FocusRing;
import '../ui/notch_frame.dart';
import '../ui/pixel_seam.dart';
import '../logic/settings_nav.dart' show SectionId;
import '../ui/scroll_anchor.dart';
import '../ui/state_mark.dart';
import '../ui/swipe_item.dart';
import '../ui/git_notice.dart';
import '../ui/theme_part.dart';
import '../ui/title_tip.dart';
import '../ui/toast.dart';
import '../ui/ui_scale.dart';
import '../ui/view_prefs.dart';
import 'history_list.dart' show invalidateHistory;
import 'row_browse.dart';
import 'selection_bar.dart';
import 'settings/pool_authorize_sheet.dart' show showPoolAuthorizeSheet;
import 'settings/update_all_banner.dart' show updateAllClientKindOf;
import 'server_switch.dart'
    show
        isDisconnectedRelaySpace,
        isLocalRootSpace,
        rootServerDisplayName,
        rootServerScope,
        showServerSwitch,
        workspaceLinkLabel;
import 'sidebar_notices.dart';
import 'team/team_member_avatar.dart' show teamMemberColor;
import 'team/team_member_chat_row.dart';
import 'team/team_member_menu.dart' show fallbackTeamMemberMenuEntries, showTeamMemberContextMenu;
import 'team/team_menu.dart' show fallbackTeamGroupMenuEntries, showTeamGroupContextMenu, teamsHeaderMenuEntries;
import '../platform/text_input.dart';
import 'worktree_sheets.dart' show WorktreeBadge;

/// 隱藏之後「撤销」留多久（網頁端 Sidebar.tsx 的 UNDO_MS）。
const _undoMs = 6000;

/// 數字小膠囊的字色（網頁端寫死的 white，深色主題也一樣）。
const _white = Color(0xffffffff);

/// 沒做成的說明（部分失敗時丟出，寫在底部的提示）。
class _Failed implements Exception {
  const _Failed(this.message);

  final String message;

  @override
  String toString() => message;
}

class Sidebar extends StatefulWidget {
  const Sidebar({
    super.key,
    required this.workspace,
    required this.activeId,
    required this.openIds,
    required this.onSelect,
    required this.onClose,
    required this.onNew,
    required this.onMissing,
    this.onHistory,
    this.onSettings,
    this.onRemoved,
    this.mobile = true,
    this.folds,
    this.onFoldsChanged,
    this.restart,
    this.onHidden,
    this.onManage,
    this.onCompare,
    this.onUnload,
    this.onLaunched,
    this.prefs,
    this.onScreen = true,
    this.onUpdates,
    this.onUpdateAllConfirm,
    this.onVersion,
    this.onParser,
    this.onSwitchServer,
    this.activeTeamId,
    this.onSelectTeam,
    this.onNewTeam,
    this.onTeamArchived,
    this.onInboxCount,
    this.browse,
    this.liveIds,
  });

  /// 正在查看的團隊 ID。
  final String? activeTeamId;

  /// 點選側欄團隊列時切換至團隊群聊視圖。
  final ValueChanged<TeamSummary>? onSelectTeam;

  /// 新建團隊協作（可指定所屬專案）。
  final ValueChanged<Project?>? onNewTeam;

  /// 側欄右鍵或設定面板歸檔團隊後通知工作區收起該團隊視圖。
  final ValueChanged<String>? onTeamArchived;

  /// 定時任務待看數量變更通知，供窄軌道同步角標。
  final ValueChanged<int>? onInboxCount;

  /// 電腦上按住記號上下滑時翻看到哪一個會話（pages/row_browse.dart）；手機沒有。
  final RowBrowse? browse;

  /// 會話欄看得到（手機上是抽屜打開了）：第一次打開時最上面那一列往右露一下動作，告訴你可以滑（網頁端的 onScreen）。
  final bool onScreen;

  /// 底部「有新版本」那一行：打開設定「版本与更新」的執行內核；沒給時不列那一行。
  final VoidCallback? onUpdates;

  /// 底部「全部更新」按鈕：打開設定「版本与更新」並直接進入確認介面。
  final VoidCallback? onUpdateAllConfirm;

  /// 會話欄上的版本號：打開設定的「版本与更新」；沒給時不寫版本號。
  final VoidCallback? onVersion;

  final VoidCallback? onSwitchServer;

  /// 底部「对话解析有未识别的记录」那一行：打開設定的「对话解析」裡那個 CLI；沒給時不列那一行。
  final ValueChanged<String>? onParser;

  /// 打開「已隐藏的会话」（清單最下面的「已隐藏 N 个」）；沒給時不列那一行。
  final VoidCallback? onHidden;

  /// 打開這個會話的「管理会话」（選單的「管理会话…」）；沒給時先提示。
  final ValueChanged<Session>? onManage;

  /// 打開「比较方案」：那一組的某個會話與組的 compare.id（方案組的「比较方案」、選單的「比较方案」）。
  final void Function(Session session, String group)? onCompare;

  /// 關掉一個開著的會話（選單的「关闭」）：只是不再保持掛載，CLI 繼續跑。
  final ValueChanged<String>? onUnload;

  /// 恢復、「接着之前的对话」開好了新的執行：換過去，記住這次的項目與 CLI（網頁端 App.tsx 的 launch）。
  final ValueChanged<Session>? onLaunched;

  /// 這台的偏好：「接着之前的对话」展開了沒有。沒給時自己記（不存）。
  final Prefs? prefs;

  final Workspace workspace;

  /// 手機版（抽屜）還是電腦版（固定在左邊）：頂端、快捷列、底部列不同（網頁端 Sidebar.tsx 的 mobile）。
  final bool mobile;

  /// 正在看的會話。
  final String? activeId;

  /// 打開著的會話（列上左邊那道短線）。
  final Set<String> openIds;

  /// 已掛載並持續接收即時更新的會話（預取時略過，避免重複下載）。
  final Set<String>? liveIds;
  final ValueChanged<Session> onSelect;
  final VoidCallback onClose;

  /// 新會話（在某個專案裡，或不指定）。
  final ValueChanged<Project?> onNew;

  /// 歷史對話（某個專案的，或不指定）：打開新会话頁的「历史对话」。沒給時先提示。
  final ValueChanged<Project?>? onHistory;

  /// 應用裡還沒有的功能（搜尋、定時任務…）：說一聲，請使用者到網頁端。
  final ValueChanged<String> onMissing;

  /// 打開設定（底部的「设置」；那台伺服器一組的管理連線與重新連接，打開「服务器」裡那一台）。沒給時先提示。
  final void Function({String? server})? onSettings;

  void _settings({String? server}) {
    final open = onSettings;
    open == null ? onMissing(server == null ? '设置' : '服务器') : open(server: server);
  }

  /// 一次刪除、隱藏了這些會話（不再保持掛載；正在看的那個被拿掉時離開它，網頁端 App.tsx 的 actions.batch）。
  final ValueChanged<Set<String>>? onRemoved;

  /// 收起的資料夾、展開了「已结束」的資料夾：工作區給的話跟頂欄的左右滑換會話共用一份（照看得到的列走）；沒給時
  /// 自己記。
  final NavFolds? folds;

  /// 折疊狀態變更時通知外部持久化至 [Prefs]。
  final VoidCallback? onFoldsChanged;

  /// 後端重啟停掉了幾個會話：清單最上面一塊提示，一鍵全部恢復（見 [RestartNote]、state/restarts.dart）。
  final RestartPrompt? restart;

  @override
  State<Sidebar> createState() => SidebarState();
}

enum _ListFilter { all, active, waiting }

/// 手機抽屜完全收合時給內層 [ListenableBuilder] 掛載的靜止監聽源，避免背景 `workspace` 通知觸發子樹重建。
class _InertListenable implements Listenable {
  const _InertListenable();

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}

class SidebarState extends State<Sidebar> {
  /// 收起的資料夾、伺服器、團隊（`team:<id>`）與展開了「已结束」的資料夾，透過 [Prefs] 依直連伺服器持久化。
  late final _collapsed = widget.folds?.collapsed ?? {...?widget.prefs?.sidebarCollapsed};
  late final _endedOpen = widget.folds?.endedOpen ?? {...?widget.prefs?.endedOpen};

  /// 左側欄已展開「已休假（N）」成員分組的團隊 ID（預設折疊；摘要輪詢刷新時不重置）。
  final _teamVacationOpen = <String>{};

  /// 左側欄已展開「待命与未启动 (K)」成員分組的團隊 ID（≥5 人團隊預設收攏無任務無異常待命成員）。
  final _teamStandbyOpen = <String>{};

  /// 手機多團隊情境下使用者手動切換過的團隊 ID（未手動切換過的非活躍團隊預設收合）。
  final _mobileTeamToggled = <String>{};

  /// 會話列表微篩選：預設為「全部」（所有項目留在原位，各項目內已結束會話預設收合於「已结束 N 个」）；「活跃」僅顯示運行中與已休眠會話；「待处理」僅顯示待處理告警。
  var _filter = _ListFilter.all;

  /// 會話排序模式：項目按活躍 / 固定項目順序 / 扁平時間線（項目內會話一律按會話名、CLI、建立時間穩定排列）。
  NavSort get _sort => _effectivePrefs.sidebarSort;
  set _sort(NavSort value) => _effectivePrefs.sidebarSort = value;

  /// 桌面端雙擊標題改名計時（不用 GestureDetector.onDoubleTap，避免單擊多等 300ms）。
  String? _lastTapId;
  int _lastTapAt = 0;

  /// 測試未提供 [widget.prefs] 時的後備偏好實例（僅建立一次並於 dispose 釋放）。
  Prefs? _fallbackPrefs;
  Prefs get _effectivePrefs => widget.prefs ?? (_fallbackPrefs ??= Prefs.memory());

  /// 外部「在侧栏中定位」請求的會話 ID 與各列 BuildContext 索引。
  final _rowContexts = <String, BuildContext>{};

  static const _hoverPrefetchDelay = Duration(milliseconds: 80);
  Timer? _prefetchHoverTimer;
  String? _prefetchHoverSessionId;

  bool _canPrefetchSession(Session? session) {
    if (session == null || _selecting || !widget.onScreen) return false;
    if (widget.activeTeamId == null && session.id == widget.activeId) return false;
    final mountedIds =
        widget.liveIds ?? (widget.mobile && widget.activeTeamId == null ? widget.openIds : const <String>{});
    if (mountedIds.contains(session.id)) return false;
    if (!hasTranscript(session.agent)) return false;
    if (widget.workspace.isProjectRemoving(session.projectId)) return false;
    final space = widget.workspace.spaceOf(session.id);
    if (space == null || TranscriptSnapshotCache.shared.isLive(space, session.id)) return false;
    return true;
  }

  void _cancelPrefetchHover([String? sessionId]) {
    if (sessionId != null && _prefetchHoverSessionId != sessionId) return;
    _prefetchHoverTimer?.cancel();
    _prefetchHoverTimer = null;
    _prefetchHoverSessionId = null;
  }

  void _prefetchSessionNow(Session? session) {
    if (!_canPrefetchSession(session)) return;
    _cancelPrefetchHover(session!.id);
    final space = widget.workspace.spaceOf(session.id);
    if (space == null) return;
    unawaited(TranscriptSnapshotCache.shared.prefetch(space, session.id, agent: session.agent));
  }

  void _scheduleSessionHoverPrefetch(Session? session) {
    if (!_canPrefetchSession(session)) return;
    final target = session!;
    if (_prefetchHoverSessionId == target.id && _prefetchHoverTimer?.isActive == true) return;
    _cancelPrefetchHover();
    _prefetchHoverSessionId = target.id;
    _prefetchHoverTimer = Timer(_hoverPrefetchDelay, () {
      _prefetchHoverTimer = null;
      _prefetchHoverSessionId = null;
      if (!mounted) return;
      _prefetchSessionNow(target);
    });
  }

  /// 正在翻看的那一個：突出的那一列先跟著它走，放開才真的打開。
  String? get _browsing => _framed ? widget.browse?.value : null;

  /// 這一列是不是畫成正在看的（翻看時是指標停著的那一列）。
  bool _isShown(String sessionId, {bool member = false}) {
    if (_browsing case final browsing?) return browsing == sessionId;
    return (!member || widget.activeTeamId == null) && sessionId == widget.activeId;
  }

  void _browseChanged() {
    if (mounted) setState(() {});
  }

  /// 上一次時鐘簽名：僅在實際顯示的時間／狀態字樣改變時才觸發 setState（L6 省電減抖）。
  String _clockSig = '';

  /// 上一次回報的定時任務待看數。
  int _reportedInbox = -1;

  /// 手機抽屜完全收合期間快取的子樹：略過背景輸出與無關通知的重建，抽屜露出當幀立即丟棄並以最新狀態重畫。
  static const _inertListenable = _InertListenable();
  Widget? _offscreenCache;
  Widget? _offscreenInnerCache;
  List<Object?>? _offscreenToken;
  var _wasDrawerShown = true;
  var _pendingRevealActive = false;

  static List<Object?> _offscreenTokenOf(Workspace workspace) => [
    workspace.servers.active?.id,
    workspace.servers.list.length,
    for (final s in workspace.spaces) ...[s, s.structuralRevision, s.loaded, s.link, s.info, s.bootedAt],
  ];

  static bool _sameOffscreenToken(List<Object?>? a, List<Object?> b) {
    if (a == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static const _teamsSectionFoldKey = 'teams:section';
  static const _localServerFoldKey = 'server:local';

  void _setServerScope(String? scope) {
    final normalized = scope == null || scope.isEmpty ? null : scope;
    if (_effectivePrefs.sidebarServerScope == normalized) return;
    setState(() {
      _effectivePrefs.sidebarServerScope = normalized;
    });
  }

  void _openManageServers() {
    _effectivePrefs.settingsSection = SectionId.servers.name;
    if (widget.onSettings != null) {
      widget.onSettings!(server: '');
    } else {
      widget.onMissing('服务器');
    }
  }

  Future<void> _openServerSwitcher(Link displayLink, String? activeScope) async {
    final workspace = widget.workspace;
    final previous = workspace.servers.active;
    final selected = await showServerSwitch(
      context,
      workspace.servers,
      link: displayLink,
      workspace: workspace,
      serverScope: activeScope,
      onSelectScope: _setServerScope,
      onManageServers: _openManageServers,
    );
    if (selected == null || !mounted) return;
    FocusManager.instance.primaryFocus?.unfocus();
    widget.prefs?.drafts.flush();
    if (widget.mobile) widget.onClose();
    try {
      await workspace.switchTo(
        selected.id,
        unmount: () async {
          await WidgetsBinding.instance.endOfFrame;
        },
      );
      if (mounted && previous != null && previous.id != selected.id) {
        showToast(
          context,
          '已切换到「${selected.name}」',
          note: '草稿与登录凭据已保留',
          action: (label: '撤销', run: () => unawaited(workspace.switchTo(previous.id))),
          close: '关闭提示',
        );
      }
    } catch (error) {
      if (mounted) showGitNotice(context, '切换失败：$error');
    }
  }

  void _saveFolds() {
    widget.onFoldsChanged?.call();
    if (widget.folds == null && widget.prefs != null) {
      widget.prefs!.sidebarCollapsed = {..._collapsed};
      widget.prefs!.endedOpen = {..._endedOpen};
    }
  }

  static String _teamFoldKey(String teamId) => 'team:$teamId';

  bool _isTeamFolded(String teamId, {int totalTeams = 1, int alerts = 0, bool hasActiveMember = false}) {
    if (_filter == _ListFilter.waiting && alerts > 0) return false;
    final key = _teamFoldKey(teamId);
    if (_collapsed.contains(key)) return true;
    // 手機有多個團隊時，預設折起非活躍且無告警的團隊（使用者點開後即記入 _mobileTeamToggled）。
    if (widget.mobile &&
        totalTeams > 1 &&
        !_mobileTeamToggled.contains(teamId) &&
        widget.activeTeamId != teamId &&
        !hasActiveMember &&
        alerts == 0) {
      return true;
    }
    return false;
  }

  void _toggleTeamFold(String teamId, {int totalTeams = 1, int alerts = 0, bool hasActiveMember = false}) {
    final currentlyFolded = _isTeamFolded(
      teamId,
      totalTeams: totalTeams,
      alerts: alerts,
      hasActiveMember: hasActiveMember,
    );
    final key = _teamFoldKey(teamId);
    setState(() {
      _mobileTeamToggled.add(teamId);
      if (currentlyFolded) {
        _collapsed.remove(key);
      } else {
        _collapsed.add(key);
      }
    });
    _saveFolds();
  }

  /// 外部呼叫（如頁籤右鍵「在侧栏中定位」）：自動解除篩選、展開所在折疊群組並滾動至目標列。
  void locateSession(String id) {
    final session = widget.workspace.session(id);
    if (session == null) return;
    var foldsChanged = false;
    setState(() {
      if (_filter != _ListFilter.all) _filter = _ListFilter.all;
      final scope = _effectivePrefs.sidebarServerScope;
      if (scope != null) {
        final server = session.server;
        final matches = scope == rootServerScope ? (server == null || server.isEmpty) : server == scope;
        if (!matches) _effectivePrefs.sidebarServerScope = null;
      }
      if ((session.teamId ?? '').isNotEmpty) {
        if (_collapsed.remove(_teamsSectionFoldKey)) foldsChanged = true;
        if (_collapsed.remove(_teamFoldKey(session.teamId!))) foldsChanged = true;
        _mobileTeamToggled.add(session.teamId!);
      } else {
        if (session.server != null && session.server!.isNotEmpty) {
          if (_collapsed.remove(serverKey(session.server!))) foldsChanged = true;
        } else if (_collapsed.remove(_localServerFoldKey)) {
          foldsChanged = true;
        }
        if ((session.ownerProjectId ?? '').isNotEmpty) {
          if (_collapsed.remove(_localServerFoldKey)) foldsChanged = true;
          if (_collapsed.remove(session.ownerProjectId!)) foldsChanged = true;
          if (!isLiveSession(session) && _endedOpen.add(session.ownerProjectId!)) foldsChanged = true;
        }
        if (session.projectId.isNotEmpty && _collapsed.remove(session.projectId)) {
          foldsChanged = true;
        }
        final orphanKey = session.server != null && session.server!.isNotEmpty
            ? 'unknown:${session.server}'
            : 'unknown';
        if (_collapsed.remove(orphanKey)) foldsChanged = true;
        if (_endedOpen.remove(orphanClosedKey(orphanKey))) foldsChanged = true;
        final compareId = session.compare?.id;
        if (compareId != null && compareId.isNotEmpty && _collapsed.remove('compare:$compareId')) {
          foldsChanged = true;
        }
        if (!isLiveSession(session) && session.projectId.isNotEmpty && _endedOpen.add(session.projectId)) {
          foldsChanged = true;
        }
      }
    });
    if (foldsChanged) _saveFolds();
    WidgetsBinding.instance.addPostFrameCallback((_) => _revealSession(id));
  }

  /// 外部呼叫（如頁籤右鍵「重命名」或桌面 F2）：定位該會話並進入行內改名模式。
  void startRename(String id) {
    final session = widget.workspace.session(id);
    if (session == null || _selecting) return;
    locateSession(id);
    final where = (session.pinnedAt ?? 0) != 0 ? 'pinned' : (_sort == NavSort.timeline ? 'timeline' : 'folder');
    setState(() => _renaming = (id: id, where: where));
  }

  void _revealSession(String id, {bool retry = true}) {
    if (!mounted || !_scroll.hasClients) {
      if (_revealAll) setState(() => _revealAll = false);
      return;
    }
    final ctx = _rowContexts[id];
    RenderBox? row;
    double? top;
    final position = _scroll.position;
    if (ctx != null && ctx.mounted) {
      final box = ctx.findRenderObject();
      if (box is RenderBox && box.attached && box.hasSize) {
        final viewport = RenderAbstractViewport.maybeOf(box);
        if (viewport != null) {
          row = box;
          top = viewport.getOffsetToReveal(box, 0).offset - position.pixels;
        }
      }
    }
    if (row == null || top == null) {
      if (retry && !_revealAll) {
        setState(() => _revealAll = true);
        WidgetsBinding.instance.addPostFrameCallback((_) => _revealSession(id, retry: false));
      } else if (_revealAll) {
        setState(() => _revealAll = false);
      }
      return;
    }
    final target = revealOffset(
      pixels: position.pixels,
      top: top,
      height: row.size.height,
      view: position.viewportDimension,
      margin: 8 * _px,
      min: position.minScrollExtent,
      max: position.maxScrollExtent,
    );
    if (target != null) position.jumpTo(target);
    if (_revealAll) setState(() => _revealAll = false);
  }

  late Timer _clock;

  /// 滑鼠操作（網頁端的 `(pointer: fine)`）：清單緊一點（一列 30、標題 26、資料夾那一列 28），滑過有底色，
  /// 資料夾的按鈕滑過才出現。觸控照原本的高度，好按。
  bool get _fine => !UiScale.touchOf(context);

  /// 滑鼠停在哪個資料夾的那一列上（它的「⋯」「+」才出現）。
  String? _hoverFolder;

  /// 本機有歷史對話的功能（/info 的 capabilities.history）才放「历史对话」的入口。
  bool get _history => widget.workspace.spaces.firstOrNull?.capabilities['history'] == true;

  /// 「定时任务」上「N 个要看」：收件箱裡在等你的、做完了還沒人看過的（網頁端 App.tsx 的 automations.count）。
  int get _inboxCount => inbox(widget.workspace.sessions).runs.where(needsLook).length;

  void _openHistory(Project? project) {
    final open = widget.onHistory;
    open == null ? widget.onMissing('历史对话') : open(project);
  }

  /// 往右滑開了動作的那一列（同時只開一列）。
  String? _swiped;

  /// 第一次在手機上打開會話欄：最上面那一列（[_firstRow]）往右露一下動作（網頁端 Sidebar.tsx 的 peek）。打開 0.7 秒後
  /// 開始、記在這台（只示範一次），1.8 秒後收掉。
  var _peek = false;
  Timer? _peekWait;
  Timer? _peekEnd;
  String? _firstRow;

  /// 示範過了：記在偏好裡；沒有偏好時（測試）當成示範過，跟網頁端讀不到 localStorage 時一樣。
  bool get _hinted => widget.prefs?.swipeHinted ?? true;

  /// 能滑（手機排法、不在選擇）、看得到、清單讀到了、還沒示範過：0.7 秒後露一下；條件不成立了就不等了。
  void _peekCheck(bool loaded) {
    final want = widget.mobile && !_selecting && widget.onScreen && loaded && !_hinted;
    if (!want) {
      _peekWait?.cancel();
      _peekWait = null;
      return;
    }
    if (_peekWait != null || _peek) return;
    _peekWait = Timer(const Duration(milliseconds: 700), () {
      _peekWait = null;
      if (!mounted) return;
      widget.prefs?.swipeHinted = true;
      setState(() => _peek = true);
      _peekEnd = Timer(const Duration(milliseconds: 1800), () {
        if (mounted) setState(() => _peek = false);
      });
    });
  }

  /// 剛隱藏的會話：底部浮著一條「已隐藏…」可以撤銷，6 秒後收起；失敗時寫原因（不能撤銷）。
  ({List<String> ids, String text, String? error})? _undo;
  Timer? _undoTimer;
  int _now = DateTime.now().millisecondsSinceEpoch;

  /// 正在一次隱藏已結束會話的那個資料夾（「已结束 N 个」右邊的按鈕停用）。
  String? _hiding;

  /// 選擇模式（網頁端的 selecting、selected、anchor）：選中的會話（每段工作一列）與 Shift 點選的起點。
  var _selecting = false;
  Set<String> _selected = const {};
  String? _anchor;

  /// 動作列換成了確認、伺服器的選單開著：Esc 先給它們。
  var _barConfirming = false;
  var _menuOpen = false;

  /// 這一次畫出來的清單：畫面上的順序（Shift 點選照它）、能選的會話（全選只含展開可見列，手動勾選折疊群組／已結束亦納入 _allSelectable）。
  List<String> _order = const [];
  List<Session> _selectable = const [];
  List<Session> _allSelectable = const [];

  /// 本機：第一台記住的伺服器（重啟提示、連線狀態、「选择多个」照它的功能）。
  ServerSpace? get _local => widget.workspace.spaces.firstOrNull;

  UpdateAllController? _retainedUpdateAll;

  UpdateAllController _updateAllControllerFor(ServerSpace local, UpdateFeed feed, String key) {
    final ctrl = updateAllControllerOf(
      local.api,
      backendKey: key,
      prefs: _effectivePrefs,
      clientKind: updateAllClientKindOf(web: isWebApp),
      ownClientVersion: ownClientVersion,
      ownClientBuild: ownClientBuild,
      refreshSummary: feed.refresh,
      clientUpdate: ClientUpdate.instance,
      selfUpdate: SelfUpdateController.instance,
      resolveDesktopDownload: (target) => DirectClientUpdater.instance.resolveDownload(target),
      isBusy: () => ClientUpdate.instance.busy,
    );
    if (_retainedUpdateAll != null && !identical(_retainedUpdateAll, ctrl)) {
      _retainedUpdateAll!.releaseSources(this);
    }
    _retainedUpdateAll = ctrl;
    ctrl.bindSources(
      holder: this,
      feed: feed,
      connection: widget.workspace,
      isConnected: () => local.link == Link.online,
      readInfo: () => local.info,
      updater: DirectClientUpdater.instance,
      web: isWebApp,
      syncImmediately: false,
    );
    return ctrl;
  }

  /// 後端能隱藏會話、一次處理多個會話時，才有「选择多个」與隱藏（/info 的 capabilities.batch）。
  bool get _batchable => _local?.capabilities['batch'] == true;

  /// 後端能改名、移除項目時，資料夾的選單裡才有這兩項（/info 的 capabilities.projectEdit）。
  bool get _projectEdit => _local?.capabilities['projectEdit'] == true;

  /// 本機是否支援本地專案遠端執行授權（開啟核心池且支援反向通道或已新增遠端伺服器）。
  bool get _canAuthorizeLocalProjects =>
      _local?.capabilities['kernelPool'] == true &&
      (_local?.capabilities['kernelPoolReverse'] == true || widget.workspace.relays.isNotEmpty);

  ServerSpace? _poolSharesSpace;
  PoolShareIndex _localShareIndex = PoolShareIndex.empty;
  var _loadingLocalPoolShares = false;
  var _pendingLocalPoolSharesReload = false;
  Timer? _poolSharesDebounce;

  // 各伺服器（'' 代表本機，其餘為遠端 group）的共享副本對照表：只在有 kernelPool 能力時於載入讀一次，
  // 之後依 pool 事件與會話由忙轉閒／結束合併防抖更新，不輪詢。
  final Map<String, ServerSpace> _poolReplicaSpaces = {};
  final Map<String, void Function(Map<String, dynamic>)> _poolReplicaListeners = {};
  final Map<String, PoolReplicaIndex> _poolReplicaIndexes = {};
  final Set<String> _loadingPoolReplicas = {};
  final Set<String> _pendingPoolReplicaFull = {};
  final Map<String, Set<String>> _pendingPoolReplicaIds = {};
  final Map<String, Timer> _poolReplicaDebounces = {};
  Map<String, ({bool running, bool busy})> _poolSessionRunState = const {};
  Map<String, List<PoolReplica>> _remoteReplicasByShareId = const {};
  Map<String, String> _projectPathByKey = const {};

  void _rebuildRemoteReplicasByShareId() {
    final map = <String, List<PoolReplica>>{};
    for (final entry in _poolReplicaIndexes.entries) {
      if (entry.key.isEmpty) continue; // 本機自己的副本不算 A 端派到遠端的副本。
      for (final shareEntry in entry.value.byShareId.entries) {
        (map[shareEntry.key] ??= []).addAll(shareEntry.value);
      }
    }
    _remoteReplicasByShareId = map;
  }

  void _onLocalPoolEvent(Map<String, dynamic> message) {
    final event = PoolEvent.fromMessage(message);
    if (event != null && event.affectsShares) {
      if (_loadingLocalPoolShares) {
        _pendingLocalPoolSharesReload = true;
        return;
      }
      _poolSharesDebounce?.cancel();
      _poolSharesDebounce = Timer(const Duration(milliseconds: 250), () {
        _poolSharesDebounce = null;
        if (mounted) unawaited(_loadLocalPoolShares());
      });
    }
  }

  void _syncLocalPoolShares() {
    final local = _local;
    final hasPool = local != null && local.capabilities['kernelPool'] == true;
    if (!hasPool) {
      if (_poolSharesSpace != null) {
        _poolSharesSpace!.unlisten(_onLocalPoolEvent);
        _poolSharesDebounce?.cancel();
        _poolSharesDebounce = null;
        _pendingLocalPoolSharesReload = false;
        _poolSharesSpace = null;
        _localShareIndex = PoolShareIndex.empty;
      }
    } else if (_poolSharesSpace != local) {
      _poolSharesSpace?.unlisten(_onLocalPoolEvent);
      _poolSharesDebounce?.cancel();
      _poolSharesDebounce = null;
      _pendingLocalPoolSharesReload = false;
      _poolSharesSpace = local;
      local.listen(_onLocalPoolEvent);
      unawaited(_loadLocalPoolShares());
    }
    _syncPoolReplicas();
  }

  void _syncPoolReplicas() {
    final desired = <String, ServerSpace>{};
    final local = _local;
    if (local != null && local.capabilities['kernelPool'] == true) {
      desired[''] = local;
    }
    for (final space in widget.workspace.groups) {
      final key = space.group;
      if (key == null || key.isEmpty) continue;
      if (space.capabilities['kernelPool'] == true && space.link == Link.online) {
        desired[key] = space;
      }
    }
    final staleKeys = [
      for (final key in _poolReplicaSpaces.keys)
        if (!desired.containsKey(key)) key,
    ];
    var changed = false;
    for (final key in staleKeys) {
      final space = _poolReplicaSpaces.remove(key);
      final listener = _poolReplicaListeners.remove(key);
      if (space != null && listener != null) space.unlisten(listener);
      _poolReplicaDebounces.remove(key)?.cancel();
      _pendingPoolReplicaFull.remove(key);
      _pendingPoolReplicaIds.remove(key);
      if (_poolReplicaIndexes.remove(key) != null) changed = true;
    }
    for (final entry in desired.entries) {
      final key = entry.key;
      final space = entry.value;
      if (_poolReplicaSpaces[key] == space) continue;
      final prev = _poolReplicaSpaces[key];
      final prevListener = _poolReplicaListeners[key];
      if (prev != null && prevListener != null) prev.unlisten(prevListener);
      _poolReplicaDebounces.remove(key)?.cancel();
      _pendingPoolReplicaFull.remove(key);
      _pendingPoolReplicaIds.remove(key);
      void listener(Map<String, dynamic> message) {
        final event = PoolEvent.fromMessage(message);
        if (event == null || !event.affectsReplicas) return;
        final id = event.replicaId;
        if (!event.refresh && id != null && id.isNotEmpty) {
          _schedulePoolReplicaReload(key, space, replicaId: id);
        } else {
          _schedulePoolReplicaReload(key, space, full: true);
        }
      }

      _poolReplicaSpaces[key] = space;
      _poolReplicaListeners[key] = listener;
      space.listen(listener);
      unawaited(_drainPoolReplicas(key, space, forceFull: true));
    }
    if (changed) _rebuildRemoteReplicasByShareId();
  }

  /// 追蹤副本會話的忙閒與運行狀態變化：由忙碌轉為不忙碌或結束時，只重讀該會話對應的單一副本
  /// （`GET /pool/replicas?id=…`），合併短時間內的多次變化，不掃描其他副本。
  void _trackPoolSessionTransitions(List<Session> sessions) {
    final next = <String, ({bool running, bool busy})>{};
    for (final session in sessions) {
      final key = '${session.server ?? ''}:${session.id}';
      final curr = (running: session.status == 'running', busy: isSessionBusy(session, _now));
      next[key] = curr;
      final prev = _poolSessionRunState[key];
      if (prev == null) continue;
      final becameIdle = prev.busy && !curr.busy;
      final ended = prev.running && !curr.running;
      if (!becameIdle && !ended) continue;
      final serverKey = session.server ?? '';
      final space = _poolReplicaSpaces[serverKey];
      if (space == null) continue;
      final projPath = _projectPathByKey['$serverKey:${session.projectId}'];
      final workDir = sessionWorkPath(session.worktree, projPath, session.directory);
      final replicaId = (session.poolReplicaId != null && session.poolReplicaId!.isNotEmpty)
          ? session.poolReplicaId
          : _poolReplicaIndexes[serverKey]?.matchSession(session, workDir)?.id;
      if (replicaId != null && replicaId.isNotEmpty) {
        _schedulePoolReplicaReload(serverKey, space, replicaId: replicaId);
      }
    }
    _poolSessionRunState = next;
  }

  void _schedulePoolReplicaReload(String key, ServerSpace space, {bool full = false, String? replicaId}) {
    if (_poolReplicaSpaces[key] != space) return;
    if (full) {
      _pendingPoolReplicaFull.add(key);
      _pendingPoolReplicaIds.remove(key);
    } else if (replicaId != null && replicaId.isNotEmpty && !_pendingPoolReplicaFull.contains(key)) {
      (_pendingPoolReplicaIds[key] ??= {}).add(replicaId);
    } else {
      return;
    }
    if (_loadingPoolReplicas.contains(key)) {
      // 讀取進行中：已記進待補讀集合，等目前這輪完成後立刻補讀一次，避免丟失事件。
      return;
    }
    _poolReplicaDebounces[key]?.cancel();
    _poolReplicaDebounces[key] = Timer(const Duration(milliseconds: 250), () {
      _poolReplicaDebounces.remove(key);
      if (mounted && _poolReplicaSpaces[key] == space) {
        unawaited(_drainPoolReplicas(key, space));
      }
    });
  }

  Future<void> _loadLocalPoolShares() async {
    final local = _local;
    if (local == null) return;
    if (_loadingLocalPoolShares) {
      _pendingLocalPoolSharesReload = true;
      return;
    }
    _loadingLocalPoolShares = true;
    try {
      final list = await PoolApi(local.api).listShares();
      if (mounted && _poolSharesSpace == local) {
        setState(() {
          _localShareIndex = PoolShareIndex.fromShares(list.shares);
        });
      }
    } catch (_) {
      // 讀不到時保持現狀，不影響側欄會話清單。
    } finally {
      _loadingLocalPoolShares = false;
      final rerun = _pendingLocalPoolSharesReload;
      _pendingLocalPoolSharesReload = false;
      if (rerun && mounted && _poolSharesSpace == local) {
        unawaited(_loadLocalPoolShares());
      }
    }
  }

  Future<void> _drainPoolReplicas(String key, ServerSpace space, {bool forceFull = false}) async {
    if (_loadingPoolReplicas.contains(key)) {
      if (forceFull) {
        _pendingPoolReplicaFull.add(key);
        _pendingPoolReplicaIds.remove(key);
      }
      return;
    }
    final doFull = forceFull || _pendingPoolReplicaFull.remove(key);
    final ids = doFull ? const <String>[] : (_pendingPoolReplicaIds.remove(key)?.toList() ?? const <String>[]);
    if (!doFull && ids.isEmpty) return;
    _loadingPoolReplicas.add(key);
    try {
      final api = PoolApi(space.api);
      if (doFull) {
        final list = await api.listReplicas();
        if (mounted && _poolReplicaSpaces[key] == space) {
          setState(() {
            _poolReplicaIndexes[key] = PoolReplicaIndex.fromReplicas(list.replicas);
            _rebuildRemoteReplicasByShareId();
          });
        }
      } else {
        for (final id in ids) {
          if (!mounted || _poolReplicaSpaces[key] != space) break;
          try {
            final list = await api.listReplicas(id: id);
            if (mounted && _poolReplicaSpaces[key] == space) {
              setState(() {
                final current = _poolReplicaIndexes[key] ?? PoolReplicaIndex.empty;
                _poolReplicaIndexes[key] = current.mergeSingle(id, list.replicas);
                _rebuildRemoteReplicasByShareId();
              });
            }
          } catch (_) {
            // 單筆讀不到時維持現狀，繼續處理其餘待重讀副本。
          }
        }
      }
    } catch (_) {
      // 讀不到時維持現狀，不影響側欄。
    } finally {
      _loadingPoolReplicas.remove(key);
      final hasMore = _pendingPoolReplicaFull.contains(key) || (_pendingPoolReplicaIds[key]?.isNotEmpty ?? false);
      if (hasMore && mounted && _poolReplicaSpaces[key] == space && !_poolReplicaDebounces.containsKey(key)) {
        unawaited(_drainPoolReplicas(key, space));
      }
    }
  }

  Widget _poolBadgePill(TapColors c, PoolSidebarBadge badge) {
    final (Color bg, Color fg) = switch (badge.tone) {
      PoolSidebarBadgeTone.warning => (c.warning.withValues(alpha: 0.16), c.warning),
      PoolSidebarBadgeTone.brand => (c.brand.withValues(alpha: 0.14), c.brand),
      PoolSidebarBadgeTone.neutral => (c.muted, c.mutedFg),
    };
    return Semantics(
      label: badge.semantics,
      excludeSemantics: true,
      child: Container(
        height: 16 * _px,
        padding: EdgeInsets.symmetric(horizontal: 5 * _px),
        alignment: Alignment.center,
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
        child: Text(
          badge.label,
          maxLines: 1,
          style: TapText.sans(10 * _px, height: 14 * _px, weight: FontWeight.w600, letterSpacing: noSpacing, color: fg),
        ),
      ),
    );
  }

  /// 改名中的那一列：同一個會話可能同時列在「等你回应」與資料夾裡，只換打開選單的那一列（兩列都換成輸入框的話，後面
  /// 那個搶走焦點，前面那個一離開輸入框就結束改名）。
  ({String id, String where})? _renaming;

  /// 正在改名的資料夾（項目 ID）。
  String? _renamingProject;

  /// 正在改名的團隊（團隊 ID）。
  String? _renamingTeam;

  /// 滑鼠停著的那一列（`where:會話`，電腦上右邊浮出「⋯」）。
  String? _hoverRow;

  /// 鍵盤焦點在裡面的那一列（那一列或它的「⋯」）：「⋯」也建出來，Tab 移得到（網頁端一直在、透明）。
  String? _focusRow;

  /// 「接着之前的对话」：CLI 裡最近的對話（本機的；一分鐘內不再讀）、正在恢復的那一段（`CLI:對話`）。
  List<HistoryItem>? _recentHistory;
  int _historyAt = 0;
  var _historyLoading = false;
  String? _resuming;

  /// 沒有偏好時，「接着之前的对话」展開了沒有。
  var _recentOpen = false;

  bool get _recentShown => widget.prefs?.recentOpen ?? _recentOpen;

  /// 回到前景時重讀「接着之前的对话」（讀過一分鐘以上才讀）。
  late final AppLifecycleListener _life;

  /// 會話清單的捲動；正在看的那一列（可能同時在「等你回应」與資料夾裡，各一列）登記在 [_activeRows]。
  final _scroll = ScrollController();
  final _activeRows = <BuildContext>{};

  /// 團隊成員列在一行與兩行之間切換時，捲動、選單開著、按著或正要點擊的當下先不變。
  final _rowHold = RowHeightHold();

  /// 正在看的那一列離得遠、還沒排出來：這一格把整份清單排出來（之後照常只排看得到的附近）。
  var _revealAll = false;

  /// 換了正在看的會話（用快捷鍵、手機上左右滑標題、或第一次畫出會話欄）：畫好之後把那一列捲進看得到的地方（網頁端
  /// Sidebar.tsx 的 `useEffect(…, [activeId])`；已經看得到就不動）。離得遠、還沒排出來時，先把整份清單排出來再捲。
  void _revealActive({bool retry = true}) {
    if (!mounted) return;
    if (!_scroll.hasClients || widget.activeId == null) {
      if (_revealAll) setState(() => _revealAll = false);
      return;
    }
    final position = _scroll.position;
    RenderBox? row;
    double? top;
    for (final context in _activeRows) {
      if (!context.mounted) continue;
      final box = context.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) continue;
      final viewport = RenderAbstractViewport.maybeOf(box);
      if (viewport == null) continue;
      // 這一列的上緣離看得到的範圍上緣多遠（上面那一列優先，跟網頁端 querySelector 找到的第一列一樣）。
      final at = viewport.getOffsetToReveal(box, 0).offset - position.pixels;
      if (top == null || at < top) {
        row = box;
        top = at;
      }
    }
    if (row == null || top == null) {
      if (retry && !_revealAll) {
        setState(() => _revealAll = true);
        WidgetsBinding.instance.addPostFrameCallback((_) => _revealActive(retry: false));
      } else if (_revealAll) {
        setState(() => _revealAll = false);
      }
      return;
    }
    final target = revealOffset(
      pixels: position.pixels,
      top: top,
      height: row.size.height,
      view: position.viewportDimension,
      margin: 8 * _px,
      min: position.minScrollExtent,
      max: position.maxScrollExtent,
    );
    if (target != null) position.jumpTo(target);
    if (_revealAll) setState(() => _revealAll = false);
  }

  String _computeClockSig(int now) {
    final buf = StringBuffer();
    final sessions = widget.workspace.sessions;
    for (final s in sessions) {
      if (s.hiddenAt != null && s.id != widget.activeId) continue;
      final state = sessionState(s, now);
      final unread = s.id != widget.activeId && isUnread(s);
      buf
        ..write(s.id)
        ..write(':')
        ..write(state.index)
        ..write(':')
        ..write(relativeTime(lastActive(s), now))
        ..write(':')
        ..write(rowStatus(s, now, unread)?.text ?? '')
        ..write(';');
    }
    for (final team in widget.workspace.teams) {
      for (final member in team.activeMembers) {
        final at = memberLine(member, session: widget.workspace.session(member.sessionId), now: now)?.at;
        if (at != null) buf.write('${member.sessionId}@${relativeTime(at, now)};');
      }
    }
    if (_recentShown && _recentHistory != null) {
      for (final item in _recentHistory!) {
        buf
          ..write(item.agent)
          ..write(':')
          ..write(item.agentSessionId)
          ..write(':')
          ..write(relativeTime(item.updatedAt, now))
          ..write(';');
      }
    }
    final local = _local;
    if (local != null) {
      final notice = updateFeedOf(local.api, backendId: local.server.id).notice(now);
      if (notice is NoticeRunning) {
        buf.write('upd:${(now - notice.startedAt) ~/ 1000}');
      }
    }
    return buf.toString();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _revealActive());
    widget.browse?.addListener(_browseChanged);
    _life = AppLifecycleListener(onResume: _ensureHistory);
    FocusManager.instance.addEarlyKeyEventHandler(_keyHandler);
    _clockSig = _computeClockSig(_now);
    // 僅在可見時間字樣或狀態真正變化時才重建，避免每秒無謂重繪（L6）。
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !widget.onScreen) return;
      final next = DateTime.now().millisecondsSinceEpoch;
      final sig = _computeClockSig(next);
      if (sig != _clockSig) {
        _clockSig = sig;
        setState(() => _now = next);
      }
    });
  }

  @override
  void setState(VoidCallback fn) {
    if (_wasDrawerShown) {
      _offscreenCache = null;
      _offscreenInnerCache = null;
    }
    super.setState(fn);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_wasDrawerShown) {
      _offscreenCache = null;
      _offscreenInnerCache = null;
    }
  }

  @override
  void didUpdateWidget(Sidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_wasDrawerShown) {
      _offscreenCache = null;
      _offscreenInnerCache = null;
    }
    if (oldWidget.browse != widget.browse) {
      oldWidget.browse?.removeListener(_browseChanged);
      widget.browse?.addListener(_browseChanged);
    }
    // 抽屜收起：滑開的列收回（網頁端 onScreen 變了時 setSwiped(null)），並取消懸停預取計時器。
    if (!widget.onScreen) {
      if (_swiped != null) _swiped = null;
      _cancelPrefetchHover();
    }
    if (widget.activeId != oldWidget.activeId) {
      if (_wasDrawerShown) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _revealActive());
      } else {
        _pendingRevealActive = true;
      }
    }
  }

  @override
  void dispose() {
    widget.browse?.removeListener(_browseChanged);
    _retainedUpdateAll?.releaseSources(this);
    _retainedUpdateAll = null;
    _poolSharesSpace?.unlisten(_onLocalPoolEvent);
    _poolSharesDebounce?.cancel();
    _pendingLocalPoolSharesReload = false;
    for (final entry in _poolReplicaSpaces.entries) {
      final listener = _poolReplicaListeners[entry.key];
      if (listener != null) entry.value.unlisten(listener);
    }
    _poolReplicaSpaces.clear();
    _poolReplicaListeners.clear();
    for (final timer in _poolReplicaDebounces.values) {
      timer.cancel();
    }
    _poolReplicaDebounces.clear();
    _pendingPoolReplicaFull.clear();
    _pendingPoolReplicaIds.clear();
    _poolSessionRunState = const {};
    _scroll.dispose();
    _rowHold.dispose();
    _life.dispose();
    _clock.cancel();
    _cancelPrefetchHover();
    _undoTimer?.cancel();
    _peekWait?.cancel();
    _peekEnd?.cancel();
    _fallbackPrefs?.dispose();
    FocusManager.instance.removeEarlyKeyEventHandler(_keyHandler);
    super.dispose();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 选择多个

  /// 進入選擇（「会话」標題右邊的按鈕、電腦上 ⌘／Ctrl 點一下或 Shift 點選）：滑開的列收回。
  void _begin(List<String> ids) {
    setState(() {
      _selected = ids.toSet();
      _anchor = ids.lastOrNull;
      _selecting = true;
      _filter = _ListFilter.all;
      _swiped = null;
      _renaming = null;
      _renamingTeam = null;
    });
  }

  void _finish() {
    if (!_selecting) return;
    setState(() {
      _selecting = false;
      _selected = const {};
      _anchor = null;
      _barConfirming = false;
    });
  }

  /// Esc 離開選擇，F2 在側欄內快速對當前會話進入行內重命名。
  KeyEventResult _keyHandler(KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final focus = FocusManager.instance.primaryFocus;
    final inside = focus?.context?.findAncestorStateOfType<SidebarState>() == this;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (!_selecting || _barConfirming || _menuOpen) return KeyEventResult.ignored;
      if (focus != null && focus is! FocusScopeNode && !inside) return KeyEventResult.ignored;
      _finish();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.f2 &&
        !widget.mobile &&
        !_selecting &&
        !_menuOpen &&
        _renaming == null &&
        _renamingProject == null &&
        _renamingTeam == null &&
        inside &&
        widget.activeId != null) {
      startRename(widget.activeId!);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 點一下切換這一列；Shift 點選把上次點的那一列到這一列都改成這一列的新狀態。
  void _toggle(String id, {bool range = false}) => setState(() {
    _selected = toggleRow(_selected, id, order: _order, anchor: _anchor, range: range);
    _anchor = id;
  });

  /// 整個資料夾（或「已结束」的那幾個）選或不選。
  void _selectGroup(List<Session> sessions) =>
      setState(() => _selected = toggleGroup(_selected, [for (final session in sessions) session.id]));

  void _selectAll() =>
      setState(() => _selected = toggleAll(_selected, [for (final session in _selectable) session.id]));

  /// 點會話列：選擇時切換勾選；電腦上 ⌘／Ctrl 點一下直接進入選擇，Shift 點選從正在看的那一列選到這一列；
  /// 電腦版雙擊標題列直接進入行內改名（不延遲單擊）；其他時候打開它。
  void _tapRow(Session session, {String where = 'folder', bool bundled = false}) {
    final keys = HardwareKeyboard.instance;
    if (_selecting) {
      _toggle(session.id, range: keys.isShiftPressed);
      return;
    }
    if (_batchable && !widget.mobile && (keys.isMetaPressed || keys.isControlPressed || keys.isShiftPressed)) {
      _begin(keys.isShiftPressed ? rangeBetween(_order, widget.activeId, session.id) : [session.id]);
      return;
    }
    // 所屬項目正在移除期間，點擊不觸發切換與自動恢復。
    if (widget.workspace.isProjectRemoving(session.projectId)) return;
    if (!widget.mobile && !bundled && where != 'plans') {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (_lastTapId == session.id && nowMs - _lastTapAt <= 360) {
        _lastTapId = null;
        _lastTapAt = 0;
        setState(() => _renaming = (id: session.id, where: where));
        return;
      }
      _lastTapId = session.id;
      _lastTapAt = nowMs;
    }
    widget.onSelect(session);
  }

  /// 一次處理多個會話（網頁端 App.tsx 的 actions.batch）：各台的會話各自送到那台（batchByServer，其他伺服器的經本機
  /// 後端轉過去），刪除、隱藏先在本機的清單改好（事件斷線時要等一會兒才更新），拿掉的會話交給工作區（不再保持掛載、
  /// 正在看的離開它）。
  Future<BatchResult> _batch(BatchAction action, List<String> ids) async {
    final workspace = widget.workspace;
    final spaces = {for (final space in workspace.spaces) space.server.id: space};
    final result = await batchByServer(ids, (id) => workspace.spaceOf(id)?.server.id, (server, list) async {
      final space = server == null ? _local : spaces[server];
      if (space == null) throw const ApiError.unreachable();
      final json = await space.api.post<Map<String, dynamic>>('/sessions/batch', {'action': action.name, 'ids': list});
      return BatchResult.fromJson(json);
    });
    final done = result.done.toSet();
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final space in workspace.spaces) {
      space.settle(action.name, done, now);
    }
    if ((action == BatchAction.delete || action == BatchAction.hide) && done.isNotEmpty) widget.onRemoved?.call(done);
    return result;
  }

  /// 批量將所選的未讀會話標記為已讀，完成後自動退出多選模式。
  Future<void> _markSelectedRead(List<Session> list) async {
    final touched = <ServerSpace>{};
    for (final session in list) {
      final space = widget.workspace.spaceOf(session.id);
      if (space == null) continue;
      await space.api.post<Object?>('/sessions/${Uri.encodeComponent(session.id)}/seen');
      touched.add(space);
    }
    for (final space in touched) {
      unawaited(space.refresh());
    }
    if (mounted) _finish();
  }

  /// 動作列處理完了：隱藏的提供撤銷；全部做成了離開選擇，部分失敗時只留下沒做成的那幾個（錯誤留在動作列上）。
  void _batchDone(BatchAction action, BatchResult result, List<Session> chosen) {
    if (action == BatchAction.hide) _offerUndo(result, chosen);
    final next = afterBatch([for (final session in chosen) session.id], result);
    if (next == null) {
      _finish();
    } else {
      setState(() => _selected = next);
    }
  }

  /// 隱藏（往右滑的「隐藏」、「已结束 N 个」右邊的按鈕）：可以撤銷；部分失敗時丟出原因。
  Future<void> _hide(List<Session> list) async {
    final result = await _batch(BatchAction.hide, [for (final session in list) session.id]);
    _offerUndo(result, list);
    final failed = failureText(BatchAction.hide, result);
    if (failed.isNotEmpty) throw _Failed(failed);
  }

  void _offerUndo(BatchResult result, List<Session> list) {
    final text = hiddenText(result.done, list, displayTitle);
    if (text != null) _showUndo((ids: result.done, text: text, error: null));
  }

  void _showUndo(({List<String> ids, String text, String? error})? undo) {
    _undoTimer?.cancel();
    if (!mounted) return;
    setState(() => _undo = undo);
    if (undo != null) {
      _undoTimer = Timer(const Duration(milliseconds: _undoMs), () {
        if (mounted) setState(() => _undo = null);
      });
    }
  }

  /// 底部的提示寫沒做成的原因（斷開、連接、隱藏沒做成）。
  void _fail(Object error, [String fallback = '操作失败']) {
    final message = '$error';
    _showUndo((ids: const [], text: '', error: message.isNotEmpty ? message : fallback));
  }

  Future<void> _revert(({List<String> ids, String text, String? error}) undo) async {
    _showUndo(null);
    try {
      final result = await _batch(BatchAction.unhide, undo.ids);
      final failed = failureText(BatchAction.unhide, result);
      if (failed.isNotEmpty) _showUndo((ids: undo.ids, text: undo.text, error: failed));
    } catch (error) {
      _fail(error, '撤销失败');
    }
  }

  // ---------------------------------------------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final workspace = widget.workspace;
    final drawerShown = TapDrawer.shownOf(context) ?? true;
    if (!drawerShown) {
      if (_wasDrawerShown) {
        _wasDrawerShown = false;
        _offscreenCache = null;
      }
      final nextToken = _offscreenTokenOf(workspace);
      if (!_sameOffscreenToken(_offscreenToken, nextToken)) {
        _offscreenToken = nextToken;
        _syncLocalPoolShares();
        _projectPathByKey = {for (final p in workspace.projects) '${p.server ?? ''}:${p.id}': p.path};
        _trackPoolSessionTransitions(workspace.sessions);
      }
      final cached = _offscreenCache;
      if (cached != null) return cached;
    } else {
      if (!_wasDrawerShown) {
        _wasDrawerShown = true;
        _offscreenCache = null;
        _offscreenInnerCache = null;
        _offscreenToken = null;
        _now = DateTime.now().millisecondsSinceEpoch;
        _clockSig = _computeClockSig(_now);
        if (_pendingRevealActive) {
          _pendingRevealActive = false;
          WidgetsBinding.instance.addPostFrameCallback((_) => _revealActive());
        }
      } else {
        _offscreenCache = null;
        _offscreenInnerCache = null;
      }
    }
    // 整個側欄範圍（含分組標題、空白處、底部列）統一屏蔽瀏覽器原生右鍵選單，僅放行行內改名輸入框。
    final outer = BrowserContextMenuGuard(
      allowEditable: true,
      child: ListenableBuilder(
        listenable: drawerShown ? workspace : _inertListenable,
        builder: (context, _) {
          if (!drawerShown) {
            final inner = _offscreenInnerCache;
            if (inner != null) return inner;
          }
          final c = TapTheme.colorsOf(context);
          _syncLocalPoolShares();
          _rowHold.menu(_menuOpen);
          _projectPathByKey = {for (final p in workspace.projects) '${p.server ?? ''}:${p.id}': p.path};
          final allSessions = workspace.sessions;
          _trackPoolSessionTransitions(allSessions);
          final relays = workspace.groups;
          final local = _local;
          final link = local?.link ?? Link.connecting;
          final loaded = local?.loaded ?? false;
          final teamIndex = workspace.teamIndex;
          // 同步定時任務未看數給工作區，供窄軌道同步角標。
          final inboxCount = _inboxCount;
          if (inboxCount != _reportedInbox) {
            _reportedInbox = inboxCount;
            if (widget.onInboxCount != null) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) widget.onInboxCount?.call(inboxCount);
              });
            }
          }

          // 解析並校驗側欄伺服器範圍篩選：中轉伺服器消失或主動斷開時自動復位至「全部连接」。
          final storedScope = _effectivePrefs.sidebarServerScope;
          final scopedRelay = storedScope != null && storedScope != rootServerScope
              ? relays.where((r) => r.group == storedScope && !isDisconnectedRelaySpace(r)).firstOrNull
              : null;
          final String? activeScope = relays.isEmpty
              ? null
              : storedScope == rootServerScope
              ? rootServerScope
              : (scopedRelay != null ? storedScope : null);
          if (storedScope != activeScope) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _effectivePrefs.sidebarServerScope == storedScope) {
                _effectivePrefs.sidebarServerScope = activeScope;
              }
            });
          }

          bool matchesScope(String? server) {
            if (activeScope == null) return true;
            if (activeScope == rootServerScope) return server == null || server.isEmpty;
            return server == activeScope;
          }

          final sessions = activeScope == null
              ? allSessions
              : [
                  for (final s in allSessions)
                    if (matchesScope(s.server)) s,
                ];
          final scopedAllTeams = activeScope == null
              ? workspace.teams
              : [
                  for (final t in workspace.teams)
                    if (matchesScope(t.server)) t,
                ];
          final scopedProjects = activeScope == null
              ? workspace.projects
              : [
                  for (final p in workspace.projects)
                    if (matchesScope(p.server)) p,
                ];

          // 先跑「同一段工作只列一次」（visibleSessions／hiddenSessions），再以嚴格索引排除團隊會話，
          // 避免已被團隊會話取代的一般舊執行重新冒進專案資料夾。
          final visible = visibleSessions(sessions, widget.activeId);
          final shown = excludeTeamSessions(visible, teamIndex);
          final fallbackTeams = fallbackTeamGroupsFromVisible(visible, scopedAllTeams);
          ServerSpace? spaceOfTeam(TeamSummary team) =>
              workspace.spaces
                  .where((s) => s.group == team.server && s.teams.any((t) => t.id == team.id))
                  .firstOrNull ??
              workspace.spaces.where((s) => s.teams.any((t) => t.id == team.id)).firstOrNull;

          bool teamWatchdogFor(TeamSummary team) {
            final sp = spaceOfTeam(team);
            return sp != null && teamWatchdogSupported(sp.capabilities);
          }

          bool teamFlowDiagramFor(TeamSummary team) {
            final sp = spaceOfTeam(team);
            return sp != null && teamFlowDiagramSupported(sp.capabilities);
          }

          final teamAlertsTotal = teamWaitingCount(
            scopedAllTeams,
            fallbackTeams,
            watchdogEnabled: teamWatchdogFor,
            preferFlowPending: teamFlowDiagramFor,
          );
          // 隱藏的會話收在清單最下面的「已隐藏 N 个」裡（依目前篩選範圍統計，同一段工作算一次）。
          final hidden = excludeTeamSessions(hiddenSessions(sessions), teamIndex).length;
          // 待處理會話使用與頂欄角標、整體狀況一致的統一口徑（已過濾可見且排除團隊成員會話），最近有動靜的在前。
          final waiting = waitingSessions(sessions, activeId: widget.activeId, teamIndex: teamIndex)
            ..sortStable((a, b) => lastActive(b) - lastActive(a));
          final totalWaiting = waiting.length + teamAlertsTotal;
          // 待處理數歸零時自動復位篩選，避免停留在空白的過濾態。
          if (_filter == _ListFilter.waiting && totalWaiting == 0) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _filter == _ListFilter.waiting) setState(() => _filter = _ListFilter.all);
            });
          }
          final activeFilter = _selecting
              ? _ListFilter.all
              : (_filter == _ListFilter.waiting && totalWaiting == 0 ? _ListFilter.all : _filter);
          final isFiltered = activeFilter != _ListFilter.all;
          final waitingFilter = activeFilter == _ListFilter.waiting;
          final activeOnlyFilter = activeFilter == _ListFilter.active;

          final visibleTeams = waitingFilter
              ? [
                  for (final t in scopedAllTeams)
                    if (t.alertCountFor(watchdogEnabled: teamWatchdogFor(t), preferFlowPending: teamFlowDiagramFor(t)) >
                        0)
                      t,
                ]
              : activeOnlyFilter
              ? [
                  for (final t in scopedAllTeams)
                    if (t.alertCountFor(watchdogEnabled: teamWatchdogFor(t), preferFlowPending: teamFlowDiagramFor(t)) >
                            0 ||
                        t.activeMembers.any((m) => m.isRunning || m.isWaitingApproval || m.isBlocked))
                      t,
                ]
              : scopedAllTeams;
          final visibleFallbackTeams = waitingFilter
              ? [
                  for (final g in fallbackTeams)
                    if (g.waitingCount > 0) g,
                ]
              : activeOnlyFilter
              ? [
                  for (final g in fallbackTeams)
                    if (g.waitingCount > 0 || g.sessions.any(isLiveSession)) g,
                ]
              : fallbackTeams;
          final hasVisibleTeams = visibleTeams.isNotEmpty || visibleFallbackTeams.isNotEmpty;
          final totalTeamCount = visibleTeams.length + visibleFallbackTeams.length;
          final teamsSectionFolded = !isFiltered && _collapsed.contains(_teamsSectionFoldKey);

          final filteredShown = waitingFilter
              ? waiting
              : activeOnlyFilter
              ? [
                  for (final s in shown)
                    if (isLiveSession(s)) s,
                ]
              : shown;

          // 置頂的會話只列在頂端那一區；本機資料夾在前，中轉伺服器依設定順序接在後面；一般檢視保留空專案（排除純團隊與全置頂專案）。
          final teamProjectIds = <String>{
            for (final team in scopedAllTeams)
              if (team.projectId.isNotEmpty) team.projectId,
            for (final group in fallbackTeams)
              if (group.projectId.isNotEmpty) group.projectId,
          };
          final layout = navLayout(
            filteredShown,
            scopedProjects,
            [for (final space in relays) space.group!],
            !isFiltered,
            teamProjectIds,
            _sort,
            true,
            allSessions,
          );
          final timelineRows = _sort == NavSort.timeline ? flatTimeline(filteredShown) : const <Session>[];

          final activeRelays = [
            for (final space in relays)
              if (!isDisconnectedRelaySpace(space)) space,
          ];
          final shownActiveRelays = isFiltered
              ? [
                  for (final space in activeRelays)
                    if (layout.groups.any((g) => g.server == space.group)) space,
                ]
              : activeRelays;
          final disconnectedRelays = [
            for (final space in relays)
              if (isDisconnectedRelaySpace(space)) space,
          ];

          final localFolded =
              !isFiltered && activeScope == null && relays.isNotEmpty && _collapsed.contains(_localServerFoldKey);
          final localGroups = [
            for (final group in layout.groups)
              if (group.server == null) group,
          ];
          bool groupEffectivelyHidden(NavGroup group) {
            if (isFiltered) return false;
            if (activeScope == null && group.server == null && localFolded) return true;
            return _hiddenGroup(group, ignoreServerFold: activeScope != null);
          }

          // 全選嚴格「所見即所選」（X1(4)）：僅涵蓋當前展開可見列，不納入折疊資料夾或未展開「已结束」裡的會話；
          // 但使用者主動勾選折疊群組或「已结束 N 个」時，chosen 仍需涵蓋清單內全部會話以免計數與批次操作漏掉。
          final allLayoutSessions = _sort == NavSort.timeline
              ? [...layout.pinned, ...timelineRows]
              : [...layout.pinned, for (final group in layout.groups) ...group.sessions];
          final visibleSelectable = _sort == NavSort.timeline
              ? [...layout.pinned, ...timelineRows]
              : [
                  ...layout.pinned,
                  for (final group in layout.groups)
                    if (!groupEffectivelyHidden(group)) ..._shownIn(group),
                ];
          _allSelectable = allLayoutSessions;
          _selectable = visibleSelectable;
          _order = [for (final session in visibleSelectable) session.id];
          final chosen = [
            for (final session in _allSelectable)
              if (_selected.contains(session.id)) session,
          ];
          final unreadChosen = [
            for (final session in chosen)
              if (session.id != widget.activeId && isUnread(session)) session,
          ];
          final allUnreadSessions = [
            for (final s in shown)
              if (s.id != widget.activeId && isUnread(s)) s,
          ];
          final allCollapsibleKeys = <String>[
            if (hasVisibleTeams) _teamsSectionFoldKey,
            for (final t in visibleTeams) _teamFoldKey(t.id),
            for (final g in visibleFallbackTeams) _teamFoldKey(g.teamId),
            for (final g in layout.groups) g.key,
          ];
          // 第一次打開時往右露一下動作的那一列：取當前可見第一條可滑普通會話。
          _firstRow =
              (layout.pinned.firstOrNull ??
                      (_sort == NavSort.timeline
                          ? timelineRows.firstOrNull
                          : [
                              for (final group in layout.groups)
                                if (!groupEffectivelyHidden(group)) _shownIn(group).firstOrNull,
                            ].nonNulls.firstOrNull))
                  ?.id;
          _peekCheck(loaded);
          // CLI 裡最近、還沒在 Tap-Code 開著的對話（本機的）。
          if (_recentHistory == null) _ensureHistory();
          final recent = activeScope != null && activeScope != rootServerScope
              ? const <HistoryItem>[]
              : [
                  for (final item in openRecents(_recentHistory ?? const [], allSessions, widget.activeId))
                    if (!_isRecentProjectBlocked(local, item)) item,
                ];
          final hasVisibleSessions = _sort == NavSort.timeline
              ? (layout.pinned.isNotEmpty || timelineRows.isNotEmpty)
              : (layout.pinned.isNotEmpty || layout.groups.any((g) => g.sessions.isNotEmpty));
          final localHostName = (local?.info?.host ?? '').trim();
          final canSwitchServers = workspace.servers.list.length > 1 || relays.isNotEmpty;
          final activeMachineCount = 1 + activeRelays.length;
          final isLocalRoot = isLocalRootSpace(local);
          final rootName = rootServerDisplayName(local, fallback: workspace.servers.active);
          final rootMode = isLocalRoot ? '本机' : '直连';
          final rootIcon = isLocalRoot
              ? TapIcon.laptop
              : iconOf(
                  iconIdOf(icon: workspace.servers.active?.icon, remoteIcon: local?.info?.icon, os: local?.info?.os),
                );
          final String switcherTitle;
          final TapIcon switcherIcon;
          final Link switcherLink;
          if (activeScope == rootServerScope) {
            switcherTitle = '$rootName · $rootMode';
            switcherIcon = rootIcon;
            switcherLink = link;
          } else if (activeScope != null && scopedRelay != null) {
            switcherTitle = '${scopedRelay.remote?.name ?? activeScope} · 中转';
            switcherIcon = scopedRelay.remote != null ? serverIcon(scopedRelay.remote!) : TapIcon.server;
            switcherLink = scopedRelay.link;
          } else if (relays.isNotEmpty && activeMachineCount > 1) {
            switcherTitle = '全部连接 ($activeMachineCount)';
            switcherIcon = TapIcon.layers;
            switcherLink = link;
          } else {
            switcherTitle = rootName;
            switcherIcon = rootIcon;
            switcherLink = link;
          }

          final scopedSpace = activeScope != null && activeScope != rootServerScope ? scopedRelay : local;
          final scopedLoaded = scopedSpace?.loaded ?? loaded;
          final machineSpace = scopedSpace ?? local;
          final machineHostLabel = machineSpace == null
              ? '当前主机'
              : machineSpace.relay != null
              ? (machineSpace.remote?.name ?? '中转主机')
              : (isLocalRootSpace(machineSpace) ? '本机' : rootName);

          // 清單的每一項皆以唯一 key 與延遲建構器收集，交由 SliverChildBuilderDelegate 按視窗建立並以 O(1) 索引追蹤捲動錨定。
          final rows = <({Key key, WidgetBuilder build})>[];
          final indexByKey = <Key, int>{};
          void addRow(String id, WidgetBuilder build) {
            var key = ValueKey<String>('nav:$id');
            if (indexByKey.containsKey(key)) {
              key = ValueKey<String>('nav:$id#${rows.length}');
            }
            indexByKey[key] = rows.length;
            rows.add((key: key, build: (context) => KeyedSubtree(key: key, child: build(context))));
          }

          if (widget.restart case final restart?
              when !_selecting && (activeScope == null || activeScope == rootServerScope)) {
            addRow('restart', (_) => RestartNote(prompt: restart));
          }
          addRow(
            'heading',
            (_) => _heading(
              c,
              waitingCount: totalWaiting,
              filter: activeFilter,
              unreadSessions: allUnreadSessions,
              collapsibleKeys: allCollapsibleKeys,
            ),
          );
          if (hasVisibleTeams && !_selecting) {
            addRow(
              'teams-head',
              (_) => _teamsHeader(
                c,
                count: totalTeamCount,
                activeCount:
                    visibleTeams.fold(0, (sum, t) => sum + t.activeMembers.where((m) => m.isRunning).length) +
                    visibleFallbackTeams.fold(0, (sum, g) => sum + g.sessions.where((s) => s.running).length),
                alerts: teamAlertsTotal,
                folded: teamsSectionFolded,
                isFiltered: isFiltered,
              ),
            );
            if (!teamsSectionFolded) {
              for (final team in visibleTeams) {
                addRow('team:${team.id}', (_) => _teamGroup(c, team, totalTeams: totalTeamCount));
              }
              for (final group in visibleFallbackTeams) {
                addRow('team:${group.teamId}', (_) => _fallbackTeamGroup(c, group, totalTeams: totalTeamCount));
              }
            }
          }
          if (layout.pinned.isNotEmpty) {
            if (hasVisibleTeams && !_selecting) addRow('pinned-gap', (_) => SizedBox(height: 6 * _px));
            addRow('pinned', (_) => _label(c, '置顶', icon: TapIcon.pin));
            for (final (index, session) in layout.pinned.indexed) {
              addRow(
                'row:pinned:${session.id}',
                (_) => _row(c, session, where: 'pinned', pinSlot: index < 9 ? index + 1 : null),
              );
            }
          }
          if (_sort == NavSort.timeline) {
            if (timelineRows.isNotEmpty && (hasVisibleTeams || layout.pinned.isNotEmpty)) {
              addRow('timeline-gap', (_) => SizedBox(height: 4 * _px));
            }
            for (final session in timelineRows) {
              addRow('row:timeline:${session.id}', (_) => _row(c, session, where: 'timeline', showPlace: true));
            }
          } else if (activeScope != null) {
            // 已篩選至單台伺服器時，省去外層伺服器分組樹殼層，項目直接置於頂層縮排以釋放橫向寬度。
            for (final group in layout.groups) {
              addRow('folder:${group.key}', (_) => _folder(c, group, forceOpen: isFiltered));
            }
          } else {
            if (relays.isNotEmpty && localGroups.isNotEmpty) {
              if ((hasVisibleTeams || layout.pinned.isNotEmpty) && !_selecting) {
                addRow('local-gap', (_) => SizedBox(height: 6 * _px));
              }
              addRow(
                'local-head',
                (_) => _localServerHeader(
                  c,
                  local: local,
                  displayName: rootName,
                  isLocalRoot: isLocalRoot,
                  host: localHostName,
                  folded: localFolded,
                  isFiltered: isFiltered,
                  localSessions: [
                    for (final s in filteredShown)
                      if (s.server == null) s,
                  ],
                ),
              );
            }
            if (!localFolded) {
              for (final group in localGroups) {
                addRow('folder:${group.key}', (_) => _folder(c, group, forceOpen: isFiltered));
              }
            }
            // 根伺服器與已連上／異常的中轉伺服器之間一條細分隔線。
            if (shownActiveRelays.isNotEmpty && localGroups.isNotEmpty) {
              addRow(
                'servers-line',
                (_) => Container(
                  height: 1,
                  margin: EdgeInsets.fromLTRB(8, _fine ? 10 * desktopPx : 10, 8, _fine ? 2 * desktopPx : 2),
                  color: c.border,
                ),
              );
            }
            for (final (index, space) in shownActiveRelays.indexed) {
              addRow(
                'server:${space.server.id}',
                (_) => _serverSection(
                  c,
                  space,
                  filteredShown,
                  layout.groups,
                  forceOpen: isFiltered,
                  top: index > 0 && _endsWithNote(shownActiveRelays[index - 1], layout.groups) ? 6 : 4,
                ),
              );
            }
            if (!isFiltered) {
              for (final space in disconnectedRelays) {
                addRow('server-off:${space.server.id}', (_) => _disconnectedRelayRow(c, space));
              }
            }
          }
          if (scopedLoaded &&
              !hasVisibleSessions &&
              (activeScope != null || relays.isEmpty) &&
              !hasVisibleTeams &&
              !isFiltered &&
              (layout.groups.isEmpty || hidden > 0)) {
            addRow(
              'empty',
              (_) => Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 16),
                child: Text(
                  hidden > 0
                      ? '会话均已隐藏。点击${widget.mobile ? '下方' : '上方'}「新会话」新建，或在下方「已隐藏」中查看。'
                      : '尚无会话。点击${widget.mobile ? '下方' : '上方'}的「新会话」，选择项目和 CLI 即可开始。',
                  style: TapText.sans(12.0714, height: 20.5, color: c.mutedFg),
                ),
              ),
            );
          }
          if (scopedLoaded && isFiltered && !hasVisibleSessions && !hasVisibleTeams) {
            addRow(
              'filter-empty',
              (_) => Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 16),
                child: Text(
                  waitingFilter ? '没有待处理的会话。' : '当前没有运行中的活跃会话。',
                  style: TapText.sans(12.0714, height: 20.5, color: c.mutedFg),
                ),
              ),
            );
          }
          if (loaded && recent.isNotEmpty && !_selecting && !isFiltered) {
            addRow('recent', (_) => _recentSection(c, recent));
          }
          if (scopedLoaded && hidden > 0 && !_selecting && !isFiltered && widget.onHidden != null) {
            addRow('hidden', (_) => _hiddenRow(c, hidden));
          }
          final built = RouteBackScope(
            active: _selecting && widget.onScreen,
            onPop: _finish,
            child: SafeArea(
              right: false,
              child: Column(
                children: [
                  widget.mobile
                      ? _head(
                          c,
                          switcherLink,
                          canSwitch: canSwitchServers,
                          switcherTitle: switcherTitle,
                          activeScope: activeScope,
                        )
                      : _deskHead(c, canSwitch: canSwitchServers),
                  if (!widget.mobile && canSwitchServers)
                    _workspaceRow(
                      c,
                      name: switcherTitle,
                      icon: switcherIcon,
                      link: switcherLink,
                      activeScope: activeScope,
                    ),
                  if (!widget.mobile) _deskQuick(c),
                  Expanded(
                    child: Stack(
                      children: [
                        Positioned.fill(
                          // 捲動清單時收回滑開的列（網頁端點別的地方、捲動都收回）。
                          child: NotificationListener<ScrollNotification>(
                            onNotification: (notice) {
                              if (notice is ScrollStartNotification) {
                                _rowHold.scrolling(true);
                                if (_swiped != null) setState(() => _swiped = null);
                              } else if (notice is ScrollEndNotification) {
                                _rowHold.scrolling(false);
                              }
                              return false;
                            },
                            child: MouseRegion(
                              opaque: false,
                              onHover: (_) => _rowHold.moved(),
                              onExit: (_) => _rowHold.left(),
                              child: Listener(
                                onPointerDown: (_) => _rowHold.pressed(true),
                                onPointerUp: (_) => _rowHold.pressed(false),
                                onPointerCancel: (_) => _rowHold.pressed(false),
                                // 滑鼠滾輪每一格都是立即開始、立即結束的捲動：當成滑鼠在動，停下來才算捲完。
                                onPointerSignal: (_) => _rowHold.moved(),
                                child: RowBrowseArea(
                                  browse: _framed && _fine && !_selecting ? widget.browse : null,
                                  rows: _rowContexts,
                                  lead: 46 * _px,
                                  scroll: _scroll,
                                  onOpen: (id) {
                                    final target = widget.workspace.session(id);
                                    if (target != null) widget.onSelect(target);
                                  },
                                  child: CustomScrollView(
                                    controller: _scroll,
                                    // 正在看的那一列離得遠、還沒排出來時，這一格把整份清單排出來（見 _revealActive）。
                                    scrollCacheExtent: _revealAll ? const ScrollCacheExtent.pixels(1e6) : null,
                                    semanticChildCount: rows.length,
                                    slivers: [
                                      // 捲過之後上面的段落長出來（「等你回应」多了一列、其他伺服器的清單到了）：看得到的那幾列留在
                                      // 原處（網頁端 `.session-nav` 靠瀏覽器的捲動錨定，見 ui/scroll_anchor.dart）。
                                      SliverScrollAnchor(
                                        sliver: SliverPadding(
                                          padding: const EdgeInsets.fromLTRB(8, 2, 8, 12),
                                          sliver: SliverList(
                                            delegate: SliverChildBuilderDelegate(
                                              (context, index) => rows[index].build(context),
                                              childCount: rows.length,
                                              findChildIndexCallback: (key) => indexByKey[key],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (_undo != null)
                          Positioned(
                            left: 10 * _px,
                            right: 10 * _px,
                            bottom: 10 * _px,
                            // 出現時從下面 6 淡入升上來（rise-in，200ms）；換一則（撤銷失敗、又隱藏了別的）重新來一次。
                            child: TweenAnimationBuilder<double>(
                              key: ValueKey(_undo),
                              tween: Tween(begin: 0, end: 1),
                              duration: TapMotion.normal,
                              curve: tapEase,
                              builder: (context, value, child) => Opacity(
                                opacity: value,
                                child: Transform.translate(offset: Offset(0, 6 * (1 - value)), child: child),
                              ),
                              child: _undoBar(c, _undo!),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (_selecting)
                    SelectionBar(
                      count: chosen.length,
                      everything: everythingOf(_selected, [for (final session in _selectable) session.id]),
                      onAll: _selectAll,
                      onCancel: _finish,
                      items: barItems(
                        chosen,
                        sessions: allSessions,
                        activeId: widget.activeId,
                        unavailableSessionIds: {
                          for (final session in chosen)
                            if (workspace.isSessionProjectUnavailable(session)) session.id,
                        },
                      ),
                      run: _batch,
                      onDone: (action, result) => _batchDone(action, result, chosen),
                      onConfirming: (open) => _barConfirming = open,
                      unreadCount: unreadChosen.length,
                      onMarkRead: unreadChosen.isEmpty ? null : () => _markSelectedRead(unreadChosen),
                    )
                  else ...[
                    // 5 類底部系統通知統一收攏為單槽優先隊列（≤42px，多條顯示 1/N ▾）。
                    Builder(
                      builder: (context) {
                        final updateFeed = widget.onUpdates != null && local != null
                            ? updateFeedOf(local.api, backendId: local.server.id)
                            : null;
                        final updateAllKey = local == null ? null : '${local.server.connectAddress}|${local.server.id}';
                        final updateAllCtrl = local != null && updateFeed != null
                            ? _updateAllControllerFor(local, updateFeed, updateAllKey!)
                            : null;
                        return SidebarNoticeSlot(
                          clientUpdate: ClientUpdate.instance,
                          updateFeed: updateFeed,
                          updateAllController: updateAllCtrl,
                          updateAllBackendKey: updateAllKey,
                          parserFeed: widget.onParser != null && local != null ? parserFeedOf(local.api) : null,
                          sessions: local?.sessions ?? const [],
                          now: _now,
                          prefs: _effectivePrefs,
                          bootedAt: local?.bootedAt ?? local?.info?.bootedAt,
                          serverCompat: local?.info == null
                              ? null
                              : assessServerCompat(
                                  compat: local!.info!.compat,
                                  protocolVersion: local.info!.protocolVersion,
                                  coreVersion: local.info!.version,
                                  isWeb: isWebApp,
                                ),
                          compatDismissKey: local == null ? null : '${local.server.id}:${local.info?.version ?? ''}',
                          serverInfo: local?.info,
                          serverConnected: local?.link == Link.online,
                          onOpenUpdate: widget.onUpdates ?? () {},
                          onConfirmUpdateAll: widget.onUpdateAllConfirm ?? widget.onUpdates,
                          onOpenParser: widget.onParser ?? (_) {},
                        );
                      },
                    ),
                    // 手機底部主操作浮卡行：並排 Claude 中性浮卡（「新会话」+「搜索」），單手拇指一鍵觸達。
                    if (widget.mobile) _mobileActionCards(c),
                    widget.mobile
                        ? _foot(c, machineSpace: machineSpace, machineHostLabel: machineHostLabel)
                        : _deskFoot(
                            c,
                            switcherLink,
                            canSwitch: canSwitchServers,
                            machineSpace: machineSpace,
                            machineHostLabel: machineHostLabel,
                          ),
                  ],
                ],
              ),
            ),
          );
          _offscreenInnerCache = built;
          return built;
        },
      ),
    );
    if (!drawerShown) {
      _offscreenCache = outer;
    }
    return outer;
  }

  /// 清單最下面的「已隐藏 N 个」（`.nav-hidden`）：跟分區標題同一欄的一行安靜的字，前面 12 的 EyeOff，最後 13 的箭頭；
  /// 上面隔 10，觸控 30×縮放高；滑鼠移上去才有底色、箭頭（觸控一直看得到箭頭）。
  Widget _hiddenRow(TapColors c, int count) {
    final k = _fine ? desktopPx : 1.0;
    return Semantics(
      container: true,
      button: true,
      label: '已隐藏 $count 个',
      onTap: _openHidden,
      excludeSemantics: true,
      child: Padding(
        padding: EdgeInsets.only(top: 10 * k),
        child: _HoverRow(
          onTap: _openHidden,
          builder: (hover) => Container(
            constraints: const BoxConstraints(minHeight: 30 * 13 / 14),
            padding: EdgeInsets.symmetric(horizontal: 8 * k),
            decoration: BoxDecoration(
              color: hover ? c.muted : null,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Row(
              spacing: 6 * k,
              children: [
                TapIconView(TapIcon.eyeOff, size: 12 * k, stroke: 2, color: c.mutedFg),
                Expanded(
                  child: Text(
                    '已隐藏 $count 个',
                    style: TapText.sans(11.1429, height: 16.7143, color: hover ? c.fg2 : c.mutedFg),
                  ),
                ),
                Opacity(
                  opacity: !_fine || hover ? 1 : 0,
                  child: TapIconView(TapIcon.chevronRight, size: 13 * k, color: c.mutedFg),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _openHidden() {
    _showUndo(null);
    widget.onHidden?.call();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 長按、右鍵、「⋯」打開的選單（網頁端 Sidebar.tsx 的 menuItems、folderEntries）

  /// 從手機的會話欄抽屜打開的選單：左右不超出抽屜（不蓋到抽屜外變暗的那一塊）。
  ({double left, double right})? _menuArea() {
    if (!widget.mobile) return null;
    final sidebar = overlayRect(context);
    final width = Overlay.of(context).context.size?.width ?? sidebar.right;
    return (left: math.max(0.0, sidebar.left), right: math.min(width, sidebar.right));
  }

  /// 打開一列會話的選單（`at` 是 Overlay 裡的座標）：記著是從哪一列打開的（同一個會話可能列在兩個地方）。
  void _openMenu(Session session, String where, Offset at) {
    if (_selecting) return;
    setState(() {
      _menuOpen = true;
      _swiped = null;
    });
    showContextMenu(
      context,
      x: at.dx,
      y: at.dy,
      area: _menuArea(),
      items: _menuItems(session, where),
      onClose: () {
        if (mounted) setState(() => _menuOpen = false);
      },
    );
  }

  /// 資料夾的「⋯」與右鍵：從按鈕的右下角（右鍵在指標旁邊）往下拉。
  void _openFolderMenu(NavGroup group, Offset at) {
    final entries = _folderEntries(group);
    if (entries.isEmpty) return;
    setState(() => _menuOpen = true);
    showContextMenu(
      context,
      x: at.dx,
      y: at.dy,
      dropdown: true,
      area: _menuArea(),
      items: entries,
      onClose: () {
        if (mounted) setState(() => _menuOpen = false);
      },
    );
  }

  /// 會話所在那一台的請求：做完重讀那台的清單（事件斷線時要等一會兒才更新）。失敗時丟出，原因寫在選單裡。
  Future<void> _call(Session session, Future<Object?> Function(ServerSpace space, String path) request) async {
    final space = widget.workspace.spaceOf(session.id);
    if (space == null) throw const ApiError.unreachable();
    await request(space, '/sessions/${Uri.encodeComponent(session.id)}');
    unawaited(space.refresh());
  }

  SessionOps get _ops => SessionOps(widget.workspace, onRemoved: widget.onRemoved);

  /// 改名（留空是改回 CLI 的標題）：沒做成時寫在底部的提示列。
  Future<void> _rename(Session session, String? name) async {
    try {
      await _ops.rename(session, name);
      unawaited(widget.workspace.spaceOf(session.id)?.refresh());
    } catch (error) {
      _fail(error, '改名失败');
    }
  }

  /// 恢復（網頁端 App.tsx 的 actions.restore）：會話畫面還開著就由它恢復（它知道這段對話最後的模型、審批模式與思考
  /// 強度，沒開成的原因寫在那個畫面上）；沒開著照 CLI 原本的恢復參數開新的執行、取代這一個，開好了換過去。
  Future<void> _restore(Session session) async {
    if (widget.workspace.isSessionProjectUnavailable(session)) return;
    final handled = SessionHandles.restore(session.id);
    if (handled != null) {
      await handled;
      // 歷史對話清單記著每段對話對應的會話：下次看時重讀。
      invalidateHistory();
      _historyAt = 0;
      return;
    }
    final space = widget.workspace.spaceOf(session.id);
    if (space == null) throw const ApiError.unreachable();
    final created = await space.createSession(
      projectId: session.projectId,
      agent: session.agent,
      args: recovery(session).args,
      replaces: session.id,
    );
    // 歷史對話清單記著每段對話對應的會話：下次看時重讀。
    invalidateHistory();
    _historyAt = 0;
    widget.onLaunched?.call(created);
  }

  /// 主動休眠運行中的 CLI 會話：釋放執行進程記憶體，但會話仍留在原專案位置（不掃入「已结束」）。
  Future<void> _hibernate(Session session) async {
    final space = widget.workspace.spaceOf(session.id);
    if (space == null) throw const ApiError.unreachable();
    await space.hibernateSession(session.id);
    if (!mounted) return;
    setState(() {});
    showToast(context, '已休眠，释放进程内存', close: '关闭提示');
  }

  /// 一列會話的選單：置顶、标为已读／未读（空閒的）、重命名、管理会话、在这个项目新建会话、恢复（已結束的）、选择多个、
  /// 比较方案（一組方案之一）、worktree 的三個動作、关闭（開著的）、隐藏（已結束的）；會結束進程或刪除紀錄的排在最後，好幾項
  /// 時收進「结束或删除…」。`where` 是 plans（方案組的組名那一列）時沒有「重命名」：那一列寫的是方案的主題。
  List<MenuEntry> _menuItems(Session session, String where) {
    final running = session.running;
    final title = displayTitle(session);
    final ops = _ops;
    final items = <MenuEntry>[
      session.pinnedAt != null
          ? MenuEntry(
              id: 'unpin',
              label: '取消置顶',
              icon: TapIcon.pinOff,
              run: () => _call(session, (space, path) => space.api.delete<Object?>('$path/pin')),
            )
          : MenuEntry(
              id: 'pin',
              label: '置顶',
              icon: TapIcon.pin,
              run: () => _call(session, (space, path) => space.api.put<Object?>('$path/pin')),
            ),
    ];
    if (running && session.cli?.state == 'idle' && session.id != widget.activeId) {
      items.add(
        isUnread(session)
            ? MenuEntry(
                id: 'read',
                label: '标为已读',
                icon: TapIcon.checkCheck,
                run: () => _call(session, (space, path) => space.api.post<Object?>('$path/seen')),
              )
            : MenuEntry(
                id: 'unread',
                label: '标为未读',
                icon: TapIcon.circleDot,
                run: () => _call(session, (space, path) => space.api.delete<Object?>('$path/seen')),
              ),
      );
    }
    if (where != 'plans') {
      items.add(
        MenuEntry(
          id: 'rename',
          label: '重命名',
          icon: TapIcon.pencilLine,
          run: () => setState(() => _renaming = (id: session.id, where: where)),
        ),
      );
    }
    // 名稱、置頂、配置、權限、匯出、恢復命令、隱藏與刪除都在「管理会话」這一頁。
    items.add(
      MenuEntry(
        id: 'manage',
        label: '管理会话…',
        icon: TapIcon.slidersHorizontal,
        run: () {
          final manage = widget.onManage;
          manage == null ? widget.onMissing('管理会话') : manage(session);
        },
      ),
    );
    final projectAvailable = !widget.workspace.isSessionProjectUnavailable(session);
    if (projectAvailable) {
      items.add(
        MenuEntry(
          id: 'new',
          label: '在这个项目新建会话',
          icon: TapIcon.squarePen,
          run: () => widget.onNew(widget.workspace.projects.where((item) => item.id == session.projectId).firstOrNull),
        ),
      );
      if (!running) {
        items.add(
          MenuEntry(
            id: 'restore',
            label: session.hibernated ? '唤醒会话' : recovery(session).label,
            icon: TapIcon.rotateCcw,
            run: () => _restore(session),
          ),
        );
      }
    }
    if (_batchable) {
      items.add(MenuEntry(id: 'select', label: '选择多个', icon: TapIcon.listChecks, run: () => _begin([session.id])));
    }
    // 同時做的幾個方案之一：打開比較面板。
    final compare = session.compare;
    if (compare != null && compare.id.isNotEmpty) {
      items.add(
        MenuEntry(
          id: 'compare',
          label: '比较方案',
          icon: TapIcon.columns3,
          separated: true,
          run: () => widget.onCompare?.call(session, compare.id),
        ),
      );
    }
    // 在自己的 worktree 裡工作：合併回 base、從 base 同步、刪除 worktree（都先打開確認畫面）。
    final tree = liveWorktree(session);
    if (tree != null) {
      for (final (index, (kind, icon, label)) in [
        (WorktreeKind.merge, TapIcon.gitMerge, '合并回 ${tree.base}…'),
        (WorktreeKind.sync, TapIcon.refreshCw, '从 ${tree.base} 同步'),
        (WorktreeKind.remove, TapIcon.folderX, '删除 worktree…'),
      ].indexed) {
        items.add(
          MenuEntry(
            id: 'worktree-${kind.name}',
            label: label,
            icon: icon,
            separated: index == 0,
            run: () => widget.onMissing('worktree:${kind.name}:${session.id}'),
          ),
        );
      }
    }
    // 開著的會話（正在看的除外）：關掉畫面、不再保持掛載，CLI 繼續跑。
    if (widget.openIds.contains(session.id) && session.id != widget.activeId && widget.onUnload != null) {
      items.add(
        MenuEntry(
          id: 'close',
          label: running ? '关闭（继续运行）' : '关闭',
          icon: TapIcon.x,
          run: () => widget.onUnload!(session.id),
        ),
      );
    }
    // 休眠與隱藏隔開放在後面：運行中的 CLI 會話提供非破壞性的「休眠（释放内存）」，已結束／休眠會話提供可撤銷的「隐藏」。
    // 會終止進程並移入已結束或刪除紀錄的（結束並隱藏、結束進程、刪除）排在最後。
    if (running && session.agent != 'shell') {
      items.add(
        MenuEntry(
          id: 'hibernate',
          label: '休眠（释放内存）',
          icon: TapIcon.moon,
          separated: true,
          run: () => _hibernate(session),
        ),
      );
    }
    final risky = <MenuEntry>[];
    if (_batchable && !running) {
      items.add(MenuEntry(id: 'hide', label: '隐藏', icon: TapIcon.eyeOff, separated: true, run: () => _hide([session])));
    }
    if (_batchable && running) {
      risky.add(
        MenuEntry(
          id: 'hide',
          label: '结束并隐藏…',
          icon: TapIcon.eyeOff,
          danger: MenuDanger(confirm: '结束并隐藏「$title」？CLI 进程会立即终止；可以在「已隐藏」里找回，也能从历史对话接着做。', action: '结束并隐藏'),
          run: () => _hide([session]),
        ),
      );
    }
    if (running) {
      risky.add(
        MenuEntry(
          id: 'end',
          label: '结束进程…',
          icon: TapIcon.power,
          danger: const MenuDanger(confirm: '结束 CLI 进程？进程会立即终止并移入已结束，保留的输出仍可查看。若稍后还要继续，可使用「休眠（释放内存）」。', action: '结束进程'),
          run: () => _call(session, (space, path) => space.api.post<Object?>('$path/terminate')),
        ),
      );
    }
    risky.add(
      MenuEntry(
        id: 'delete',
        label: '删除会话…',
        icon: TapIcon.trash2,
        danger: MenuDanger(
          confirm:
              '删除「$title」？${running ? '会先结束 CLI 进程；' : ''}CLI 自己的对话记录不受影响，之后仍可从历史对话恢复。'
              '${worktreeDeleteNote(session)}',
          action: running ? '结束并删除' : '删除',
        ),
        // 連同它代表的舊紀錄（被「恢復」取代的那幾次）一起刪，舊的才不會又冒出來。
        run: () async {
          if (!_batchable) return ops.remove(session);
          final result = await _batch(
            BatchAction.delete,
            withLineage(widget.workspace.sessions, widget.activeId, [session.id]),
          );
          final failed = result.failed.where((failure) => failure.id == session.id).firstOrNull;
          if (failed != null) throw _Failed(failed.error.isNotEmpty ? failed.error : '删除失败');
        },
      ),
    );
    if (risky.length > 1) {
      items.add(
        dangerGroup('结束或删除…', risky, icon: TapIcon.power, lead: '结束会终止 CLI 进程；删除只移除 Tap-Code 的记录，CLI 自己的对话记录不受影响。'),
      );
    } else {
      items.addAll(risky);
    }
    return items;
  }

  /// 資料夾的「⋯」（電腦上也能在資料夾那一列按右鍵）：手機上還有從 CLI 的歷史對話繼續（電腦上是一個圖示）；改名、移除
  /// 項目。隱藏已結束的會話在「已结束 N 个」那一列上。
  List<MenuEntry> _folderEntries(NavGroup group) {
    final project = group.project;
    final items = <MenuEntry>[];
    if (project == null) {
      if (_batchable && group.sessions.isNotEmpty) {
        items.add(
          MenuEntry(
            id: 'select-orphan',
            label: '选择多个',
            icon: TapIcon.listChecks,
            run: () {
              _collapsed.remove(group.key);
              _endedOpen.remove(orphanClosedKey(group.key));
              _saveFolds();
              _begin([for (final session in group.sessions) session.id]);
            },
          ),
        );
      }
      if (group.sessions.isNotEmpty) {
        final runningCount = group.sessions.where((session) => session.running).length;
        final totalCount = group.sessions.length;
        items.add(
          MenuEntry(
            id: 'delete-orphan-sessions',
            label: '删除全部会话…',
            icon: TapIcon.trash2,
            separated: items.isNotEmpty,
            danger: MenuDanger(
              confirm:
                  '删除「已删除的项目」中的 $totalCount 个会话？'
                  '${runningCount > 0 ? '其中 $runningCount 个正在运行，会先结束进程。' : ''}'
                  'CLI 自己的对话记录不受影响。',
              action: runningCount > 0 ? '结束并删除' : '删除',
            ),
            run: () => _deleteOrphanGroup(group),
          ),
        );
      }
      return items;
    }
    if (widget.workspace.isProjectRemoving(project.id)) return items;
    if (widget.onNewTeam != null) {
      items.add(
        MenuEntry(
          id: 'new-team',
          label: '新建团队协作…',
          icon: TapIcon.messagesSquare,
          run: () => widget.onNewTeam!(project),
        ),
      );
    }
    if ((project.server == null || project.server!.isEmpty) && _canAuthorizeLocalProjects) {
      items.add(
        MenuEntry(
          id: 'pool-authorize',
          label: '远程执行授权…',
          icon: TapIcon.server,
          run: () {
            unawaited(
              showPoolAuthorizeSheet(
                context,
                workspace: widget.workspace,
                project: project,
                onChanged: () => unawaited(_loadLocalPoolShares()),
              ),
            );
          },
        ),
      );
    }
    if (widget.mobile && _history) {
      items.add(
        MenuEntry(id: 'history', label: '从 CLI 的历史对话继续', icon: TapIcon.history, run: () => _openHistory(project)),
      );
    }
    if (_projectEdit) {
      items.add(
        MenuEntry(
          id: 'rename-project',
          label: '重命名项目',
          icon: TapIcon.folderPen,
          run: () => setState(() => _renamingProject = project.id),
        ),
      );
      final summary = projectSummary(widget.workspace.sessions, widget.activeId, project.id);
      items.add(
        MenuEntry(
          id: 'remove-project',
          label: '移除项目…',
          icon: TapIcon.folderMinus,
          separated: items.isNotEmpty,
          danger: MenuDanger(
            confirm: removeProjectText(project.name, summary),
            action: summary.running > 0 ? '结束并移除' : '移除',
          ),
          run: () => _removeProject(project),
        ),
      );
    }
    return items;
  }

  /// 項目在哪一台（其他伺服器的項目送到那台）。
  ServerSpace? _spaceOfProject(String id) =>
      widget.workspace.spaces.where((space) => space.projects.any((project) => project.id == id)).firstOrNull;

  /// 改項目的名稱：沒做成時寫在底部的提示列。
  Future<void> _renameProject(Project project, String name) async {
    final space = _spaceOfProject(project.id);
    try {
      if (space == null) throw const ApiError.unreachable();
      await space.api.patch<Object?>('/projects/${Uri.encodeComponent(project.id)}', {'name': name});
      await space.reloadProjects();
    } catch (error) {
      _fail(error, '改名失败');
    }
  }

  /// 改團隊的名稱：送出既有 PATCH 接口並就地更新該台伺服器的團隊清單；失敗時寫在底部的提示列。
  Future<void> _renameTeam(TeamSummary team, ServerSpace space, String name) async {
    try {
      final body = await space.api.patch<Map<String, dynamic>>('/teams/${Uri.encodeComponent(team.id)}', {
        'name': name,
      });
      space.putTeam(TeamSummary.fromJson(body, server: space.group));
    } catch (error) {
      _fail(error, '改名失败');
    }
  }

  Future<void> _deleteOrphanGroup(NavGroup group) async {
    final ids = [for (final session in group.sessions) session.id];
    if (ids.isEmpty) return;
    if (!_batchable) {
      final ops = _ops;
      for (final session in group.sessions) {
        await ops.remove(session);
      }
      if (mounted) {
        setState(() => _endedOpen.remove(orphanClosedKey(group.key)));
        _saveFolds();
      }
      return;
    }
    final result = await _batch(BatchAction.delete, withLineage(widget.workspace.sessions, widget.activeId, ids));
    final failed = failureText(BatchAction.delete, result);
    if (failed.isNotEmpty) throw _Failed(failed);
    if (mounted) {
      setState(() => _endedOpen.remove(orphanClosedKey(group.key)));
      _saveFolds();
    }
  }

  void _finishRemovedProject(ServerSpace space, Project project, Set<String> removedIds) {
    space.endRemovingProject(project.id);
    if (removedIds.isNotEmpty) {
      space.settle('delete', removedIds, DateTime.now().millisecondsSinceEpoch);
      widget.onRemoved?.call(removedIds);
    }
    invalidateHistory();
    _historyAt = 0;
    if (mounted) {
      setState(() {
        _collapsed.remove(project.id);
        _endedOpen.remove(project.id);
        _recentHistory = null;
      });
      _saveFolds();
    }
  }

  /// 從 Tap-Code 移除項目與它的會話（還在跑的先結束；硬碟上的檔案不動）：本機清單先拿掉已刪除的會話（正在看的在裡面就離開），
  /// 收起與展開的記錄一起清掉。逾時（狀態碼 0）時保留移除中狀態並輪詢項目清單；部分或全部失敗時同步後端最新清單並照實顯示原因。
  Future<void> _removeProject(Project project) async {
    final space = _spaceOfProject(project.id);
    if (space == null) throw const ApiError.unreachable();
    final before = {
      for (final session in space.sessions)
        if (session.projectId == project.id) session.id,
    };
    space.beginRemovingProject(project.id);
    try {
      await space.api.deleteWithin<Object?>(
        '/projects/${Uri.encodeComponent(project.id)}',
        const Duration(seconds: 30),
      );
    } catch (error) {
      final isProjectNotFound =
          error is ApiError &&
          error.status == 404 &&
          ((error.body is Map && (error.body as Map)['code'] == 'project_not_found') || error.message == '项目不存在');
      // 僅在後端明確回報「项目不存在」且重讀項目清單確認該項目確實已不在時，才當作已由其他裝置或前次請求移除成功收尾；
      // 轉發層「未找到该服务器」、反向代理路徑錯誤或重讀失敗時，照一般失敗顯示錯誤且不移走本機會話。
      if (isProjectNotFound && await space.confirmProjectGone(project.id)) {
        await space.refresh();
        _finishRemovedProject(space, project, before);
        return;
      }
      if (error is ApiError && error.status == 0) {
        // 逾時或連線暫時中斷時後端可能仍在刪除，也可能請求尚未進到後端：保留「正在移除」狀態阻擋自動恢復，定時重讀項目清單直到消失或屆滿。
        space.pollProjectRemoval(
          project.id,
          beforeSessionIds: before,
          onGone: (gone) => _finishRemovedProject(space, project, gone),
          onTimeout: (gone) {
            if (gone.isNotEmpty) {
              widget.onRemoved?.call(gone);
              invalidateHistory();
              _historyAt = 0;
              if (mounted) setState(() => _recentHistory = null);
            }
            if (mounted) _fail('未能确认移除结果。项目仍在会话栏中时，请重新移除。', '移除项目失败');
          },
        );
        return;
      }
      space.endRemovingProject(project.id);
      final body = error is ApiError ? error.body : null;
      final reportedRemoved = <String>{
        if (body is Map && body['removed'] is List)
          for (final id in body['removed'] as List)
            if (id is String && id.isNotEmpty) id,
      };
      if (reportedRemoved.isNotEmpty) {
        space.settle('delete', reportedRemoved, DateTime.now().millisecondsSinceEpoch);
        widget.onRemoved?.call(reportedRemoved);
      }
      await Future.wait([space.refresh(), space.reloadProjects()]);
      final remaining = {for (final session in space.sessions) session.id};
      final extraGone = before.difference(remaining).difference(reportedRemoved);
      if (extraGone.isNotEmpty) widget.onRemoved?.call(extraGone);
      if (reportedRemoved.isNotEmpty || extraGone.isNotEmpty) {
        invalidateHistory();
        _historyAt = 0;
        if (mounted) setState(() => _recentHistory = null);
      }
      if (mounted && !_menuOpen) _fail(error, '移除项目失败');
      rethrow;
    }
    _finishRemovedProject(space, project, before);
    await space.reloadProjects();
  }

  bool _isRecentProjectBlocked(ServerSpace? local, HistoryItem item) {
    if (local == null) return false;
    if (item.projectId != null && local.isProjectRemoving(item.projectId!)) return true;
    final matching = local.projects
        .where((project) => project.server == null && (project.id == item.projectId || project.path == item.cwd))
        .firstOrNull;
    return matching != null && local.isProjectRemoving(matching.id);
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 接着之前的对话

  /// 讀 CLI 裡最近的對話（本機的；各 CLI 一份，接成一份；一分鐘內不再讀，網頁端 App.tsx 的 historyQuery）。
  void _ensureHistory() {
    final local = _local;
    if (local == null || local.capabilities['history'] != true || _historyLoading) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_recentHistory != null && now - _historyAt < 60000) return;
    _historyLoading = true;
    Future<List<HistoryItem>> one(String agent) => local.api
        .get<Object?>('/history?agent=${Uri.encodeQueryComponent(agent)}')
        .then((json) => historyItems(json, agent))
        .catchError((Object _) => <HistoryItem>[]);
    unawaited(
      Future.wait([for (final cli in clis) one(cli.id)]).then((lists) {
        _historyLoading = false;
        _historyAt = DateTime.now().millisecondsSinceEpoch;
        if (mounted) setState(() => _recentHistory = mergeHistory(lists));
      }),
    );
  }

  /// 點了一段最近的對話：在 Tap-Code 裡接著做（目錄還不是項目時先建一個），開好了換過去（網頁端 App.tsx 的
  /// resumeHistory）。沒開成時提示原因。
  Future<void> _resume(HistoryItem item) async {
    final local = _local;
    if (local == null || _resuming != null || _isRecentProjectBlocked(local, item)) return;
    setState(() => _resuming = '${item.agent}:${item.agentSessionId}');
    try {
      var projectId = local.projects
          .where((project) => project.server == null && (project.id == item.projectId || project.path == item.cwd))
          .firstOrNull
          ?.id;
      if (projectId == null) {
        final name = basename(item.cwd);
        final created = await local.createProject(name: name.isNotEmpty ? name : item.cwd, path: item.cwd);
        projectId = created.id;
      }
      final session = await local.createSession(
        projectId: projectId,
        agent: item.agent,
        args: resumeArgs(item.agent, item.agentSessionId),
        replaces: item.tapSessionId,
      );
      invalidateHistory();
      _historyAt = 0;
      widget.onLaunched?.call(session);
    } catch (error) {
      // 跟網頁端一樣在上方提示原因（gitNotice 的 notify）。
      if (mounted) showGitNotice(context, '无法打开这段对话：$error', error: true);
    } finally {
      if (mounted) setState(() => _resuming = null);
    }
  }

  /// 看不到的資料夾：自己收起的，或整台收起的。
  bool _hiddenGroup(NavGroup group, {bool ignoreServerFold = false}) {
    final server = group.server;
    return _collapsed.contains(group.key) ||
        (!ignoreServerFold && server != null && _collapsed.contains(serverKey(server)));
  }

  bool _isEndedOpen(NavGroup group) =>
      group.project == null ? !_endedOpen.contains(orphanClosedKey(group.key)) : _endedOpen.contains(group.key);

  /// 資料夾裡先列還在跑或休眠待喚醒的（派出去的會話接在派它的會話正下方，見 dispatch.dart），已結束的收在最下面一列「已结束 N 个」裡
  /// （點開才列出，見 splitEnded；屬於已不存在項目的孤兒分組預設展開以便檢視與刪除）。
  ({List<Session> live, List<Session> ended, Set<String> nested}) _layoutOf(NavGroup group) {
    final split = splitEnded(group.sessions, widget.activeId, _isEndedOpen(group));
    final nest = nestDispatched(split.live, widget.workspace.sessions);
    return (live: nest.order, ended: split.ended, nested: nest.nested);
  }

  /// 資料夾裡看得到的會話：還在跑或休眠的，展開了「已结束」時接著列已結束的。
  List<Session> _shownIn(NavGroup group) {
    final layout = _layoutOf(group);
    return _isEndedOpen(group) ? [...layout.live, ...layout.ended] : layout.live;
  }

  /// 頂端（`.sidebar-head`）的「Tap-Code」：主題的掛勾樣式（`[data-part="sidebar-head"]`）寫的字體、字重、字色、字距、大小寫
  /// 往下繼承到這幾個字（網頁端的 `.brand strong`）。
  Widget _brand(TapColors c, PartStyle part, TextStyle base) => Text(
    PartText.text(part, 'Tap Code'),
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: PartText.style(part, base),
  );

  Widget _scopeResetChip(TapColors c, {required double px}) => FocusTap(
    onTap: () => _setServerScope(null),
    radius: TapSizes.radiusPill,
    unit: px,
    child: Semantics(
      container: true,
      button: true,
      label: '显示全部连接',
      excludeSemantics: true,
      onTap: () => _setServerScope(null),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _setServerScope(null),
          excludeFromSemantics: true,
          child: Container(
            height: 24 * px,
            padding: EdgeInsets.symmetric(horizontal: 7 * px),
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 3 * px,
              children: [
                TapIconView(TapIcon.x, size: 10.5 * px, stroke: 2.2, color: c.mutedFg),
                Text(
                  '全部',
                  style: TapText.sans(10.5, height: 14.0, weight: FontWeight.w500, color: c.fg2),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget _head(
    TapColors c,
    Link link, {
    required bool canSwitch,
    required String switcherTitle,
    required String? activeScope,
  }) => ThemePart(
    part: 'sidebar-head',
    effects: false,
    builder: (context, part) {
      final chromeLeading = WindowChrome.leadingOf(context);
      final leftPad = chromeLeading > 0 ? math.max(12.0, chromeLeading) : 12.0;
      final localHost = (widget.workspace.spaces.firstOrNull?.info?.host ?? '').trim();
      final showHost =
          !canSwitch && localHost.isNotEmpty && localHost != '本机' && localHost != 'Tap-Code' && localHost != 'Tap Code';
      final brandRow = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IgnorePointer(
            ignoring: WindowChrome.isMacOS,
            child: ViewPrefs.mascotsOf(context)
                ? const MascotView(Mascot.tapCode, width: 20, height: 20)
                : const BrandIcon(size: 19),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: IgnorePointer(
              ignoring: WindowChrome.isMacOS,
              child: canSwitch
                  ? Text(
                      switcherTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: c.fg, letterSpacing: -0.13),
                    )
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 5,
                      children: [
                        _brand(
                          c,
                          part,
                          TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: c.fg, letterSpacing: -0.13),
                        ),
                        if (showHost)
                          Flexible(
                            child: Text(
                              localHost,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(10.8, height: 16, color: c.mutedFg),
                            ),
                          ),
                      ],
                    ),
            ),
          ),
          if (canSwitch) ...[const SizedBox(width: 4), TapIconView(TapIcon.chevronDown, size: 13, color: c.mutedFg)],
        ],
      );
      return SizedBox(
        height: chromeLeading > 0 ? 46 * desktopPx : 48,
        child: WindowDragStack(
          child: Padding(
            padding: EdgeInsets.fromLTRB(leftPad, 0, 6, 0),
            child: LayoutBuilder(
              builder: (context, box) => Row(
                spacing: 6,
                children: [
                  Expanded(
                    child: canSwitch
                        ? _Pressable(
                            label: '切换服务器：$switcherTitle',
                            hint: workspaceLinkLabel(link),
                            accessibleTap: true,
                            radius: TapSizes.radiusSm,
                            hover: false,
                            onTap: () => unawaited(_openServerSwitcher(link, activeScope)),
                            child: Container(
                              constraints: const BoxConstraints(minHeight: 36),
                              alignment: Alignment.centerLeft,
                              padding: const EdgeInsets.symmetric(horizontal: 2),
                              child: brandRow,
                            ),
                          )
                        : Align(alignment: Alignment.centerLeft, child: brandRow),
                  ),
                  // 介面放大或螢幕很窄時放不下版本號：讓給名稱與連線狀態，不擠掉它們。
                  if (widget.onVersion case final open? when box.maxWidth >= 286)
                    SidebarVersion(info: widget.workspace.spaces.firstOrNull?.info, onTap: open),
                  if (activeScope != null) _scopeResetChip(c, px: 1) else _LinkStatusPill(link: link, px: 1),
                  TouchHitPad(
                    minWidth: 40,
                    minHeight: 40,
                    child: _IconButton(icon: TapIcon.x, label: '关闭会话列表', size: 32, glyph: 17, onTap: widget.onClose),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );

  /// 手機底部主操作浮卡行：並排 Claude 中性浮卡（「新会话」與「搜索」），與桌面 QuickRow 統一審美，不再使用實心橘磚。
  Widget _mobileActionCards(TapColors c) {
    Widget card({
      required TapIcon icon,
      required Color iconColor,
      required String label,
      required VoidCallback onTap,
    }) => _Pressable(
      label: label,
      accessibleTap: true,
      radius: TapSizes.radiusMd,
      background: c.panelBg,
      border: Border.all(color: c.border),
      shadows: _activeCardShadow(context, 1),
      hover: false,
      onTap: onTap,
      child: SizedBox(
        height: 41,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          spacing: 6,
          children: [
            TapIconView(icon, size: 15.5, color: iconColor),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(12.8, height: 18.0, weight: FontWeight.w500, letterSpacing: noSpacing, color: c.fg),
              ),
            ),
          ],
        ),
      ),
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
      child: Row(
        spacing: 8,
        children: [
          Expanded(
            child: card(icon: TapIcon.squarePen, iconColor: c.brand, label: '新会话', onTap: () => widget.onNew(null)),
          ),
          SizedBox(
            width: 100,
            child: card(icon: TapIcon.search, iconColor: c.mutedFg, label: '搜索', onTap: () => widget.onMissing('搜索')),
          ),
        ],
      ),
    );
  }

  Widget _workspaceRow(
    TapColors c, {
    required String name,
    required TapIcon icon,
    required Link link,
    required String? activeScope,
  }) {
    final px = _px;
    final status = workspaceLinkLabel(link);
    return Padding(
      padding: EdgeInsets.fromLTRB(8 * px, 0, 8 * px, 6 * px),
      child: Row(
        spacing: 6 * px,
        children: [
          Expanded(
            child: _Pressable(
              label: '切换服务器：$name',
              hint: status,
              accessibleTap: true,
              radius: TapSizes.radiusSm * px,
              background: c.muted.withValues(alpha: 0.45),
              hoverBackground: c.muted,
              hover: _fine,
              onTap: () => unawaited(_openServerSwitcher(link, activeScope)),
              child: Container(
                height: 30 * px,
                padding: EdgeInsets.symmetric(horizontal: 9 * px),
                child: Row(
                  spacing: 7 * px,
                  children: [
                    TapIconView(icon, size: 14.5 * px, color: c.fg2),
                    Expanded(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(12.2, height: 17.5, weight: FontWeight.w600, color: c.fg),
                      ),
                    ),
                    LinkDot(link, size: 6 * px),
                    TapIconView(TapIcon.chevronDown, size: 13.5 * px, color: c.mutedFg),
                  ],
                ),
              ),
            ),
          ),
          if (activeScope != null) _scopeResetChip(c, px: px),
        ],
      ),
    );
  }

  /// 電腦版的頂端（`.app:not(.is-mobile) .sidebar-head`）：44 高（Mac 版有紅黃綠時為 46 高與標籤列對齊），左邊空出固定在左上角的收起鍵，沒有關閉鍵。
  Widget _deskHead(TapColors c, {bool canSwitch = false}) => ThemePart(
    part: 'sidebar-head',
    effects: false,
    builder: (context, part) {
      final chromeLeading = WindowChrome.leadingOf(context);
      final hasTraffic = chromeLeading > 0;
      final leftPad = hasTraffic ? chromeLeading + 40 * desktopPx : 48 * desktopPx;
      final localHost = (widget.workspace.spaces.firstOrNull?.info?.host ?? '').trim();
      final showHost =
          !canSwitch && localHost.isNotEmpty && localHost != '本机' && localHost != 'Tap-Code' && localHost != 'Tap Code';
      return SizedBox(
        height: (hasTraffic ? 46 : 44) * desktopPx,
        child: WindowDragStack(
          child: Padding(
            padding: EdgeInsets.only(left: leftPad, right: 8 * desktopPx),
            child: Row(
              children: [
                IgnorePointer(
                  ignoring: WindowChrome.isMacOS,
                  child: ViewPrefs.mascotsOf(context)
                      ? const MascotView(Mascot.tapCode, width: 20 * desktopPx, height: 20 * desktopPx)
                      : const BrandIcon(size: 20 * desktopPx),
                ),
                const SizedBox(width: 8 * desktopPx),
                Expanded(
                  child: IgnorePointer(
                    ignoring: WindowChrome.isMacOS,
                    child: Row(
                      spacing: 6 * desktopPx,
                      children: [
                        _brand(c, part, TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: c.fg)),
                        if (showHost)
                          Flexible(
                            child: Text(
                              localHost,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(10.8, height: 16, color: c.mutedFg),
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
      );
    },
  );

  /// 電腦版的快捷列（`.nav-quick`）：頂部僅保留新会话與搜索，定时任务、历史对话与插件移至底部工具列，釋放會話列表空間。
  Widget _deskQuick(TapColors c) {
    final mac = defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;
    // 用外框時只有目前那一列是亮的：新会话與搜索併成一行，沒有底也沒有框。
    if (_framed) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(8 * desktopPx, 0, 8 * desktopPx, 10 * desktopPx),
        child: Row(
          spacing: 4 * desktopPx,
          children: [
            Expanded(
              child: QuickRow(icon: TapIcon.squarePen, label: '新会话', flat: true, onTap: () => widget.onNew(null)),
            ),
            QuickRow(
              icon: TapIcon.search,
              label: '搜索',
              shortcut: mac ? '⌘K' : 'Ctrl K',
              flat: true,
              compact: true,
              onTap: () => widget.onMissing('搜索'),
            ),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(8 * desktopPx, 0, 8 * desktopPx, 6 * desktopPx),
      child: Column(
        spacing: 4 * desktopPx,
        children: [
          QuickRow(icon: TapIcon.squarePen, label: '新会话', primary: true, onTap: () => widget.onNew(null)),
          QuickRow(
            icon: TapIcon.search,
            label: '搜索',
            shortcut: mac ? '⌘K' : 'Ctrl K',
            onTap: () => widget.onMissing('搜索'),
          ),
        ],
      ),
    );
  }

  Future<void> _markAllRead(List<Session> unreadList) async {
    final touched = <ServerSpace>{};
    for (final session in unreadList) {
      final space = widget.workspace.spaceOf(session.id);
      if (space == null) continue;
      try {
        await space.api.post<Object?>('/sessions/${Uri.encodeComponent(session.id)}/seen');
        touched.add(space);
      } catch (_) {}
    }
    for (final space in touched) {
      unawaited(space.refresh());
    }
  }

  void _openListMenu(Offset at, {required List<Session> unreadSessions, required List<String> collapsibleKeys}) {
    final allCollapsed = collapsibleKeys.isNotEmpty && collapsibleKeys.every(_collapsed.contains);
    setState(() {
      _menuOpen = true;
      _swiped = null;
    });
    showContextMenu(
      context,
      x: at.dx,
      y: at.dy,
      dropdown: true,
      area: _menuArea(),
      items: [
        MenuEntry(
          id: 'sort-active',
          label: '项目按活跃排序',
          icon: _sort == NavSort.active ? TapIcon.check : TapIcon.clock,
          run: () => setState(() => _sort = NavSort.active),
        ),
        MenuEntry(
          id: 'sort-project',
          label: '固定项目顺序',
          icon: _sort == NavSort.project ? TapIcon.check : TapIcon.folder,
          run: () => setState(() => _sort = NavSort.project),
        ),
        MenuEntry(
          id: 'sort-timeline',
          label: '扁平时间线',
          icon: _sort == NavSort.timeline ? TapIcon.check : TapIcon.history,
          run: () => setState(() => _sort = NavSort.timeline),
        ),
        if (collapsibleKeys.isNotEmpty)
          MenuEntry(
            id: 'fold-all',
            label: allCollapsed ? '全部展开' : '全部收起',
            icon: TapIcon.chevronsDownUp,
            separated: true,
            run: () {
              setState(() {
                if (allCollapsed) {
                  _collapsed.removeAll(collapsibleKeys);
                } else {
                  _collapsed.addAll(collapsibleKeys);
                }
              });
              _saveFolds();
            },
          ),
        if (unreadSessions.isNotEmpty)
          MenuEntry(
            id: 'read-all',
            label: '全部标为已读（${unreadSessions.length}）',
            icon: TapIcon.checkCheck,
            separated: collapsibleKeys.isEmpty,
            run: () => unawaited(_markAllRead(unreadSessions)),
          ),
      ],
      onClose: () {
        if (mounted) setState(() => _menuOpen = false);
      },
    );
  }

  /// 「会话」單行微控標題列：整合「全部 | 活跃 | ● 待处理 N」微篩選、排序與收起選單、多選按鈕。
  Widget _heading(
    TapColors c, {
    int waitingCount = 0,
    _ListFilter filter = _ListFilter.all,
    List<Session> unreadSessions = const [],
    List<String> collapsibleKeys = const [],
  }) {
    final button = _batchable && _allSelectable.isNotEmpty;
    final amber = mix(c.warning, 0.75, c.fg);
    final touch = !_fine;

    Widget chip({
      required String label,
      required bool active,
      required VoidCallback onTap,
      Color? dotColor,
      Color? activeTextColor,
      Color? bgColor,
      Color? borderColor,
      String? hint,
    }) {
      if (_framed) return _filterTab(c, label: label, active: active, hint: hint, color: activeTextColor, onTap: onTap);
      final pill = FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusPill,
        unit: _px,
        child: Semantics(
          container: true,
          button: true,
          toggled: active,
          label: label,
          hint: hint,
          excludeSemantics: true,
          onTap: onTap,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              excludeFromSemantics: true,
              child: Container(
                padding: EdgeInsets.symmetric(horizontal: (dotColor != null ? 6 : 5.5) * _px, vertical: 1.5 * _px),
                decoration: BoxDecoration(
                  color: bgColor ?? (active ? c.panelBg : const Color(0x00000000)),
                  border: Border.all(color: borderColor ?? (active ? c.border : const Color(0x00000000)), width: _px),
                  borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 3.5 * _px,
                  children: [
                    if (dotColor != null)
                      Container(
                        width: 5.5 * _px,
                        height: 5.5 * _px,
                        decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
                      ),
                    Text(
                      label,
                      style: TapText.sans(
                        10.2143,
                        height: 14,
                        weight: active ? FontWeight.w600 : FontWeight.w500,
                        letterSpacing: noSpacing,
                        color: active ? (activeTextColor ?? c.fg) : (activeTextColor ?? c.mutedFg),
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      return touch ? TouchHitPad(minHeight: 32, child: pill) : pill;
    }

    return Container(
      constraints: BoxConstraints(minHeight: _fine ? 26 * desktopPx : 34),
      padding: EdgeInsets.fromLTRB(8, _fine ? 0 : 2, 2, 0),
      child: Row(
        spacing: 4 * _px,
        children: [
          Expanded(
            child: ScrollConfiguration(
              behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  spacing: (_framed ? 14 : 4) * _px,
                  children: [
                    if (!_framed || _selecting)
                      Text(
                        '会话',
                        style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.mutedFg),
                      ),
                    if (!_selecting) ...[
                      chip(
                        label: '全部',
                        active: filter == _ListFilter.all,
                        onTap: () => setState(() => _filter = _ListFilter.all),
                      ),
                      chip(
                        label: '活跃',
                        active: filter == _ListFilter.active,
                        onTap: () => setState(
                          () => _filter = _filter == _ListFilter.active ? _ListFilter.all : _ListFilter.active,
                        ),
                      ),
                      if (waitingCount > 0)
                        chip(
                          label: '待处理 $waitingCount',
                          active: filter == _ListFilter.waiting,
                          dotColor: c.warning,
                          activeTextColor: amber,
                          bgColor: mix(c.warning, filter == _ListFilter.waiting ? 0.22 : 0.11, c.sidebarBg),
                          borderColor: filter == _ListFilter.waiting
                              ? mix(c.warning, 0.55, c.border)
                              : const Color(0x00000000),
                          hint: filter == _ListFilter.waiting ? '点击显示全部会话' : '点击仅查看待处理会话',
                          onTap: () => setState(
                            () => _filter = _filter == _ListFilter.waiting ? _ListFilter.all : _ListFilter.waiting,
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          if (!_selecting)
            Builder(
              builder: (anchor) => TouchHitPad(
                minWidth: touch ? 36 : 0,
                minHeight: touch ? 36 : 0,
                child: _IconButton(
                  icon: TapIcon.slidersHorizontal,
                  label: '排序与列表操作',
                  size: _fine ? 24 * desktopPx : 28,
                  glyph: 13.5,
                  radius: TapSizes.radiusXs * 6 / 5,
                  pressed: _sort != NavSort.active,
                  onTap: () {
                    final rect = overlayRect(anchor);
                    _openListMenu(
                      Offset(rect.right, rect.bottom + 4 * _px),
                      unreadSessions: unreadSessions,
                      collapsibleKeys: collapsibleKeys,
                    );
                  },
                ),
              ),
            ),
          if (button)
            TouchHitPad(
              minWidth: touch ? 36 : 0,
              minHeight: touch ? 36 : 0,
              child: _IconButton(
                icon: TapIcon.listChecks,
                label: _selecting ? '完成选择' : '选择多个会话',
                size: _fine ? 26 * desktopPx : 28,
                glyph: 15,
                radius: TapSizes.radiusXs * 6 / 5,
                pressed: _selecting,
                onTap: () => _selecting ? _finish() : _begin(const []),
              ),
            ),
        ],
      ),
    );
  }

  /// 用外框時的篩選：只有字，選著的深一階、粗一點。
  Widget _filterTab(
    TapColors c, {
    required String label,
    required bool active,
    required VoidCallback onTap,
    String? hint,
    Color? color,
  }) {
    final tab = Semantics(
      container: true,
      button: true,
      toggled: active,
      label: label,
      hint: hint,
      excludeSemantics: true,
      onTap: onTap,
      child: _HoverRow(
        onTap: onTap,
        builder: (hover) => Padding(
          padding: EdgeInsets.symmetric(vertical: 4 * _px),
          child: Text(
            label,
            style: TapText.sans(
              11.6071,
              height: 16,
              weight: active ? FontWeight.w600 : FontWeight.w400,
              color: color ?? (active ? c.fg : (hover ? c.fg2 : c.mutedFg)),
            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ),
      ),
    );
    return _fine ? tab : TouchHitPad(minHeight: 32, child: tab);
  }

  /// 用外框時分組標題後面的箭頭：收著、滑過（觸控一直）才看得到，不在每一組前面都排一個。
  Widget _foldHint(TapColors c, {required bool folded, required String hoverKey}) => AnimatedOpacity(
    duration: TapMotion.fast,
    opacity: folded || !_fine || _hoverFolder == hoverKey ? 1 : 0,
    child: _Chevron(open: !folded, color: c.mutedFg),
  );

  /// 記下滑鼠停在哪一個標題上（[_headRow] 以外的標題用）。
  Widget _hoverHead(String key, Widget child) => MouseRegion(
    onEnter: (_) => setState(() => _hoverFolder = key),
    onExit: (_) {
      if (_hoverFolder == key) setState(() => _hoverFolder = null);
    },
    child: child,
  );

  /// 用外框時分組標題的字：安靜的小字，讓裡面的會話標題當主角。
  TextStyle _groupLabel(TapColors c) =>
      TapText.sans(11.6071, height: 16.7143, weight: FontWeight.w500, color: c.mutedFg);

  /// 縮一層的內容：左邊一條接縫色的線；用外框時只縮排、不畫線（[plain] 是那時縮多少）。
  Widget _branch(
    TapColors c, {
    required double left,
    required double gap,
    required double plain,
    required Widget child,
  }) => Container(
    margin: EdgeInsets.only(left: (_framed ? plain : left) * _px),
    padding: _framed ? null : EdgeInsets.only(left: gap * _px),
    decoration: _framed
        ? null
        : BoxDecoration(
            border: Border(
              left: BorderSide(color: c.border, width: _px),
            ),
          ),
    child: child,
  );

  /// 無邊框平靜微標籤膠囊（如「本机」「直连」「中转」「已休眠」）。
  Widget _microBadge(TapColors c, String text) => Container(
    padding: EdgeInsets.symmetric(horizontal: 5 * _px, vertical: 1.5 * _px),
    decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * _px)),
    child: Text(
      text,
      maxLines: 1,
      style: TapText.sans(10.0, height: 13.5, weight: FontWeight.w500, letterSpacing: noSpacing, color: c.mutedFg),
    ),
  );

  /// 根伺服器分組標題列（有多台中轉伺服器時顯示）：區分真實本機迴路（「本机」）與遠端直連伺服器（「直连」），並支援折疊。
  Widget _localServerHeader(
    TapColors c, {
    required ServerSpace? local,
    required String displayName,
    required bool isLocalRoot,
    required String host,
    required bool folded,
    required bool isFiltered,
    required List<Session> localSessions,
  }) {
    final badge = isLocalRoot ? '本机' : '直连';
    final primaryName = isLocalRoot && displayName == '本机' && host.isNotEmpty && host != '本机' ? host : displayName;
    final showHost = host.isNotEmpty && host != '本机' && host != primaryName;
    final waiting = localSessions.where(needsYou).length;
    final unread = localSessions.any((session) => session.id != widget.activeId && isUnread(session));
    final icon = isLocalRoot
        ? TapIcon.laptop
        : iconOf(
            iconIdOf(icon: widget.workspace.servers.active?.icon, remoteIcon: local?.info?.icon, os: local?.info?.os),
          );
    final semanticLabel = isLocalRoot && displayName == '本机'
        ? (host.isNotEmpty && host != '本机' ? '本机，$host' : '本机')
        : [displayName, badge, if (showHost) host].join('，');
    return _Pressable(
      label: semanticLabel,
      radius: TapSizes.radiusSm * _px,
      hover: _fine,
      onTap: isFiltered ? () {} : () => _fold(_localServerFoldKey),
      child: Container(
        constraints: BoxConstraints(minHeight: (_fine ? 26 : 30) * 13 / 14),
        padding: EdgeInsets.fromLTRB(6 * _px, (_fine ? 4 : 6) * _px, 8 * _px, 2 * _px),
        child: Row(
          spacing: 5 * _px,
          children: [
            _Chevron(open: !folded, color: c.mutedFg),
            TapIconView(icon, size: 12.5 * _px, color: isLocalRoot ? c.mutedFg : c.fg2, stroke: 2),
            if (!isLocalRoot || primaryName != badge)
              Flexible(
                child: Text(
                  primaryName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(12.2, height: 16.7143, weight: FontWeight.w600, color: c.fg),
                ),
              ),
            _microBadge(c, badge),
            if (showHost)
              Flexible(
                child: Text(
                  host,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(10.4, height: 15.0, color: c.mutedFg.withValues(alpha: 0.85)),
                ),
              ),
            if (folded && waiting > 0)
              Semantics(
                label: '$waiting 个在等你',
                excludeSemantics: true,
                child: Container(
                  constraints: BoxConstraints(minWidth: 16 * _px),
                  height: 16 * _px,
                  padding: EdgeInsets.symmetric(horizontal: 4 * _px),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: c.warning,
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * _px),
                  ),
                  child: Text(
                    '$waiting',
                    style: TapText.sans(
                      10 * _px,
                      height: 16 * _px,
                      weight: FontWeight.w600,
                      color: const Color(0xFF231000),
                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                ),
              ),
            if (folded && waiting == 0 && unread) _dot(c, '有新回复'),
          ],
        ),
      ),
    );
  }

  /// 「团队协作」分組標題列（可整區折疊，顯示「N 活跃 · M 待批」摘要、新建按鈕，以及右鍵／長按選單）。
  Widget _teamsHeader(
    TapColors c, {
    required int count,
    required int activeCount,
    required int alerts,
    required bool folded,
    required bool isFiltered,
  }) {
    final entries = teamsHeaderMenuEntries(onNewTeam: widget.onNewTeam == null ? null : () => widget.onNewTeam!(null));
    void openMenu(Offset at) {
      if (entries.isEmpty || _selecting) return;
      setState(() {
        _menuOpen = true;
        _swiped = null;
      });
      showContextMenu(
        context,
        x: at.dx,
        y: at.dy,
        area: _menuArea(),
        items: entries,
        onClose: () {
          if (mounted) setState(() => _menuOpen = false);
        },
      );
    }

    final summaryParts = <String>[if (activeCount > 0) '$activeCount 活跃', if (alerts > 0) '$alerts 待批'];
    final summaryText = summaryParts.isNotEmpty ? summaryParts.join(' · ') : '$count';

    return _hoverHead(
      _teamsSectionFoldKey,
      Container(
        constraints: BoxConstraints(minHeight: (_fine ? 26 : 32) * 13 / 14),
        padding: EdgeInsets.fromLTRB(4 * _px, (_framed ? 8 : 6) * _px, 2 * _px, 2 * _px),
        child: Row(
          spacing: 4 * _px,
          children: [
            Expanded(
              child: Builder(
                builder: (headerContext) {
                  void openAtHeader() {
                    final rect = overlayRect(headerContext);
                    openMenu(Offset(rect.left + 24, rect.bottom - 2));
                  }

                  // 沿用與團隊列／會話列相同的 _Pressable 手勢與無障礙容器，確保手機網頁版觸控長按與讀屏行為一致。
                  return _Pressable(
                    label: '团队协作，$count 个团队${alerts > 0 ? '，$alerts 项待批' : ''}',
                    radius: TapSizes.radiusSm * _px,
                    hover: _fine,
                    focusable: false,
                    background: const Color(0x00000000),
                    onTap: isFiltered ? () {} : () => _fold(_teamsSectionFoldKey),
                    onSecondary: entries.isEmpty || _selecting ? null : (pos) => openMenu(overlayPoint(context, pos)),
                    onHold: entries.isEmpty || _selecting ? null : (_) => openAtHeader(),
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: 4 * _px, vertical: 2 * _px),
                      child: Row(
                        spacing: 5 * _px,
                        children: [
                          if (!_framed) ...[
                            _Chevron(open: !folded, color: c.mutedFg),
                            TapIconView(TapIcon.messagesSquare, size: 12 * _px, color: c.mutedFg),
                          ],
                          Text(
                            '团队协作',
                            style: _framed
                                ? _groupLabel(c)
                                : TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.mutedFg),
                          ),
                          if (_framed) _foldHint(c, folded: folded, hoverKey: _teamsSectionFoldKey),
                          Expanded(
                            child: Align(
                              alignment: Alignment.centerRight,
                              child: Text(
                                // 展開時底下每個團隊自己寫著，不重複。
                                _framed && !folded ? '' : summaryText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(
                                  10.2,
                                  height: 14.5,
                                  weight: alerts > 0 ? FontWeight.w600 : FontWeight.w400,
                                  color: alerts > 0 ? mix(c.warning, 0.75, c.fg) : c.mutedFg,
                                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
            if (widget.onNewTeam != null)
              _RevealOnFocus(
                shown: !_framed || !_fine || _hoverFolder == _teamsSectionFoldKey,
                child: TouchHitPad(
                  minWidth: !_fine ? 36 : 0,
                  minHeight: !_fine ? 36 : 0,
                  child: _IconButton(
                    icon: TapIcon.plus,
                    label: '新建团队协作',
                    size: _fine ? 24 * desktopPx : 28,
                    glyph: 13,
                    radius: TapSizes.radiusXs * 6 / 5,
                    onTap: () => widget.onNewTeam!(null),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 側欄中完整團隊分組與簡易團隊分組共用的可折疊卡片與縮排成員容器。
  Widget _teamGroupCard(
    TapColors c, {
    required String teamId,
    required String teamName,
    required bool folded,
    required VoidCallback onToggleFold,
    String? folderName,
    required String subtitle,
    required int alerts,
    bool alertDestructive = false,
    bool renaming = false,
    ValueChanged<String?>? onRenameDone,
    required VoidCallback onHeaderTap,
    ValueChanged<Offset>? onSecondary,
    ValueChanged<BuildContext>? onHold,
    required List<Widget> Function() buildMemberRows,
  }) {
    final px = _px;
    final selected = widget.activeTeamId == teamId && _browsing == null;
    final card = selected && !_framed;
    final folder = folderName?.trim();
    final hasFolder = folder != null && folder.isNotEmpty;
    final header = renaming && onRenameDone != null
        ? Container(
            padding: EdgeInsets.symmetric(horizontal: 6 * px, vertical: 6 * px),
            decoration: BoxDecoration(color: c.brandSoft, borderRadius: BorderRadius.circular(TapSizes.radiusSm * px)),
            child: Row(
              spacing: 6 * px,
              children: [
                Padding(
                  padding: EdgeInsets.all(2 * px),
                  child: _Chevron(open: !folded, color: c.mutedFg),
                ),
                Container(
                  width: 24 * px,
                  height: 24 * px,
                  decoration: BoxDecoration(
                    color: c.bg,
                    border: Border.all(color: mix(c.brand, 0.35, c.border), width: px),
                    borderRadius: BorderRadius.circular(6 * px),
                  ),
                  alignment: Alignment.center,
                  child: TapIconView(TapIcon.messagesSquare, size: 13 * px, color: c.brand),
                ),
                Expanded(
                  child: _RenameField(label: '团队名称', initial: teamName, onDone: onRenameDone),
                ),
              ],
            ),
          )
        : _Pressable(
            label: hasFolder ? '团队 $teamName，$folder，$subtitle' : '团队 $teamName，$subtitle',
            radius: TapSizes.radiusSm * px,
            background: selected ? _currentGround(c) : null,
            border: card ? Border.all(color: c.border, width: px) : null,
            shadows: card ? _activeCardShadow(context, px) : null,
            hover: _fine,
            onTap: onHeaderTap,
            onSecondary: onSecondary,
            onHold: onHold,
            child: Stack(
              children: [
                if (card) _activeRail(c, px, inset: 6),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    card ? 7 * px : 8 * px,
                    card ? 5 * px : 6 * px,
                    card ? 5 * px : 6 * px,
                    card ? 5 * px : 6 * px,
                  ),
                  child: Row(
                    spacing: 6 * px,
                    crossAxisAlignment: _framed ? CrossAxisAlignment.start : CrossAxisAlignment.center,
                    children: [
                      // 用外框時照會話列的欄位：記號、圖示（中心離列的左緣 33）、名稱；箭頭在右邊。
                      if (_framed)
                        SizedBox(
                          height: 17.5,
                          child: Row(
                            spacing: 6 * px,
                            children: [
                              StateMark(
                                alerts == 0
                                    ? MarkKind.none
                                    : alertDestructive
                                    ? MarkKind.blocked
                                    : MarkKind.waiting,
                                size: 10 * px,
                              ),
                              SizedBox(
                                width: 18 * px + 2 * px,
                                child: Align(
                                  alignment: const Alignment(-0.6, 0),
                                  child: TapIconView(
                                    TapIcon.messagesSquare,
                                    size: 14 * px,
                                    color: selected ? c.fg : c.fg2,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        )
                      else ...[
                        TouchHitPad(
                          minWidth: !_fine ? 36 : 0,
                          minHeight: !_fine ? 36 : 0,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: onToggleFold,
                            child: Padding(
                              padding: EdgeInsets.all(2 * px),
                              child: _Chevron(open: !folded, color: c.mutedFg),
                            ),
                          ),
                        ),
                        Container(
                          width: 24 * px,
                          height: 24 * px,
                          decoration: BoxDecoration(
                            color: c.bg,
                            border: Border.all(color: selected ? mix(c.brand, 0.35, c.border) : c.border, width: px),
                            borderRadius: BorderRadius.circular(6 * px),
                          ),
                          alignment: Alignment.center,
                          child: TapIconView(TapIcon.messagesSquare, size: 13 * px, color: selected ? c.brand : c.fg2),
                        ),
                      ],
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 1 * px,
                          children: [
                            if (!hasFolder)
                              Text(
                                teamName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(
                                  12.5357,
                                  height: 17.5,
                                  weight: selected ? FontWeight.w600 : FontWeight.w500,
                                  color: c.fg,
                                ),
                              )
                            else
                              LayoutBuilder(
                                builder: (context, constraints) {
                                  // 團隊名與工作資料夾名同行並排：資料夾名採次要灰小字且不換行；寬度不足時為資料夾名設上限，
                                  // 避免擠掉團隊名稱或右側告警膠囊，並確保任意窄寬下都不溢出。
                                  final gap = 6 * px;
                                  final maxW = constraints.maxWidth;
                                  final folderMaxW = maxW.isFinite
                                      ? math.max(0.0, math.min(maxW - gap, math.min(maxW * 0.5, 140.0)))
                                      : 120.0;
                                  return Row(
                                    crossAxisAlignment: CrossAxisAlignment.baseline,
                                    textBaseline: TextBaseline.alphabetic,
                                    spacing: gap,
                                    children: [
                                      Flexible(
                                        child: Text(
                                          teamName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TapText.sans(
                                            12.5357,
                                            height: 17.5,
                                            weight: selected ? FontWeight.w600 : FontWeight.w500,
                                            color: c.fg,
                                          ),
                                        ),
                                      ),
                                      ConstrainedBox(
                                        constraints: BoxConstraints(maxWidth: folderMaxW),
                                        child: Text(
                                          folder,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TapText.sans(10.6786, height: 15.0, color: c.mutedFg),
                                        ),
                                      ),
                                    ],
                                  );
                                },
                              ),
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(
                                10.6786,
                                height: 15.0,
                                color: alerts == 0
                                    ? c.mutedFg
                                    : _framed
                                    ? mix(alertDestructive ? c.destructive : c.warning, 0.75, c.fg)
                                    : c.warning,
                              ),
                            ),
                          ],
                        ),
                      ),
                      // 收起、展開：滑過或收著時才看得到；待處理幾個已寫在第二行，不再放數字。
                      if (_framed)
                        TouchHitPad(
                          minWidth: !_fine ? 36 : 0,
                          minHeight: !_fine ? 36 : 0,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: onToggleFold,
                            child: Padding(
                              padding: EdgeInsets.all(3 * px),
                              child: _foldHint(c, folded: folded, hoverKey: 'team-head:$teamId'),
                            ),
                          ),
                        )
                      else if (alerts > 0)
                        Container(
                          padding: EdgeInsets.symmetric(horizontal: 5 * px, vertical: 1 * px),
                          decoration: BoxDecoration(
                            color: alertDestructive ? c.destructive : c.warning,
                            borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                          ),
                          child: Text(
                            '$alerts',
                            style: TapText.mono(10.0, height: 14.0, weight: FontWeight.w700, color: _white),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          );
    return Padding(
      padding: EdgeInsets.only(bottom: 3 * px),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _hoverHead('team-head:$teamId', NotchAnchor(slot: NotchSlot.row, active: selected, child: header)),
          if (!folded)
            Padding(
              padding: EdgeInsets.only(top: 2 * px),
              child: _branch(
                c,
                left: 16,
                gap: 8,
                plain: 14,
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: buildMemberRows()),
              ),
            ),
        ],
      ),
    );
  }

  /// 側欄團隊成員清單底部的「已休假（N）」可折疊分組列（預設折疊，折疊時有待批准／受阻成員顯示提醒點與數量）。
  Widget _teamVacationGroupRow(
    TapColors c, {
    required String teamId,
    required int count,
    required bool open,
    required int alertCount,
    required bool alertDestructive,
    required VoidCallback onToggle,
  }) {
    final px = _px;
    final alertColor = alertDestructive ? c.destructive : c.warning;
    return KeyedSubtree(
      key: ValueKey('team-vacation-group:$teamId'),
      child: _Pressable(
        label: vacationGroupSemanticsLabel(count, open: open, alertCount: alertCount),
        radius: TapSizes.radiusSm * px,
        hover: _fine,
        onTap: onToggle,
        child: Container(
          constraints: BoxConstraints(minHeight: _fine ? 0 : 28),
          padding: EdgeInsets.fromLTRB((_framed ? 24 : 6) * px, 3 * px, 6 * px, 3 * px),
          child: Row(
            spacing: (_framed ? 8 : 6) * px,
            children: [
              if (_framed)
                SizedBox(
                  width: 20 * px,
                  child: Center(
                    child: _Chevron(open: open, color: c.mutedFg),
                  ),
                )
              else
                _Chevron(open: open, color: c.mutedFg),
              Expanded(
                child: Text(
                  '已休假（$count）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(11.0, height: 15.5, weight: FontWeight.w500, color: c.mutedFg),
                ),
              ),
              if (!open && alertCount > 0) ...[
                Container(
                  width: 6 * px,
                  height: 6 * px,
                  decoration: BoxDecoration(color: alertColor, shape: BoxShape.circle),
                ),
                Text(
                  '$alertCount',
                  style: TapText.mono(10.0, height: 14.0, weight: FontWeight.w600, color: alertColor),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// ≥5 人團隊自動收攏無任務無異常的待命／未啟動成員列（`› 待命与未启动 (K)`）。
  Widget _teamStandbyGroupRow(
    TapColors c, {
    required String teamId,
    required int count,
    required bool open,
    required VoidCallback onToggle,
  }) {
    final px = _px;
    return KeyedSubtree(
      key: ValueKey('team-standby-group:$teamId'),
      child: _Pressable(
        label: '${open ? '收起' : '展开'}待命与未启动成员（$count 位）',
        radius: TapSizes.radiusSm * px,
        hover: _fine,
        onTap: onToggle,
        child: Container(
          constraints: BoxConstraints(minHeight: _fine ? 0 : 28),
          padding: EdgeInsets.fromLTRB((_framed ? 24 : 6) * px, 3 * px, 6 * px, 3 * px),
          child: Row(
            spacing: (_framed ? 8 : 6) * px,
            children: [
              if (_framed)
                SizedBox(
                  width: 20 * px,
                  child: Center(
                    child: _Chevron(open: open, color: c.mutedFg),
                  ),
                )
              else
                _Chevron(open: open, color: c.mutedFg),
              Expanded(
                child: Text(
                  '待命与未启动 ($count)',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(11.1429, height: 15.5, color: c.mutedFg),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 側欄團隊分組共用的單一縮排成員列（操作走右鍵／長按選單，懸停不插入浮動按鈕以避免列表高度跳動）。內容見
  /// [TeamMemberChatRow]：工作中、在等你、有未讀、目前開啟的成員寫兩行，其餘一行。
  Widget _teamMemberRow(
    TapColors c, {
    String? sessionId,
    required String semanticsLabel,
    String? semanticsHint,
    required String agent,
    required Color color,
    required bool dimmed,
    required Color dotColor,
    bool hollowDot = false,
    required String title,
    required bool active,
    bool unread = false,
    MemberLine? line,
    bool twoLines = false,
    String? time,
    int? contextPercent,
    String? trailingLabel,
    bool trailingMono = false,
    required MarkKind mark,
    required VoidCallback onTap,
    Session? prefetchSession,
    ValueChanged<Offset>? onSecondary,
    ValueChanged<BuildContext>? onHold,
  }) {
    final px = _px;
    final card = active && !_framed;
    final row = _Pressable(
      label: semanticsLabel,
      hint: semanticsHint,
      radius: TapSizes.radiusSm * px,
      background: active ? _currentGround(c) : null,
      border: card ? Border.all(color: c.border, width: px) : null,
      shadows: card ? _activeCardShadow(context, px) : null,
      hover: _fine,
      onTap: onTap,
      onPointerDown: prefetchSession == null ? null : () => _prefetchSessionNow(prefetchSession),
      onHoverEnter: _fine && prefetchSession != null ? () => _scheduleSessionHoverPrefetch(prefetchSession) : null,
      onHoverExit: _fine && prefetchSession != null ? () => _cancelPrefetchHover(prefetchSession.id) : null,
      onSecondary: onSecondary,
      onHold: onHold,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: _fine ? 0 : 34),
        child: Stack(
          alignment: Alignment.centerLeft,
          children: [
            if (card) _activeRail(c, px, inset: 6),
            Padding(
              padding: EdgeInsets.fromLTRB(
                card ? 7 * px : 8 * px,
                card ? 2 * px : 3 * px,
                card ? 5 * px : 6 * px,
                card ? 2 * px : 3 * px,
              ),
              child: TeamMemberChatRow(
                agent: agent,
                color: color,
                title: title,
                dotColor: dotColor,
                surface: _groundOf(c, active),
                px: px,
                hollowDot: hollowDot,
                dimmed: dimmed,
                active: active,
                unread: unread,
                line: line,
                twoLines: twoLines,
                time: time,
                contextPercent: contextPercent,
                trailingLabel: trailingLabel,
                trailingMono: trailingMono,
                mark: _framed ? mark : null,
                hold: _rowHold,
              ),
            ),
          ],
        ),
      ),
    );
    final marked = NotchAnchor(slot: NotchSlot.row, active: active, child: row);
    return sessionId == null ? marked : _RowLocator(id: sessionId, registry: _rowContexts, child: marked);
  }

  /// 側欄中的可折疊團隊群組列＋縮排成員原生會話列。
  Widget _teamGroup(TapColors c, TeamSummary team, {int totalTeams = 1}) {
    final teamSpace =
        widget.workspace.spaces
            .where((s) => s.group == team.server && s.teams.any((t) => t.id == team.id))
            .firstOrNull ??
        widget.workspace.spaces.where((s) => s.teams.any((t) => t.id == team.id)).firstOrNull;
    final canWatchdog = teamSpace != null && teamWatchdogSupported(teamSpace.capabilities);
    final canLeaderLeave = teamSpace != null && teamLeaderLeaveSupported(teamSpace.capabilities);
    final canFlowDiagram = teamSpace != null && teamFlowDiagramSupported(teamSpace.capabilities);
    final rawAlerts = team.alertCountFor(watchdogEnabled: canWatchdog, preferFlowPending: canFlowDiagram);
    final alerts = canFlowDiagram ? 0 : rawAlerts;
    final hasActiveMember =
        widget.activeTeamId == null && team.activeMembers.any((m) => m.sessionId == widget.activeId);
    final folded = _isTeamFolded(team.id, totalTeams: totalTeams, alerts: rawAlerts, hasActiveMember: hasActiveMember);
    void toggleFold() =>
        _toggleTeamFold(team.id, totalTeams: totalTeams, alerts: rawAlerts, hasActiveMember: hasActiveMember);
    void openTeamMenu(Offset at) {
      if (_selecting) return;
      setState(() {
        _menuOpen = true;
        _swiped = null;
      });
      showTeamGroupContextMenu(
        context: context,
        at: at,
        area: _menuArea(),
        space: teamSpace,
        team: team,
        sessions: widget.workspace.sessions,
        folded: folded,
        onOpenTeam: widget.onSelectTeam == null ? null : () => widget.onSelectTeam!(team),
        onOpenLeaderSession: (sid) {
          final target = widget.workspace.session(sid);
          if (target == null) return false;
          widget.onSelect(target);
          return true;
        },
        onOpenSession: (sid) {
          final target = widget.workspace.session(sid);
          if (target != null) {
            widget.onSelect(target);
          } else {
            widget.onSelectTeam?.call(team);
          }
        },
        onToggleFold: toggleFold,
        onRename: teamSpace == null ? null : () => setState(() => _renamingTeam = team.id),
        onArchived: () {
          if (_collapsed.remove(_teamFoldKey(team.id))) _saveFolds();
          _teamVacationOpen.remove(team.id);
          _teamStandbyOpen.remove(team.id);
          widget.onTeamArchived?.call(team.id);
        },
        onMissing: widget.onMissing,
        onClosed: () {
          if (mounted) setState(() => _menuOpen = false);
        },
      );
    }

    final folderName = teamSpace == null
        ? null
        : teamFolderDisplayName(
            projectId: team.projectId,
            projects: teamSpace.projects,
            projectsLoaded: teamSpace.projectsLoaded,
          );
    return _teamGroupCard(
      c,
      teamId: team.id,
      teamName: team.name,
      folded: folded,
      onToggleFold: toggleFold,
      folderName: folderName,
      subtitle: canFlowDiagram ? teamNeutralSummaryText(team) : teamSummaryText(team, watchdogEnabled: canWatchdog),
      alerts: alerts,
      alertDestructive: !canFlowDiagram && team.stats.blockedTasks > 0,
      renaming: !_selecting && _renamingTeam == team.id && teamSpace != null,
      onRenameDone: teamSpace == null
          ? null
          : (text) {
              setState(() => _renamingTeam = null);
              final next = text?.trim() ?? '';
              if (next.isNotEmpty && next != team.name) unawaited(_renameTeam(team, teamSpace, next));
            },
      onHeaderTap: () => widget.onSelectTeam?.call(team),
      onSecondary: _selecting ? null : (at) => openTeamMenu(overlayPoint(context, at)),
      onHold: _selecting
          ? null
          : (row) {
              final rect = overlayRect(row);
              openTeamMenu(Offset(rect.left + 24, rect.bottom - 2));
            },
      buildMemberRows: () {
        final split = splitTeamMembersByVacation(team.activeMembers, team, canLeaderLeave: canLeaderLeave);
        final vacationOpen = _teamVacationOpen.contains(team.id);
        final vacationAlerts = vacationGroupAlerts(split.onVacation);
        Widget buildMemberRow(TeamMember member) => Builder(
          key: ValueKey('team-member:${team.id}:${member.sessionId}'),
          builder: (context) {
            final session = widget.workspace.session(member.sessionId);
            final projectRemoving =
                widget.workspace.isProjectRemoving(team.projectId) ||
                (session != null && widget.workspace.isProjectRemoving(session.projectId));
            final projectUnavailable =
                projectRemoving ||
                (teamSpace != null && teamSpace.isProjectUnavailable(team.projectId)) ||
                (session != null && widget.workspace.isSessionProjectUnavailable(session));
            final activeMember = _isShown(member.sessionId, member: true);
            final inVacation = isMemberInVacationGroup(member, team, canLeaderLeave: canLeaderLeave);
            final unread = !activeMember && session != null && isUnread(session);
            final line = memberLine(member, session: session, now: _now);
            final contextPercent = member.isStandby
                ? null
                : contextDetailFor(status: member.cliStatus, sessionContextWindow: member.contextWindow)?.percent;
            final twoLines = memberUsesTwoLines(member, session: session, active: activeMember, unread: unread);
            final time = _memberTime(line);
            final dotColor = member.isBlocked
                ? c.destructive
                : memberWaiting(member, session)
                ? c.warning
                : member.isRunning
                ? c.success
                : member.isDone
                ? c.brand
                : c.mutedFg;
            final trailingLabel =
                member.taskCode ??
                (member.isStandby
                    ? '待启动'
                    : member.isSleeping
                    ? '休眠'
                    : null);
            final rowTitle = !canLeaderLeave
                ? (member.isLeader ? '${member.displayName} · 统筹' : member.displayName)
                : () {
                    final title = leaderSeatDisplayTitle(member, team, canLeaderLeave: true);
                    final badge = leaderSeatBadgeText(member, team);
                    return badge != null ? '$title · $badge' : title;
                  }();
            void openMemberMenu(Offset at) {
              final space = teamSpace;
              if (space == null || _selecting) return;
              setState(() {
                _menuOpen = true;
                _swiped = null;
              });
              showTeamMemberContextMenu(
                context: this.context,
                at: at,
                area: _menuArea(),
                space: space,
                team: team,
                member: member,
                session: session,
                activeId: widget.activeId,
                onOpenSession: (sid) {
                  final target = widget.workspace.session(sid);
                  if (target != null) {
                    widget.onSelect(target);
                  } else {
                    widget.onSelectTeam?.call(team);
                  }
                },
                onOpenLeaderSession: (sid) {
                  final target = widget.workspace.session(sid);
                  if (target == null || !target.running) return false;
                  widget.onSelect(target);
                  return true;
                },
                onSelectSession: widget.onSelect,
                onSelectTeam: () => widget.onSelectTeam?.call(team),
                onManageSession: widget.onManage,
                onToggleRead: (target, markRead) => _call(
                  target,
                  (sp, path) => markRead ? sp.api.post<Object?>('$path/seen') : sp.api.delete<Object?>('$path/seen'),
                ),
                onEndSession: (target) => _call(target, (sp, path) => sp.api.post<Object?>('$path/terminate')),
                onDeleteSession: (target) async {
                  if (!_batchable) {
                    await _ops.remove(target);
                    return;
                  }
                  final result = await _batch(
                    BatchAction.delete,
                    withLineage(widget.workspace.sessions, widget.activeId, [target.id]),
                  );
                  final failed = result.failed.where((failure) => failure.id == target.id).firstOrNull;
                  if (failed != null) throw _Failed(failed.error.isNotEmpty ? failed.error : '删除失败');
                },
                projectRemoving: projectRemoving,
                projectUnavailable: projectUnavailable,
                onMissing: widget.onMissing,
                onClosed: () {
                  if (mounted) setState(() => _menuOpen = false);
                },
              );
            }

            return _teamMemberRow(
              c,
              sessionId: member.sessionId,
              semanticsLabel: '${member.displayName}，${memberStateLabel(member)}',
              semanticsHint: [
                if (twoLines && line != null) line.kind == MemberLineKind.waiting ? '待你处理：${line.text}' : line.text,
                if (unread) '有新回复',
                if (contextPercent != null) '上下文已用 $contextPercent%',
                ?time,
              ].join('，'),
              agent: member.agent,
              color: teamMemberColor(this.context, member, team),
              dimmed: member.needsWake || inVacation,
              dotColor: dotColor,
              mark: member.isBlocked
                  ? MarkKind.blocked
                  : memberWaiting(member, session)
                  ? MarkKind.waiting
                  : member.isRunning
                  ? MarkKind.busy
                  : unread
                  ? MarkKind.unread
                  : MarkKind.none,
              hollowDot: member.isStandby,
              title: rowTitle,
              active: activeMember,
              unread: unread,
              line: line,
              twoLines: twoLines,
              time: time,
              contextPercent: contextPercent,
              trailingLabel: trailingLabel,
              trailingMono: member.taskCode != null,
              prefetchSession: projectRemoving ? null : session,
              onTap: () {
                if (projectRemoving) return;
                if (session != null) {
                  widget.onSelect(session);
                } else {
                  widget.onSelectTeam?.call(team);
                }
              },
              onSecondary: teamSpace == null || _selecting
                  ? null
                  : (at) => openMemberMenu(overlayPoint(this.context, at)),
              onHold: teamSpace == null || _selecting
                  ? null
                  : (row) {
                      final rect = overlayRect(row);
                      openMemberMenu(Offset(rect.left + 24, rect.bottom - 2));
                    },
            );
          },
        );
        // ≥5 人團隊自動將無任務、無異常且非執行中的待命／未啟動成員收攏為「待命与未启动 (K)」。
        final shouldCollapseStandby = split.onDuty.length >= 5;
        final standbyMembers = <TeamMember>[];
        final prominentMembers = <TeamMember>[];
        if (shouldCollapseStandby) {
          for (final member in split.onDuty) {
            final activeMember = widget.activeTeamId == null && widget.activeId == member.sessionId;
            final quiet =
                !member.isLeader &&
                !activeMember &&
                !member.isRunning &&
                !member.isWaitingApproval &&
                !member.isBlocked &&
                (member.taskCode == null || member.taskCode!.isEmpty) &&
                (member.isStandby || member.isSleeping || member.needsWake);
            (quiet ? standbyMembers : prominentMembers).add(member);
          }
        } else {
          prominentMembers.addAll(split.onDuty);
        }
        final standbyOpen = _teamStandbyOpen.contains(team.id);
        return [
          for (final member in leadersFirst(prominentMembers)) buildMemberRow(member),
          if (standbyMembers.isNotEmpty) ...[
            _teamStandbyGroupRow(
              c,
              teamId: team.id,
              count: standbyMembers.length,
              open: standbyOpen,
              onToggle: () => setState(() {
                if (!_teamStandbyOpen.remove(team.id)) _teamStandbyOpen.add(team.id);
              }),
            ),
            if (standbyOpen)
              for (final member in standbyMembers) buildMemberRow(member),
          ],
          if (split.onVacation.isNotEmpty) ...[
            _teamVacationGroupRow(
              c,
              teamId: team.id,
              count: split.onVacation.length,
              open: vacationOpen,
              alertCount: vacationAlerts.total,
              alertDestructive: vacationAlerts.destructive,
              onToggle: () => setState(() {
                if (!_teamVacationOpen.remove(team.id)) _teamVacationOpen.add(team.id);
              }),
            ),
            if (vacationOpen)
              for (final member in split.onVacation) buildMemberRow(member),
          ],
        ];
      },
    );
  }

  /// `/teams` 尚未返回時，降級團隊成員列的右鍵（觸控長按）選單（與完整成員列一致的子集，不混入置顶、重命名等一般會話操作）。
  void _openFallbackMemberMenu(Session session, String memberLabel, Offset at) {
    if (_selecting) return;
    final projectRemoving = widget.workspace.isProjectRemoving(session.projectId);
    final entries = fallbackTeamMemberMenuEntries(
      session: session,
      memberLabel: memberLabel,
      activeId: widget.activeId,
      projectRemoving: projectRemoving,
      onEnterSession: () {
        if (!widget.workspace.isProjectRemoving(session.projectId)) {
          widget.onSelect(session);
        }
      },
      onToggleRead: (markRead) => _call(
        session,
        (space, path) => markRead ? space.api.post<Object?>('$path/seen') : space.api.delete<Object?>('$path/seen'),
      ),
      onManageSession: () {
        final manage = widget.onManage;
        manage == null ? widget.onMissing('管理会话') : manage(session);
      },
      onEndSession: () => _call(session, (space, path) => space.api.post<Object?>('$path/terminate')),
      onDeleteSession: () async {
        if (!_batchable) {
          await _ops.remove(session);
          return;
        }
        final result = await _batch(
          BatchAction.delete,
          withLineage(widget.workspace.sessions, widget.activeId, [session.id]),
        );
        final failed = result.failed.where((failure) => failure.id == session.id).firstOrNull;
        if (failed != null) throw _Failed(failed.error.isNotEmpty ? failed.error : '删除失败');
      },
    );
    if (entries.isEmpty) return;
    setState(() {
      _menuOpen = true;
      _swiped = null;
    });
    showContextMenu(
      context,
      x: at.dx,
      y: at.dy,
      area: _menuArea(),
      items: entries,
      onClose: () {
        if (mounted) setState(() => _menuOpen = false);
      },
    );
  }

  /// 成員列第一行右邊的相對時間；沒有時間時不寫。
  String? _memberTime(MemberLine? line) {
    final at = line?.at;
    return at == null || at <= 0 ? null : relativeTime(at, _now);
  }

  static bool _isFallbackLeader(Session session) => session.teamRole == 'leader' || session.teamRole == 'acting_leader';

  /// 簡易團隊列的成員：統籌排在最前，其餘照原本的先後。
  static List<Session> _fallbackMembers(FallbackTeamGroup group) => [
    ...group.sessions.where(_isFallbackLeader),
    ...group.sessions.where((session) => !_isFallbackLeader(session)),
  ];

  /// `/teams` 尚未返回或讀取失敗時的簡易團隊群組列＋縮排成員會話列；`/teams` 到達後以相同 key 原地切換為 [_teamGroup]。
  Widget _fallbackTeamGroup(TapColors c, FallbackTeamGroup group, {int totalTeams = 1}) {
    final primary = group.primarySession;
    final hasActiveMember = widget.activeTeamId == null && group.sessions.any((s) => s.id == widget.activeId);
    final folded = _isTeamFolded(
      group.teamId,
      totalTeams: totalTeams,
      alerts: group.waitingCount,
      hasActiveMember: hasActiveMember,
    );
    void toggleFold() => _toggleTeamFold(
      group.teamId,
      totalTeams: totalTeams,
      alerts: group.waitingCount,
      hasActiveMember: hasActiveMember,
    );
    final primaryRemoving = widget.workspace.isProjectRemoving(primary.projectId);
    void openFallbackMenu(Offset at) {
      if (_selecting) return;
      final entries = fallbackTeamGroupMenuEntries(
        folded: folded,
        projectRemoving: primaryRemoving,
        onOpenTeam: () {
          if (!widget.workspace.isProjectRemoving(primary.projectId)) {
            widget.onSelect(primary);
          }
        },
        onToggleFold: toggleFold,
      );
      if (entries.isEmpty) return;
      setState(() {
        _menuOpen = true;
        _swiped = null;
      });
      showContextMenu(
        context,
        x: at.dx,
        y: at.dy,
        area: _menuArea(),
        items: entries,
        onClose: () {
          if (mounted) setState(() => _menuOpen = false);
        },
      );
    }

    final groupSpace = widget.workspace.spaces.where((s) => s.group == group.server).firstOrNull;
    final folderName = groupSpace == null
        ? null
        : teamFolderDisplayName(
            projectId: group.projectId,
            projects: groupSpace.projects,
            projectsLoaded: groupSpace.projectsLoaded,
          );
    return _teamGroupCard(
      c,
      teamId: group.teamId,
      teamName: group.teamName,
      folded: folded,
      onToggleFold: toggleFold,
      folderName: folderName,
      subtitle: group.summaryText,
      alerts: group.waitingCount,
      onHeaderTap: () {
        if (!primaryRemoving) {
          widget.onSelect(primary);
        }
      },
      onSecondary: _selecting ? null : (at) => openFallbackMenu(overlayPoint(context, at)),
      onHold: _selecting
          ? null
          : (row) {
              final rect = overlayRect(row);
              openFallbackMenu(Offset(rect.left + 24, rect.bottom - 2));
            },
      buildMemberRows: () => [
        for (final session in _fallbackMembers(group))
          () {
            final projectRemoving = widget.workspace.isProjectRemoving(session.projectId);
            final activeMember = _isShown(session.id, member: true);
            final isWaiting = session.running && (session.approval != null || session.cli?.state == 'waiting');
            final dotColor = isWaiting
                ? c.warning
                : session.running
                ? c.success
                : c.mutedFg;
            final rawName = (session.memberName ?? '').trim();
            final memberLabel = rawName.isNotEmpty ? rawName : displayTitle(session);
            final stateText = isWaiting
                ? '等你回应'
                : session.running
                ? '运行中'
                : '已结束';
            return _teamMemberRow(
              c,
              sessionId: session.id,
              semanticsLabel: '$memberLabel，$stateText',
              agent: session.agent,
              // 名冊還沒到，這裡是照名稱排的：不照這個先後取號，免得名冊一到成員就換顏色。
              color: _isFallbackLeader(session) ? c.brand : c.mutedFg,
              dimmed: !session.running,
              dotColor: dotColor,
              mark: isWaiting ? MarkKind.waiting : markOf(session, _now, unread: false),
              title: memberLabel,
              active: activeMember,
              time: relativeTime(lastActive(session), _now),
              trailingLabel: !session.running ? '已结束' : null,
              prefetchSession: projectRemoving ? null : session,
              onTap: () {
                if (projectRemoving) return;
                widget.onSelect(session);
              },
              onSecondary: _selecting
                  ? null
                  : (at) => _openFallbackMemberMenu(session, memberLabel, overlayPoint(context, at)),
              onHold: _selecting
                  ? null
                  : (row) {
                      final rect = overlayRect(row);
                      _openFallbackMemberMenu(session, memberLabel, Offset(rect.left + 24, rect.bottom - 2));
                    },
            );
          }(),
      ],
    );
  }

  /// 段落的標題（`.nav-label`）：置頂區（前面轉 45 度的圖釘）、等你回应（琥珀色，後面寫有幾個）。至少 --nav-label 高
  /// （觸控 30、滑鼠 26，乘 --u），上 8（滑鼠 6）、左右 8、下 2，字在剩下的高度裡上下置中。
  Widget _label(TapColors c, String text, {TapIcon? icon, int? count, Color? color}) => ThemePart(
    part: 'nav-label',
    // 主題的掛勾樣式（`[data-part="nav-label"]`）：字（字色、字體、字重、字距、大小寫）；圖釘跟著字色（currentColor）。
    builder: (context, part) {
      final base = TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: color ?? c.mutedFg);
      final style = PartText.style(part, base);
      return Container(
        constraints: BoxConstraints(minHeight: (_fine ? 26 : 30) * 13 / 14),
        padding: EdgeInsets.fromLTRB(8 * _px, (_fine ? 6 : 8) * _px, 8 * _px, 2 * _px),
        alignment: Alignment.centerLeft,
        child: Row(
          spacing: 6 * _px,
          children: [
            if (icon != null && !_framed)
              icon == TapIcon.pin
                  ? Transform.rotate(
                      angle: math.pi / 4,
                      child: TapIconView(
                        icon,
                        size: 12 * _px,
                        color: part.textColor(inherited: c.mutedFg) ?? c.mutedFg,
                        stroke: 2,
                      ),
                    )
                  : TapIconView(
                      icon,
                      size: 12 * _px,
                      color: part.textColor(inherited: c.mutedFg) ?? c.mutedFg,
                      stroke: 2,
                    ),
            Text(PartText.text(part, text), style: style),
            if (count != null)
              Opacity(
                opacity: 0.8,
                child: Text('$count', style: style.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
              ),
          ],
        ),
      );
    },
  );

  /// 網頁端的固定 CSS 像素：電腦上乘 desktopPx（放大 14/13 之後剛好是那個數）。
  double get _px => _fine ? desktopPx : 1;

  /// 正在看的那一列由外框的線圍出來、跟頁面連成一塊（ui/notch_frame.dart）：列自己不畫底、框與左側的短條。手機與主題自己畫
  /// 會話欄時是 false，照浮卡的樣子。
  bool get _framed => NotchScope.of(context) != null;

  /// 一列上下的留白（標題那一行的上緣離列的上緣）。
  double get _rowPad => _framed
      ? 5 * desktopPx
      : _fine
      ? 3 * desktopPx
      : 4.0;

  /// 正在看的那一列的底色：浮卡，或透出外框畫的頁面（給一個透明色，滑過時不再加底）。
  Color _currentGround(TapColors c) => _framed ? const Color(0x00000000) : c.panelBg;

  /// 列上的小圖（狀態點外圈、浮出的小鍵）要蓋住底下的字，照這一列後面真正的底色。
  Color _groundOf(TapColors c, bool current) => current ? (NotchScope.of(context)?.page ?? c.panelBg) : c.sidebarBg;

  /// 活躍選中列在淺色主題下的輕微浮起陰影（深色主題靠 `c.panelBg` 與 `1px c.border` 呈現海拔，不額外疊影）。
  List<BoxShadow>? _activeCardShadow(BuildContext context, double unit) => TapTheme.of(context).dark
      ? null
      : [BoxShadow(color: const Color(0x0d141413), offset: Offset(0, unit), blurRadius: 2 * unit)];

  /// 活躍選中列左側的 `3 * px` 陶土橘圓角指示條（以 `Stack` 繪製，避開 Flutter 單邊粗框與圓角衝突）。
  Widget _activeRail(TapColors c, double unit, {double inset = 5}) => Positioned(
    left: unit,
    top: inset * unit,
    bottom: inset * unit,
    width: 3 * unit,
    child: IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(color: c.brand, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      ),
    ),
  );

  /// 資料夾、伺服器那一列（`.nav-folder-head`）：左邊是收起展開的整塊，中間可選行內操作（[inlineAction]，如已斷開伺服器的「连接」），
  /// 右邊幾顆小按鈕（滑鼠操作時滑過那一列才出現，位置照留著）。觸控 36 高、滑鼠 28；選擇時（[selecting]）沒有小按鈕。
  Widget _headRow({
    required String hoverKey,
    required Widget toggle,
    Widget? inlineAction,
    List<Widget> buttons = const [],
    bool selecting = false,
    ValueChanged<Offset>? onSecondary,
  }) => MouseRegion(
    onEnter: (_) => setState(() => _hoverFolder = hoverKey),
    onExit: (_) {
      if (_hoverFolder == hoverKey) setState(() => _hoverFolder = null);
    },
    child: GestureDetector(
      // 右鍵（滑鼠）：在指標旁邊打開跟「⋯」同一個選單。
      onSecondaryTapUp: onSecondary == null ? null : (details) => onSecondary(details.globalPosition),
      child: SizedBox(
        // 至少 calc(32 * var(--u))（滑鼠 28）；觸控時右邊的小按鈕 36 見方，撐到 36。
        height: selecting
            ? (_fine ? 30 : 32) * 13 / 14
            : buttons.isEmpty && inlineAction == null
            ? (_fine ? 28 : 32) * 13 / 14
            : (_fine ? 28 * desktopPx : 36),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 2 * _px),
          child: Row(
            spacing: selecting ? 0 : 2 * _px,
            children: [
              Expanded(child: toggle),
              if (_fine && inlineAction != null && buttons.isNotEmpty)
                Stack(
                  alignment: Alignment.centerRight,
                  children: [
                    IgnorePointer(
                      ignoring: _hoverFolder == hoverKey,
                      child: Opacity(opacity: _hoverFolder == hoverKey ? 0 : 1, child: inlineAction),
                    ),
                    Row(
                      spacing: 2 * _px,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final button in buttons) _RevealOnFocus(shown: _hoverFolder == hoverKey, child: button),
                      ],
                    ),
                  ],
                )
              else ...[
                ?inlineAction,
                if (buttons.isNotEmpty)
                  Row(
                    spacing: 2 * _px,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 滑鼠滑過那一列才看得到；用鍵盤移到某一顆時那一顆也看得到（`.nav-folder-head .icon-button:focus-visible`）。
                      for (final button in buttons)
                        _RevealOnFocus(shown: !_fine || _hoverFolder == hoverKey, child: button),
                    ],
                  ),
              ],
            ],
          ),
        ),
      ),
    ),
  );

  /// 資料夾標題的數字（`.folder-count`）：正在跑的，採中性底與次要字色，把暖橘留給待處理與活躍選中條。
  Widget _count(TapColors c, int count) => ThemePart(
    // 主題的掛勾樣式（`[data-part="badge"]`）：底、框、圓角與字。
    part: 'badge',
    effects: false,
    builder: (context, part) {
      final core = BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusPill));
      return Container(
        constraints: BoxConstraints(minWidth: 18 * _px),
        height: 18 * _px,
        padding: EdgeInsets.symmetric(horizontal: 6 * _px),
        alignment: Alignment.center,
        decoration: part.isEmpty
            ? core
            : PartSurface(
                part,
                color: c.muted,
                radius: core.borderRadius as BorderRadius,
                current: c.mutedFg,
                scale: _px,
              ).decoration(context),
        child: Text(
          PartText.text(part, '$count'),
          style: PartText.style(
            part,
            TapText.sans(
              10.2143,
              height: 18 * _px,
              weight: FontWeight.w600,
              color: c.mutedFg,
            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ),
      );
    },
  );

  /// 收起時裡面有等你或新回复的：亮一個點（`.nav-unread`）。
  Widget _dot(TapColors c, String label) => Semantics(
    label: label,
    child: Container(
      width: 7,
      height: 7,
      decoration: BoxDecoration(color: c.brandFill, shape: BoxShape.circle),
    ),
  );

  void _fold(String key) {
    setState(() => _collapsed.contains(key) ? _collapsed.remove(key) : _collapsed.add(key));
    _saveFolds();
  }

  /// 一個資料夾（項目）：標題收起、展開，「⋯」是項目的操作，「＋」在這個項目開新會話。選擇時資料夾圖示換成勾選框（整個
  /// 資料夾選或不選），箭頭照樣收起、展開。`top` 是上面留的空（其他伺服器那一組裡的第一個是 2）。
  Widget _folder(TapColors c, NavGroup group, {double top = 4, bool forceOpen = false}) {
    if (_selecting && group.sessions.isEmpty) return const SizedBox.shrink();
    final folded = !forceOpen && _collapsed.contains(group.key);
    final open = forceOpen || _isEndedOpen(group);
    final live = group.sessions.where((session) => session.running).length;
    final folderWaiting = group.sessions.where(needsYou).length;
    final folderUnread = group.sessions.any((session) => session.id != widget.activeId && isUnread(session));
    final containsActive = widget.activeId != null && group.sessions.any((s) => s.id == widget.activeId);
    final name = group.project?.name ?? '已删除的项目';
    final nameStyle = TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg);
    final Widget head;
    if (_selecting) {
      final state = checkOf(_selected, [for (final session in group.sessions) session.id]);
      head = _headRow(
        hoverKey: group.key,
        selecting: true,
        toggle: Row(
          children: [
            // 箭頭的位置不變（對齊下面的樹線），勾選框與各列的勾選框同一個中心、名稱與各列標題對齊同一欄。
            _Pressable(
              label: '${folded ? '展开' : '收起'} $name',
              radius: TapSizes.radiusSm * 7 / 8 * _px,
              hover: _fine,
              onTap: () => _fold(group.key),
              child: Container(
                width: 22 * _px,
                height: 30 * 13 / 14,
                padding: EdgeInsets.only(left: 4 * _px),
                alignment: Alignment.centerLeft,
                child: _Chevron(open: !folded, color: c.mutedFg),
              ),
            ),
            Expanded(
              child: _Pressable(
                label: '选择 $name 里的全部会话',
                checked: state,
                radius: TapSizes.radiusSm * 7 / 8 * _px,
                hover: _fine,
                onTap: () => _selectGroup(group.sessions),
                child: Container(
                  height: 30 * 13 / 14,
                  padding: EdgeInsets.fromLTRB(_fine ? (11 - 7.5) * desktopPx : 11 - 7.5 * 13 / 14, 0, 6 * _px, 0),
                  child: Row(
                    spacing: _fine ? (19 - 7.5) * desktopPx : 19 - 7.5 * 13 / 14,
                    children: [
                      SelectBox(state),
                      Flexible(
                        child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: nameStyle),
                      ),
                      if (live > 0) _count(c, live),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    } else if (group.project case final project? when _renamingProject == project.id) {
      // 改名：箭頭與資料夾圖示照原位置，名稱換成輸入框；Enter 或離開輸入框就存，Esc 不改；清空了也不改。
      head = SizedBox(
        height: 26 * 13 / 14 + 8 * _px,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 2 * _px),
          child: Row(
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(4 * _px, 0, 6 * _px, 0),
                child: Row(
                  spacing: 6 * _px,
                  children: [
                    _Chevron(open: !folded, color: c.mutedFg),
                    TapIconView(TapIcon.folder, size: 15 * _px, color: c.fg2),
                  ],
                ),
              ),
              SizedBox(width: 2 * _px),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(right: 4 * _px),
                  child: _RenameField(
                    label: '项目名称',
                    initial: project.name,
                    onDone: (text) {
                      setState(() => _renamingProject = null);
                      final next = text?.trim() ?? '';
                      if (next.isNotEmpty && next != project.name) unawaited(_renameProject(project, next));
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    } else {
      final project = group.project;
      final removing = project != null && widget.workspace.isProjectRemoving(project.id);
      final entries = _folderEntries(group);
      final projectServer = project?.server ?? '';
      final projectShare = project != null && projectServer.isEmpty && !_localShareIndex.isEmpty
          ? _localShareIndex.matchPath(project.path)
          : null;
      final projectReplica = project != null ? _poolReplicaIndexes[projectServer]?.matchPath(project.path) : null;
      final isSharedFolder = projectShare != null || projectReplica != null;
      final PoolSidebarBadge? folderPoolBadge = () {
        if (projectShare != null) {
          final own = poolShareSidebarBadge(projectShare);
          if (own != null) return own;
          if (folded) {
            final remoteReplicas = _remoteReplicasByShareId[projectShare.id] ?? const <PoolReplica>[];
            return poolPickHighestBadge([
              for (final r in remoteReplicas) poolReplicaSidebarBadge(r, localOwner: true, localShare: projectShare),
            ]);
          }
          return null;
        }
        if (projectReplica != null) {
          return poolReplicaSidebarBadge(projectReplica, localOwner: false);
        }
        return null;
      }();
      final String? folderPoolTip = () {
        if (projectShare != null) {
          final parts = <String>[
            projectShare.peers.isEmpty ? '本机共享文件夹' : '已共享给 ${projectShare.peers.length} 台远程内核',
            if (projectShare.branch != null && projectShare.branch!.isNotEmpty) '分支 ${projectShare.branch}',
            if (folderPoolBadge != null) folderPoolBadge.semantics,
          ];
          return parts.join(' · ');
        }
        if (projectReplica != null) {
          final src = projectReplica.serverName.isNotEmpty ? '「${projectReplica.serverName}」' : '其他执行内核';
          final br = projectReplica.branch ?? projectReplica.sourceBranch;
          final parts = <String>[
            '来自$src的共享文件夹',
            if (br != null && br.isNotEmpty) '分支 $br',
            if (folderPoolBadge != null) folderPoolBadge.semantics,
          ];
          return parts.join(' · ');
        }
        return null;
      }();
      final folderSemantics = removing
          ? '$name，正在移除'
          : folderPoolTip != null
          ? '$name，$folderPoolTip'
          : name;
      final folderIcon = TapIconView(
        isSharedFolder ? TapIcon.folderTree : TapIcon.folder,
        size: 15,
        color: removing ? c.mutedFg : c.fg2,
      );
      final Widget? folderPoolTrailing = removing
          ? null
          : folderPoolBadge != null
          ? _poolBadgePill(c, folderPoolBadge)
          : (projectShare != null && projectShare.peers.isNotEmpty)
          ? Semantics(
              label: '已授权 ${projectShare.peers.length} 台远程内核',
              excludeSemantics: true,
              child: Container(
                height: 16 * _px,
                padding: EdgeInsets.symmetric(horizontal: 5 * _px),
                alignment: Alignment.center,
                decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 2.5 * _px,
                  children: [
                    TapIconView(TapIcon.server, size: 9.5 * _px, color: c.mutedFg),
                    Text(
                      '${projectShare.peers.length}',
                      style: TapText.sans(
                        10 * _px,
                        height: 14 * _px,
                        weight: FontWeight.w500,
                        color: c.mutedFg,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  ],
                ),
              ),
            )
          : null;
      head = _headRow(
        hoverKey: group.key,
        onSecondary: entries.isEmpty ? null : (at) => _openFolderMenu(group, overlayPoint(context, at)),
        // 電腦版將共享狀態膠囊放在右側 inlineAction，與懸停「⋯」「+」共用寬度，避免巢狀資料夾名稱被擠壓截斷。
        inlineAction: _fine ? folderPoolTrailing : null,
        toggle: _Pressable(
          label: folderSemantics,
          radius: TapSizes.radiusSm * 7 / 8,
          onTap: () => _fold(group.key),
          hover: _fine,
          child: Stack(
            children: [
              if (folded && containsActive && !_framed)
                Positioned(
                  left: 0,
                  top: 4 * _px,
                  bottom: 4 * _px,
                  width: 2 * _px,
                  child: DecoratedBox(
                    decoration: BoxDecoration(color: c.brand, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
                  ),
                ),
              Container(
                height: _fine ? 26 * desktopPx : 27.8,
                padding: EdgeInsets.fromLTRB(_framed ? 6 * _px : 4, 0, 6, 0),
                child: Row(
                  spacing: 6,
                  children: [
                    if (!_framed) ...[
                      _Chevron(open: !folded, color: c.mutedFg),
                      if (folderPoolTip != null) TitleTip(message: folderPoolTip, child: folderIcon) else folderIcon,
                    ],
                    Flexible(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: _framed
                            ? _groupLabel(c).copyWith(color: folded && containsActive ? c.fg : null)
                            : removing
                            ? nameStyle.copyWith(color: c.mutedFg)
                            : nameStyle,
                      ),
                    ),
                    if (_framed) ...[
                      // 只有共享的資料夾留著圖示：它跟別的不一樣；一般的項目只寫名稱。
                      if (folderPoolTip != null)
                        TitleTip(
                          message: folderPoolTip,
                          child: TapIconView(TapIcon.folderTree, size: 12 * _px, color: c.mutedFg),
                        ),
                      _foldHint(c, folded: folded, hoverKey: group.key),
                    ],
                    if (removing)
                      Text('正在移除…', maxLines: 1, style: TapText.sans(10.6786, height: 15.0, color: c.mutedFg))
                    else ...[
                      if (!_fine && folderPoolTrailing != null) folderPoolTrailing,
                      if (live > 0 && !_framed)
                        _count(c, live)
                      else if (live > 0 && folded)
                        Text(
                          '$live',
                          style: _groupLabel(c).copyWith(
                            fontWeight: tapWeight(FontWeight.w400),
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      if (folded && folderWaiting > 0)
                        Semantics(
                          label: '$folderWaiting 个待处理',
                          excludeSemantics: true,
                          child: Container(
                            constraints: BoxConstraints(minWidth: 16 * _px),
                            height: 16 * _px,
                            padding: EdgeInsets.symmetric(horizontal: 4 * _px),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: c.warning,
                              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                            ),
                            child: Text(
                              '$folderWaiting',
                              style: TapText.sans(
                                10 * _px,
                                height: 14 * _px,
                                weight: FontWeight.w600,
                                color: const Color(0xFF231000),
                              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                            ),
                          ),
                        ),
                      if (folded && folderUnread) _dot(c, '有新回复'),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
        buttons: [
          if (!removing && entries.isNotEmpty)
            Builder(
              builder: (anchor) => _IconButton(
                icon: TapIcon.ellipsis,
                label: '$name 的更多操作',
                size: _fine ? 26 * desktopPx : 36,
                glyph: 15,
                radius: TapSizes.radiusXs * 6 / 5,
                onTap: () {
                  // 從按鈕的右下角往下拉。
                  final rect = overlayRect(anchor);
                  _openFolderMenu(group, Offset(rect.right, rect.bottom + 4 * _px));
                },
              ),
            ),
          // 電腦版在這一列（手機版放在「⋯」選單裡）。
          if (!removing && !widget.mobile && group.project != null && _history)
            _IconButton(
              icon: TapIcon.history,
              label: '$name 的历史对话',
              size: _fine ? 26 * desktopPx : 36,
              glyph: 14,
              radius: TapSizes.radiusXs * 6 / 5,
              onTap: () => _openHistory(group.project),
            ),
          if (!removing && group.project != null)
            _IconButton(
              icon: TapIcon.plus,
              label: '在 $name 中新建会话',
              size: _fine ? 26 * desktopPx : 36,
              glyph: 14,
              radius: TapSizes.radiusXs * 6 / 5,
              onTap: () => widget.onNew(group.project),
            ),
        ],
      );
    }
    final layout = _layoutOf(group);
    return Padding(
      // 用外框時沒有階層線與圖示，靠組與組之間的留白分開。
      padding: EdgeInsets.only(top: (_framed ? top + 6 : top) * _px),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          head,
          if (!folded && group.sessions.isNotEmpty)
            _branch(
              c,
              left: 12,
              gap: 4,
              plain: 0,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ..._sessionRows(c, layout.live, nested: layout.nested),
                  if (layout.ended.isNotEmpty)
                    _endedRow(
                      c,
                      group.key,
                      name: name,
                      ended: layout.ended,
                      open: open,
                      isOrphan: group.project == null,
                    ),
                  if (open) ..._sessionRows(c, layout.ended),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// 資料夾裡的一串會話（Sidebar.tsx 的 sessionRows）：同一組方案收成一項（清單裡用組裡的第一個會話代表它）；派出去的
  /// 會話（[nested]）接在派它的會話正下方，樹線從派它的那一列的圖示下面往下拉。
  List<Widget> _sessionRows(TapColors c, List<Session> list, {Set<String> nested = const {}}) {
    final bundles = <String, NavPlans>{};
    final items = <Session>[];
    for (final entry in bundlePlans(list)) {
      switch (entry) {
        case NavSession(:final session):
          items.add(session);
        case NavPlans(:final lead, :final sessions):
          final first = lead ?? sessions.first;
          bundles[first.id] = entry;
          items.add(first);
      }
    }
    final parents = nested.isEmpty ? const <String>{} : treeParents(items, nested);
    return [
      for (final session in items)
        if (bundles[session.id] case final bundle?)
          _planBundle(c, bundle)
        else
          _row(c, session, nested: nested.contains(session.id), parent: parents.contains(session.id)),
    ];
  }

  /// 同一組方案（Sidebar.tsx 的 planBundle、plans.ts 的 bundlePlans）：資料夾裡收成一項，組名（方案 A 的對話主題）那一列
  /// 可以收起、打開比較；下面一列一個方案。收起時裡面有等你或新回复的亮一個點，正在看的在裡面時那一列淡淡標出來。有統籌
  /// 會話時，組名那一列就是它：點標題打開統籌（右鍵是它的選單），箭頭收起、展開這一組；第二行寫統籌在做什麼。選擇時那一列
  /// 是勾選框（整組選或不選）。
  Widget _planBundle(TapColors c, NavPlans bundle) {
    final plans = bundle.sessions;
    final lead = bundle.lead;
    final key = 'compare:${bundle.id}';
    final folded = _collapsed.contains(key);
    final members = [?lead, ...plans];
    final title = groupTitle(plans, lead);
    final calling = members.any((session) => needsYou(session) || (session.id != widget.activeId && isUnread(session)));
    final leading = lead != null && lead.id == widget.activeId;
    final here = members.any((session) => session.id == widget.activeId);
    // 一列的高度（`--nav-row`）：觸控 36、滑鼠 30（乘 --u）。
    final rowHeight = _fine ? 30 * 13 / 14 : 33.43;
    final titleStyle = TapText.sans(12.5357, height: 16.9232, weight: FontWeight.w500, color: c.fg);
    final small = TapText.sans(10.6786, height: 16.0179, color: c.mutedFg);
    void fold() => _fold(key);
    final Widget head;
    if (_selecting) {
      // 勾選框跟各列的勾選框同一個中心（離列的左緣 18），組名跟各列的標題對齊。
      final state = checkOf(_selected, [for (final session in members) session.id]);
      final unit = 7.5 * 13 / 14;
      head = _Pressable(
        label: '选择「$title」的 ${plans.length} 个方案${lead != null ? '与统筹' : ''}',
        checked: state,
        radius: TapSizes.radiusSm * _px,
        hover: _fine,
        onTap: () => _selectGroup(members),
        child: Container(
          constraints: BoxConstraints(minHeight: rowHeight),
          padding: EdgeInsets.fromLTRB(18 * _px - unit, 0, 6 * _px, 0),
          child: Row(
            spacing: 19 * _px - unit,
            children: [
              SelectBox(state),
              Expanded(
                child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: titleStyle),
              ),
            ],
          ),
        ),
      );
    } else {
      final count = '${plans.length} 个方案';
      final activeHead = _browsing == null && (leading || (folded && here));
      final card = activeHead && !_framed;
      head = Row(
        spacing: 2 * _px,
        children: [
          // 箭頭單獨一顆（收起、展開），在各列圖示那一欄（中心離列的左緣 18），下面接著方案的樹線。
          Padding(
            padding: EdgeInsets.only(left: (_framed ? 3 : 8) * _px),
            child: _Pressable(
              label: '${folded ? '展开' : '收起'}「$title」的方案',
              radius: TapSizes.radiusSm * _px,
              hover: _fine,
              onTap: fold,
              child: SizedBox(
                width: 20 * _px,
                height: rowHeight,
                child: Center(
                  child: _Chevron(open: !folded, color: c.mutedFg),
                ),
              ),
            ),
          ),
          Expanded(
            child: NotchAnchor(
              slot: NotchSlot.row,
              active: activeHead,
              child: _Pressable(
                label: lead != null ? '打开统筹「$title」的会话（同时做的 ${plans.length} 个方案）' : '$title（同时做的 ${plans.length} 个方案）',
                radius: TapSizes.radiusSm * _px,
                hover: _fine,
                background: activeHead ? _currentGround(c) : null,
                border: card ? Border.all(color: c.border, width: _px) : null,
                shadows: card ? _activeCardShadow(context, _px) : null,
                onTap: lead != null ? () => widget.onSelect(lead) : fold,
                onSecondary: lead == null ? null : (at) => _openMenu(lead, 'plans', overlayPoint(context, at)),
                onHold: lead == null
                    ? null
                    : (row) {
                        final rect = overlayRect(row);
                        _openMenu(lead, 'plans', Offset(rect.left + 24, rect.bottom - 2));
                      },
                child: Stack(
                  children: [
                    if (card) _activeRail(c, _px, inset: 5),
                    ConstrainedBox(
                      constraints: BoxConstraints(minHeight: card ? rowHeight - 2 * _px : rowHeight),
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          (_framed ? 1 : (card ? 8 : 9)) * _px,
                          0,
                          card ? 5 * _px : 6 * _px,
                          0,
                        ),
                        child: Row(
                          spacing: (_framed ? 10 : 6) * _px,
                          children: [
                            TapIconView(TapIcon.columns3, size: 14 * _px, color: _framed ? c.fg2 : c.brand),
                            Expanded(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Row(
                                    spacing: 6 * _px,
                                    children: [
                                      Expanded(
                                        child: Text(
                                          title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: titleStyle,
                                        ),
                                      ),
                                      Text(
                                        count,
                                        style: small.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                                      ),
                                      if (folded && calling) _dot(c, '有方案需要你看'),
                                    ],
                                  ),
                                  if (lead != null) _leadLine(c, lead, small),
                                ],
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
          _IconButton(
            icon: TapIcon.gitCompareArrows,
            label: '比较「$title」的 ${plans.length} 个方案',
            size: _fine ? 26 * desktopPx : 36,
            glyph: 14,
            radius: TapSizes.radiusXs * 6 / 5,
            onTap: () => widget.onCompare?.call(members.first, bundle.id),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        head,
        // 方案一列一個：往右縮一層，樹線在組名那一列的箭頭下面（`.nav-plan-list`）。
        if (!folded)
          Padding(
            padding: EdgeInsets.only(bottom: 2 * _px),
            child: _branch(
              c,
              left: 18,
              gap: 4,
              plain: 14,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [for (final session in plans) _row(c, session, bundled: true)],
              ),
            ),
          ),
      ],
    );
  }

  /// 組名那一列的第二行（`.plans-lead`）：統籌的 CLI 圖示與狀態點，「统筹」（已結束、還在等各方案做完時寫出來），在工作時
  /// 接著寫它在做什麼。
  Widget _leadLine(TapColors c, Session lead, TextStyle small) {
    final running = lead.running;
    final brief = lead.compare?.brief;
    final waitingPlans = brief != null && brief.isNotEmpty;
    final status = running && !waitingPlans
        ? rowStatus(lead, _now, lead.id != widget.activeId && isUnread(lead))
        : null;
    return Row(
      spacing: 5 * _px,
      children: [
        AgentIcon(lead.agent, size: 12 * _px),
        StateGlyph(GlyphState.values.byName(sessionState(lead, _now).name), busy: isSessionBusy(lead, _now)),
        Text(
          '统筹${!running
              ? ' · 已结束'
              : waitingPlans
              ? ' · 等各方案做完'
              : ''}',
          maxLines: 1,
          style: small,
        ),
        if (status != null)
          Flexible(
            child: Text(
              status.text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: small.copyWith(
                fontWeight: status.tone == RowTone.done ? FontWeight.w500 : FontWeight.w400,
                color: _toneColor(c, status.tone),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
      ],
    );
  }

  /// 第二行的顏色（`.nav-status.is-*`）：工作中、完成是品牌色，等你是琥珀，其餘淡。
  /// 用外框時記號那一欄已經說了在忙、有新回复，字只留灰階，琥珀留給等你的。
  Color _toneColor(TapColors c, RowTone tone) => switch (tone) {
    RowTone.busy when _framed => c.mutedFg,
    RowTone.done when _framed => c.fg2,
    RowTone.busy || RowTone.done => c.brand,
    RowTone.attention => mix(c.warning, 0.75, c.fg),
    RowTone.idle => c.mutedFg,
  };

  /// 清單最下面的「接着之前的对话」（`.nav-section.is-recent`）：上面一條線，標題點了展開或收起（預設收著，這台記著），
  /// 下面一列一段 CLI 裡最近、還沒在 Tap-Code 開著的對話，點了接著做。
  Widget _recentSection(TapColors c, List<HistoryItem> recent) {
    final open = _recentShown;
    // `.nav-label`：至少 --nav-label 高，上 8（滑鼠 6）、下 2；裡面的按鈕上下各往外推 4、左右 6（觸控時至少 36 高）。
    final top = (_fine ? 6 : 8) * _px;
    final button = _fine ? 26 * 13 / 14 : 36.0;
    final height = math.max((_fine ? 26 : 30) * 13 / 14, top + button - 8 * _px + 2 * _px);
    return Container(
      margin: EdgeInsets.only(top: 14 * _px),
      padding: EdgeInsets.only(top: 6 * _px),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: c.border, width: _px),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: height,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned(
                  left: 2 * _px,
                  top: top - 4 * _px,
                  height: button,
                  child: _RecentToggle(
                    open: open,
                    count: recent.length,
                    onTap: () => setState(() {
                      final prefs = widget.prefs;
                      if (prefs != null) {
                        prefs.recentOpen = !open;
                      } else {
                        _recentOpen = !open;
                      }
                    }),
                  ),
                ),
              ],
            ),
          ),
          if (open)
            for (final item in recent) _recentRow(c, item),
        ],
      ),
    );
  }

  /// 「接着之前的对话」的一列（`.nav-row.is-recent`）：CLI 圖示、標題（淡一點）與時間，第二行是哪個項目（不是項目時寫目錄的
  /// 最後一段）；正在恢復時寫「正在恢复…」，其他列按不下。
  Widget _recentRow(TapColors c, HistoryItem item) {
    final sessions = widget.workspace.sessions;
    final projects = widget.workspace.projects;
    final project = projects.where((entry) => entry.id == item.projectId || entry.path == item.cwd).firstOrNull;
    // 隱藏的會話還留著紀錄：用你認得的名稱（自訂名稱或對話主題），不是 CLI 的標題。
    final record = item.tapSessionId == null
        ? null
        : sessions.where((session) => session.id == item.tapSessionId).firstOrNull;
    final known = record == null ? null : displayTitle(record);
    final title = known != null && known.isNotEmpty && known != '未命名对话' ? known : item.title ?? item.prompt ?? '未命名对话';
    final key = '${item.agent}:${item.agentSessionId}';
    final segments = item.cwd.split(RegExp(r'[\\/]+')).where((part) => part.isNotEmpty);
    final teamInfo = teamInfoForRecord(
      tapSessionId: item.tapSessionId,
      agentSessionId: item.agentSessionId,
      agent: item.agent,
      teamId: item.teamId,
      teamName: item.teamName,
      memberName: item.memberName,
      sessions: sessions,
      teams: widget.workspace.teams,
      index: widget.workspace.teamIndex,
    );
    final folderPlace = (project?.name.isNotEmpty ?? false)
        ? project!.name
        : segments.isEmpty
        ? ''
        : segments.last;
    final place = _resuming == key ? '正在恢复…' : [?teamInfo?.label, if (folderPlace.isNotEmpty) folderPlace].join(' · ');
    final busy = _resuming != null;
    // 主題的掛勾樣式：這也是會話欄的一列（`.nav-row.is-recent`，標題自己有字色）；時間是 `[data-part="time"]`。
    final timeStyle = PartScope.resolve(context, [const PartNode('sidebar-row'), const PartNode('time')]);
    return _Pressable(
      part: 'sidebar-row',
      label: title,
      radius: TapSizes.radiusSm * _px,
      hover: _fine && !busy,
      onTap: busy ? () {} : () => unawaited(_resume(item)),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: _fine ? 30 * desktopPx : 33.43),
        child: Padding(
          padding: EdgeInsets.fromLTRB(9 * _px, 0, 10 * _px, 0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 4 * _px + (16.92 - 18 * _px) / 2),
                child: SizedBox(
                  width: 18 * _px,
                  height: 18 * _px,
                  child: Center(child: AgentIcon(item.agent, size: 15 * _px)),
                ),
              ),
              SizedBox(width: 10 * _px),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 4 * _px),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        spacing: 6 * _px,
                        children: [
                          Expanded(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(12.5357, height: 16.9232, color: c.fg2),
                            ),
                          ),
                          Text(
                            PartText.text(timeStyle, relativeTime(item.updatedAt, _now)),
                            style: PartText.style(
                              timeStyle,
                              TapText.sans(
                                10.6786,
                                height: 10.6786,
                                color: c.mutedFg,
                              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                            ),
                          ),
                        ],
                      ),
                      if (place.isNotEmpty)
                        Text(
                          place,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(10.6786, height: 14.4161, color: c.mutedFg),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 資料夾最下面一列「已结束 N 个」（點了展開、再點收起）：右邊一次隱藏它們（可以撤銷，也能在「已隐藏」裡找回）。
  /// 選擇時那一列是勾選框（一次選或不選這些已結束的），右邊的箭頭照樣展開、收起。
  Widget _endedRow(
    TapColors c,
    String groupKey, {
    required String name,
    required List<Session> ended,
    required bool open,
    bool isOrphan = false,
  }) {
    void toggleEnded() {
      setState(() {
        if (isOrphan) {
          final key = orphanClosedKey(groupKey);
          open ? _endedOpen.add(key) : _endedOpen.remove(key);
        } else {
          open ? _endedOpen.remove(groupKey) : _endedOpen.add(groupKey);
        }
      });
      _saveFolds();
    }

    final label = open ? '收起已结束的会话' : '展开已结束的会话';
    Widget line(Widget icon) => Container(
      height: 30 * 13 / 14,
      padding: EdgeInsets.fromLTRB((_framed ? 24 : 9) * _px, 0, 10 * _px, 0),
      child: Row(
        spacing: (_framed ? 8 : 10) * _px,
        children: [
          SizedBox(
            width: 18 * _px,
            child: Center(child: icon),
          ),
          Flexible(
            child: Text(
              '已结束 ${ended.length} 个',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
            ),
          ),
        ],
      ),
    );
    final small = _fine ? 26 * desktopPx : 36.0;
    if (_selecting) {
      final state = checkOf(_selected, [for (final session in ended) session.id]);
      return Row(
        spacing: 2 * _px,
        children: [
          Expanded(
            child: _Pressable(
              label: '选择 $name 里已结束的 ${ended.length} 个会话',
              checked: state,
              radius: TapSizes.radiusSm * _px,
              hover: _fine,
              onTap: () => _selectGroup(ended),
              child: line(SelectBox(state)),
            ),
          ),
          _IconButton(
            icon: TapIcon.chevronRight,
            label: label,
            size: small,
            glyph: 13,
            stroke: 2,
            radius: TapSizes.radiusXs * 6 / 5,
            rotate: open ? 0.25 : 0,
            onTap: toggleEnded,
          ),
        ],
      );
    }
    // 隱藏時不算正在看的那個。
    final hideable = [
      for (final session in ended)
        if (session.id != widget.activeId) session,
    ];
    final hoverKey = 'ended:$groupKey';
    return MouseRegion(
      onEnter: (_) => setState(() => _hoverFolder = hoverKey),
      onExit: (_) {
        if (_hoverFolder == hoverKey) setState(() => _hoverFolder = null);
      },
      child: Row(
        spacing: 2 * _px,
        children: [
          Expanded(
            child: _Pressable(
              label: label,
              radius: TapSizes.radiusSm * _px,
              hover: _fine,
              onTap: toggleEnded,
              child: line(_Chevron(open: open, color: c.mutedFg)),
            ),
          ),
          if (_batchable && hideable.isNotEmpty)
            _RevealOnFocus(
              shown: !_fine || _hoverFolder == hoverKey,
              child: _IconButton(
                icon: TapIcon.eyeOff,
                label: '隐藏 $name 里 ${hideable.length} 个已结束的会话',
                size: small,
                glyph: 14,
                radius: TapSizes.radiusXs * 6 / 5,
                onTap: _hiding == groupKey ? null : () => _hideEnded(groupKey, hideable),
              ),
            ),
        ],
      ),
    );
  }

  /// 資料夾裡已結束的會話一次收起來（隱藏，不是刪除）：可以撤銷，也能在「已隐藏」裡找回。
  Future<void> _hideEnded(String groupKey, List<Session> list) async {
    setState(() => _hiding = groupKey);
    try {
      await _hide(list);
    } catch (error) {
      _fail(error, '隐藏失败');
    } finally {
      if (mounted) setState(() => _hiding = null);
    }
  }

  /// 那台的一組最後是一段說明（連不上、斷開、正在連、還沒有會話，下面沒有資料夾）：說明下面的 6 跟下一組上面的 4 合併成 6
  /// （CSS 的外距合併）。
  bool _endsWithNote(ServerSpace space, List<NavGroup> groups) {
    final remote = space.remote;
    final id = space.group;
    if (remote == null || id == null || _collapsed.contains(serverKey(id))) return false;
    if (groups.any((group) => group.server == id)) return false;
    final link = space.link;
    return groupNote(link, remote, direct: space.direct) != null || space.loaded || link == Link.connecting;
  }

  /// 一台其他伺服器（設定的「服务器」裡經本機轉發的，或這台裝置直接連接的第二台起）：跟本機的資料夾同一層、同一種列（箭頭、圖示、名稱、微標籤），
  /// 寫連線狀態與在等你的數量，點了收起、展開整台；主動斷開（`disconnected`）的中轉伺服器則收攏至底部單行精簡列。
  Widget _serverSection(
    TapColors c,
    ServerSpace space,
    List<Session> shown,
    List<NavGroup> groups, {
    double top = 4,
    bool forceOpen = false,
  }) {
    final remote = space.remote;
    final id = space.group!;
    if (remote == null) return const SizedBox.shrink();
    final key = serverKey(id);
    final folded = !forceOpen && _collapsed.contains(key);
    final mine = [
      for (final group in groups)
        if (group.server == id) group,
    ];
    final here = [
      for (final session in shown)
        if (session.server == id) session,
    ];
    final waiting = here.where(needsYou).length;
    final unread = here.any((session) => session.id != widget.activeId && isUnread(session));
    final link = space.link;
    final tone = linkTone(link);
    final status = groupLinks[link];
    final note = groupNote(link, remote, direct: space.direct);
    final off = link == Link.disconnected;
    final remoteHost = (space.info?.host ?? '').trim();
    final showRemoteHost = remoteHost.isNotEmpty && remoteHost != remote.name;
    final small = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    final head = _headRow(
      hoverKey: key,
      onSecondary: (at) => _serverMenu(space, remote, overlayPoint(context, at)),
      toggle: _Pressable(
        label: remote.name,
        hint: space.direct ? '直接连接，由此设备连接，凭据仅保存在此设备。' : '经本机转发，已登录本机的设备均可使用。',
        radius: TapSizes.radiusSm * 7 / 8,
        onTap: () => _fold(key),
        hover: _fine,
        child: Container(
          height: _fine ? 26 * desktopPx : 27.8,
          padding: const EdgeInsets.fromLTRB(4, 0, 6, 0),
          child: Row(
            spacing: 6,
            children: [
              _Chevron(open: !folded, color: c.mutedFg),
              _ServerIcon(icon: serverIcon(remote), tone: tone),
              Flexible(
                child: Text(
                  remote.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: off ? c.mutedFg : c.fg),
                ),
              ),
              _microBadge(c, space.direct ? '直连' : '中转'),
              if (showRemoteHost)
                Flexible(
                  child: Text(
                    remoteHost,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(10.4, height: 15.0, color: c.mutedFg.withValues(alpha: 0.85)),
                  ),
                ),
              if (status != null)
                Text(
                  status,
                  maxLines: 1,
                  style: small.copyWith(
                    color: switch (tone) {
                      ServerTone.offline => c.destructive,
                      ServerTone.denied => mix(c.warning, 0.7, c.fg),
                      _ => c.mutedFg,
                    },
                  ),
                ),
              if (waiting > 0)
                Semantics(
                  label: '$waiting 个在等你',
                  excludeSemantics: true,
                  child: Container(
                    constraints: BoxConstraints(minWidth: 16 * _px),
                    height: 16 * _px,
                    padding: EdgeInsets.symmetric(horizontal: 4 * _px),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: c.warning,
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * _px),
                    ),
                    child: Text(
                      '$waiting',
                      style: TapText.sans(
                        10 * _px,
                        height: 16 * _px,
                        weight: FontWeight.w600,
                        color: const Color(0xFF231000),
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  ),
                ),
              if (folded && waiting == 0 && unread) _dot(c, '有新回复'),
            ],
          ),
        ),
      ),
      buttons: [
        Builder(
          builder: (anchor) => _IconButton(
            icon: TapIcon.ellipsis,
            label: '服务器「${remote.name}」的更多操作',
            size: _fine ? 26 * desktopPx : 36,
            glyph: 15,
            radius: TapSizes.radiusXs * 6 / 5,
            onTap: () {
              final rect = overlayRect(anchor);
              _serverMenu(space, remote, Offset(rect.right, rect.bottom + 4 * _px));
            },
          ),
        ),
      ],
    );
    Widget explain(String text, {String? action, VoidCallback? onAction, required bool first, required bool last}) =>
        Padding(
          padding: EdgeInsets.fromLTRB(10 * _px, first ? 2 * _px : 0, 8 * _px, last ? 0 : 6 * _px),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 6 * _px,
            children: [
              Text(text, maxLines: 3, overflow: TextOverflow.ellipsis, style: small),
              if (action != null)
                FocusTap(
                  onTap: onAction,
                  radius: TapSizes.radiusSm * _px,
                  unit: _px,
                  child: Semantics(
                    container: true,
                    button: true,
                    label: action,
                    excludeSemantics: true,
                    onTap: onAction,
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onAction,
                        excludeFromSemantics: true,
                        child: Container(
                          height: 32 * _px,
                          padding: EdgeInsets.symmetric(horizontal: 10 * _px),
                          decoration: BoxDecoration(
                            color: c.panelBg,
                            border: Border.all(color: c.border, width: _px),
                            borderRadius: BorderRadius.circular(TapSizes.radiusSm * _px),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                action,
                                style: TapText.sans(
                                  11.6,
                                  height: 16.0,
                                  weight: FontWeight.w500,
                                  letterSpacing: noSpacing,
                                  color: c.brand,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
    final connecting = !space.loaded && mine.isEmpty && link == Link.connecting;
    final empty = space.loaded && mine.isEmpty;
    return Padding(
      padding: EdgeInsets.only(top: top * _px),
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            head,
            if (!folded && (note != null || connecting || empty || mine.isNotEmpty))
              _branch(
                c,
                left: 12,
                gap: 4,
                plain: 0,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (note != null)
                      explain(
                        note,
                        action: link == Link.denied
                            ? (space.direct ? '重新登录' : '重新连接')
                            : off
                            ? '连接'
                            : null,
                        onAction: link == Link.denied ? () => widget._settings(server: id) : () => _connect(id, true),
                        first: true,
                        last: mine.isEmpty && !connecting && !empty,
                      ),
                    if (connecting) explain('正在连接…', first: note == null, last: true),
                    if (empty) explain('尚无会话', first: note == null, last: true),
                    for (final (index, group) in mine.indexed)
                      _folder(
                        c,
                        group,
                        forceOpen: forceOpen,
                        top: index == 0 && note != null ? 0 : (index == 0 ? 2 : 4),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 主動斷開（`disconnected`）的中轉伺服器：收攏至伺服器列表底部的單行無邊框精簡列，附行內「连接」文字鍵，不再佔用三行說明段。
  Widget _disconnectedRelayRow(TapColors c, ServerSpace space) {
    final remote = space.remote;
    final id = space.group;
    if (remote == null || id == null) return const SizedBox.shrink();
    final key = serverKey(id);
    final baseHint = space.direct ? '直接连接，由此设备连接，凭据仅保存在此设备。' : '经本机转发，已登录本机的设备均可使用。';
    final errorReason = (remote.error ?? '').trim();
    final hint = errorReason.isEmpty ? baseHint : '$baseHint $errorReason';
    final connectBtn = FocusTap(
      onTap: () => _connect(id, true),
      radius: TapSizes.radiusSm * _px,
      unit: _px,
      child: Semantics(
        container: true,
        button: true,
        label: '连接',
        excludeSemantics: true,
        onTap: () => _connect(id, true),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _connect(id, true),
            excludeFromSemantics: true,
            child: Container(
              height: (_fine ? 24 : 28) * _px,
              padding: EdgeInsets.symmetric(horizontal: 6 * _px),
              alignment: Alignment.center,
              child: Text(
                '连接',
                maxLines: 1,
                style: TapText.sans(11.1429, height: 15.5, weight: FontWeight.w500, color: c.brand),
              ),
            ),
          ),
        ),
      ),
    );
    return Padding(
      padding: EdgeInsets.only(top: 3 * _px),
      child: _headRow(
        hoverKey: key,
        onSecondary: (at) => _serverMenu(space, remote, overlayPoint(context, at)),
        toggle: _Pressable(
          label: remote.name,
          hint: hint,
          radius: TapSizes.radiusSm * 7 / 8,
          onTap: () => _connect(id, true),
          hover: _fine,
          child: Container(
            height: _fine ? 26 * desktopPx : 28.5,
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 0),
            child: Row(
              spacing: 5,
              children: [
                _Chevron(open: false, color: c.mutedFg),
                _ServerIcon(icon: serverIcon(remote), tone: ServerTone.idle),
                Flexible(
                  child: Text(
                    remote.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(12.0, height: 17.5, weight: FontWeight.w500, color: c.mutedFg),
                  ),
                ),
                _microBadge(c, space.direct ? '直连' : '中转'),
                Text('·', style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
                Text('已断开', maxLines: 1, style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
              ],
            ),
          ),
        ),
        inlineAction: _fine ? connectBtn : TouchHitPad(minHeight: 34, child: connectBtn),
        buttons: [
          Builder(
            builder: (anchor) => _IconButton(
              icon: TapIcon.ellipsis,
              label: '服务器「${remote.name}」的更多操作',
              size: _fine ? 26 * desktopPx : 36,
              glyph: 15,
              radius: TapSizes.radiusXs * 6 / 5,
              onTap: () {
                final rect = overlayRect(anchor);
                _serverMenu(space, remote, Offset(rect.right, rect.bottom + 4 * _px));
              },
            ),
          ),
        ],
      ),
    );
  }

  /// 主動斷開、重新連上一台：沒做成時寫在底部的提示列。
  Future<void> _connect(String server, bool connected) async {
    try {
      await widget.workspace.setConnection(server, connected);
    } catch (error) {
      _fail(error);
    }
  }

  /// 那台那一列的「⋯」與右鍵（Sidebar.tsx 的 serverEntries）：斷開或連接、管理連線（打開設定「服务器」裡那一台）。
  /// 選單從按鈕的右下角往下拉（右鍵在指標旁邊）；手機上左右不超出抽屜。斷開、連接不等做完就收起，沒做成寫在底部。
  void _serverMenu(ServerSpace space, RemoteServer remote, Offset at) {
    setState(() => _menuOpen = true);
    final scope = space.direct ? '仅此设备' : '本机设备共用';
    showContextMenu(
      context,
      x: at.dx,
      y: at.dy,
      dropdown: true,
      area: _menuArea(),
      items: [
        space.link == Link.disconnected
            ? MenuEntry(
                id: 'connect',
                label: '连接',
                hint: scope,
                icon: TapIcon.plug,
                run: () => unawaited(_connect(remote.id, true)),
              )
            : MenuEntry(
                id: 'disconnect',
                label: '断开连接',
                hint: scope,
                icon: TapIcon.unplug,
                run: () => unawaited(_connect(remote.id, false)),
              ),
        MenuEntry(
          id: 'manage',
          label: space.direct ? '管理直接连接…' : '管理转发连接…',
          hint: scope,
          icon: TapIcon.settings,
          separated: true,
          run: () => widget._settings(server: remote.id),
        ),
      ],
      onClose: () {
        if (mounted) setState(() => _menuOpen = false);
      },
    );
  }

  /// 一列會話。同一個會話可能列在兩個地方（「等你回应」或置頂區、資料夾）：滑開的、改名的、選單是哪一列照位置（`where`）
  /// 分。`bundled`：一組方案裡的一列（方案字母加 CLI）；`nested`：派出去的會話（往右縮一格）；`parent`：下面接著派出去的
  /// 會話的那一列（樹線從圖示下面往下拉）。
  Widget _row(
    TapColors c,
    Session session, {
    String where = 'folder',
    bool bundled = false,
    bool nested = false,
    bool parent = false,
    int? pinSlot,
    bool showPlace = false,
  }) {
    final key = '$where:${session.id}';
    final renaming = _renaming;
    // 這一列照自己的 CLI 換色（網頁端 `.nav-row` 上的 data-harness；滑出的動作在列外面，照外面的）。
    if (renaming != null && renaming.id == session.id && renaming.where == where && !_selecting) {
      return KeyedSubtree(
        key: ValueKey('rename:$key'),
        child: HarnessTheme(
          agent: session.agent,
          child: Builder(builder: (context) => _renameRow(TapTheme.colorsOf(context), session)),
        ),
      );
    }
    final row = Builder(
      builder: (rowCtx) => SwipeItem(
        key: ValueKey(key),
        background: c.sidebarBg,
        // 只有手機排法上、不在選擇時能往右滑出動作（網頁端 swipeable = mobile && !selecting）。
        actions: widget.mobile && !_selecting ? _swipeActions(session, where: where, rowContext: () => rowCtx) : null,
        open: _swiped == key,
        peek: _peek && session.id == _firstRow,
        onOpen: (open) => setState(() => _swiped = open ? key : null),
        child: HarnessTheme(
          agent: session.agent,
          child: Builder(
            builder: (context) => _rowBody(
              TapTheme.colorsOf(context),
              session,
              where: where,
              bundled: bundled,
              nested: nested,
              parent: parent,
              pinSlot: pinSlot,
              showPlace: showPlace,
              hover: _fine && !_selecting && _hoverRow == key,
            ),
          ),
        ),
      ),
    );
    if (!_fine || _selecting) return row;
    // 電腦上滑過那一列：右邊浮出情境微鍵（未讀→已讀、已休眠→喚醒、已結束→隱藏、其餘→置頂；運行中 CLI 另附休眠鍵）+ ⋯。
    final title = displayTitle(session);
    final current = session.id == widget.activeId;
    final unread = !current && isUnread(session);
    final hibernated = !session.running && session.hibernated;
    final ended = !session.running && !hibernated;
    final canHibernate = session.running && session.agent != 'shell';
    final projectAvailable = !widget.workspace.isSessionProjectUnavailable(session);
    final pinned = session.pinnedAt != null;
    final surface = _groundOf(c, current);
    final ({TapIcon icon, String label, VoidCallback run}) primaryAction;
    if (unread) {
      primaryAction = (
        icon: TapIcon.checkCheck,
        label: '标为已读',
        run: () => unawaited(_call(session, (space, path) => space.api.post<Object?>('$path/seen'))),
      );
    } else if (hibernated && projectAvailable) {
      primaryAction = (
        icon: TapIcon.rotateCcw,
        label: '唤醒会话',
        run: () => unawaited(_restore(session).catchError((Object error) => _fail(error, '唤醒失败'))),
      );
    } else if ((ended || hibernated) && _batchable) {
      primaryAction = (
        icon: TapIcon.eyeOff,
        label: '隐藏',
        run: () => unawaited(_hide([session]).catchError((Object error) => _fail(error, '隐藏失败'))),
      );
    } else {
      primaryAction = (
        icon: pinned ? TapIcon.pinOff : TapIcon.pin,
        label: pinned ? '取消置顶' : '置顶',
        run: () => unawaited(
          _call(
            session,
            (space, path) => pinned ? space.api.delete<Object?>('$path/pin') : space.api.put<Object?>('$path/pin'),
          ),
        ),
      );
    }
    return MouseRegion(
      key: ValueKey('hover:$key'),
      onEnter: (_) => setState(() => _hoverRow = key),
      onExit: (_) {
        if (_hoverRow == key) setState(() => _hoverRow = null);
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        includeSemantics: false,
        onFocusChange: (inside) {
          if (inside) {
            setState(() => _focusRow = key);
          } else if (_focusRow == key) {
            setState(() => _focusRow = null);
          }
        },
        child: Stack(
          children: [
            row,
            // 按住記號翻看時列上不浮出按鈕：那一列只是經過。
            if ((_hoverRow == key || _focusRow == key) && _browsing == null)
              Positioned(
                right: 4 * desktopPx,
                // 對齊標題那一行的中間（上面的留白加半行）。
                top: _rowPad + 16.9232 / 2 - 13 * desktopPx,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 2 * desktopPx,
                  children: [
                    if (canHibernate)
                      _QuickMicroButton(
                        hover: _hoverRow == key,
                        surface: surface,
                        icon: TapIcon.moon,
                        label: '休眠（释放内存）',
                        onTap: () => unawaited(_hibernate(session).catchError((Object error) => _fail(error, '休眠失败'))),
                      ),
                    _QuickMicroButton(
                      hover: _hoverRow == key,
                      surface: surface,
                      icon: primaryAction.icon,
                      label: primaryAction.label,
                      onTap: primaryAction.run,
                    ),
                    Builder(
                      builder: (anchor) => _MoreButton(
                        hover: _hoverRow == key,
                        surface: surface,
                        label: '「$title」的操作',
                        onTap: () {
                          final rect = overlayRect(anchor);
                          _openMenu(session, where, Offset(rect.left, rect.bottom + 4 * desktopPx));
                        },
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 改名中的那一列（`.nav-row.is-renaming`）：淡品牌色的底，CLI 圖示與狀態點照原位置，標題換成輸入框。Enter 或離開輸入框
  /// 就存（留空是改回 CLI 的標題，沒改不送），Esc 不改。
  Widget _renameRow(TapColors c, Session session) {
    final state = sessionState(session, _now);
    final title = displayTitle(session);
    final current = (session.name?.isNotEmpty ?? false) ? session.name! : title;
    // 主題的掛勾樣式：改名中的也是會話欄的一列（`.nav-row.is-renaming`）。
    return ThemePart(part: 'sidebar-row', builder: (context, style) => _renameBox(c, style, session, state, current));
  }

  Widget _renameBox(TapColors c, PartStyle style, Session session, SessionState state, String current) {
    final core = BoxDecoration(color: c.brandSoft, borderRadius: BorderRadius.circular(TapSizes.radiusSm * _px));
    return Container(
      constraints: BoxConstraints(minHeight: _fine ? 30 * 13 / 14 : 33.43),
      padding: EdgeInsets.fromLTRB(9 * _px, 0, 10 * _px, 0),
      decoration: style.isEmpty
          ? core
          : PartSurface(
              style,
              color: c.brandSoft,
              radius: core.borderRadius as BorderRadius,
              current: c.fg,
              scale: _px,
            ).decoration(context),
      child: Row(
        children: [
          SizedBox(
            width: 18 * _px,
            height: 18 * _px,
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.center,
              children: [
                AgentIcon(session.agent, size: 15 * _px),
                Positioned(
                  right: -3 * _px,
                  bottom: -2 * _px,
                  child: Container(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      boxShadow: [BoxShadow(color: c.surface, spreadRadius: 2 * _px)],
                    ),
                    child: StateGlyph(GlyphState.values.byName(state.name), busy: isSessionBusy(session, _now)),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(width: 10 * _px),
          Expanded(
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: 4 * _px),
              child: _RenameField(
                label: '会话名称',
                initial: current,
                onDone: (text) {
                  setState(() => _renaming = null);
                  if (text == null) return;
                  final name = text.trim();
                  if (name != current) unawaited(_rename(session, name.isEmpty ? null : name));
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 往右滑出的動作：
  /// - 運行中：置顶/取消置顶 + 已读/未读（若 idle 非當前）+ 更多（彈出與長按一致的選單）；
  /// - 已結束：恢复（若專案可用）+ 隐藏 + 更多。
  List<SwipeAction> _swipeActions(
    Session session, {
    required String where,
    required BuildContext Function() rowContext,
  }) {
    final space = widget.workspace.spaceOf(session.id);
    if (space == null) return const [];
    final path = '/sessions/${Uri.encodeComponent(session.id)}';
    Future<void> run(Future<Object?> Function() call) async {
      try {
        await call();
        await space.refresh();
      } catch (error) {
        if (mounted) showToast(context, error.toString(), close: '关闭提示');
      }
    }

    Future<void> openMore() async {
      final ctx = rowContext();
      if (!ctx.mounted) return;
      final rect = overlayRect(ctx);
      _openMenu(session, where, Offset(rect.left + 24, rect.bottom - 2));
    }

    if (session.running) {
      final isIdleNonCurrent = session.cli?.state == 'idle' && session.id != widget.activeId;
      return [
        session.pinnedAt != null
            ? SwipeAction(
                id: 'unpin',
                label: '取消置顶',
                icon: TapIcon.pinOff,
                tone: SwipeTone.brand,
                run: () => run(() => space.api.delete<Object?>('$path/pin')),
              )
            : SwipeAction(
                id: 'pin',
                label: '置顶',
                icon: TapIcon.pin,
                tone: SwipeTone.brand,
                run: () => run(() => space.api.put<Object?>('$path/pin')),
              ),
        if (isIdleNonCurrent && isUnread(session))
          SwipeAction(
            id: 'read',
            label: '已读',
            icon: TapIcon.checkCheck,
            tone: SwipeTone.info,
            run: () => run(() => space.api.post<Object?>('$path/seen')),
          )
        else if (session.agent != 'shell')
          SwipeAction(
            id: 'hibernate',
            label: '休眠',
            icon: TapIcon.moon,
            tone: SwipeTone.muted,
            run: () => _hibernate(session).catchError((Object error) => _fail(error, '休眠失败')),
          )
        else if (isIdleNonCurrent)
          SwipeAction(
            id: 'unread',
            label: '未读',
            icon: TapIcon.circleDot,
            tone: SwipeTone.info,
            run: () => run(() => space.api.delete<Object?>('$path/seen')),
          ),
        SwipeAction(id: 'more', label: '更多', icon: TapIcon.ellipsis, tone: SwipeTone.muted, run: openMore),
      ];
    }

    final projectAvailable = !widget.workspace.isSessionProjectUnavailable(session);
    return [
      if (projectAvailable)
        SwipeAction(
          id: 'restore',
          label: session.hibernated ? '唤醒' : '恢复',
          icon: TapIcon.rotateCcw,
          tone: SwipeTone.brand,
          run: () => _restore(session),
        ),
      if (_batchable)
        SwipeAction(
          id: 'hide',
          label: '隐藏',
          icon: TapIcon.eyeOff,
          tone: SwipeTone.muted,
          run: () => _hide([session]).catchError((Object error) => _fail(error, '隐藏失败')),
        ),
      SwipeAction(id: 'more', label: '更多', icon: TapIcon.ellipsis, tone: SwipeTone.muted, run: openMore),
    ];
  }

  /// 隱藏之後浮在清單底部的一條（`.nav-undo`）：「已隐藏…」、撤销、關閉；沒做成時寫原因（不能撤銷）。
  Widget _undoBar(TapColors c, ({List<String> ids, String text, String? error}) undo) => Semantics(
    container: true,
    explicitChildNodes: true,
    liveRegion: true,
    child: Container(
      constraints: const BoxConstraints(minHeight: 40 * 13 / 14),
      padding: const EdgeInsets.fromLTRB(12, 0, 5, 0),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd),
        border: Border.all(color: c.border),
        boxShadow: TapTheme.of(context).shadows.shadowFloat,
      ).withInset(TapTheme.of(context).shadows.floatInset),
      child: Row(
        children: [
          Expanded(
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: undo.error != null ? 8 : 0),
              child: Text(
                undo.error ?? undo.text,
                maxLines: undo.error != null ? 3 : 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(11.6071, color: undo.error != null ? c.destructive : c.fg2),
              ),
            ),
          ),
          // 自己一個節點：不然名稱跟前面的字併成一句，照「撤销」找不到、點到的是字。
          if (undo.error == null && undo.ids.isNotEmpty)
            Semantics(
              container: true,
              child: TapTextButton(label: '撤销', onPressed: () => _revert(undo)),
            ),
          _IconButton(icon: TapIcon.x, label: '关闭', size: 26, glyph: 14, onTap: () => _showUndo(null)),
        ],
      ),
    ),
  );

  Widget _rowBody(
    TapColors c,
    Session session, {
    String where = 'folder',
    bool bundled = false,
    bool nested = false,
    bool parent = false,
    int? pinSlot,
    bool showPlace = false,
    bool hover = false,
  }) {
    // 選擇時不標正在看的、打開著的那一列，選中的列換成淡品牌色的底。
    final current = !_selecting && _isShown(session.id);
    final card = current && !_framed;
    final checked = _selecting && _selected.contains(session.id);
    final state = sessionState(session, _now);
    final busy = isSessionBusy(session, _now);
    final hibernated = !session.running && session.hibernated;
    final ended = !hibernated && (state == SessionState.exited || state == SessionState.interrupted);
    final unread = session.id != widget.activeId && isUnread(session);
    final title = displayTitle(session);
    // 置頂或扁平時間線會話離開了原資料夾：第二行補上來源專案名／主機名。
    final server = session.server;
    final host = server == null
        ? null
        : (widget.workspace.groups.where((space) => space.group == server).firstOrNull?.remote?.name ?? server);
    final remoteInLocalFolder =
        server != null &&
        server.isNotEmpty &&
        session.ownerProjectId != null &&
        where == 'folder' &&
        (host != null && host.isNotEmpty);
    // O(1) 對照此會話是否屬於共享副本（B 端直接受管或 A 端派至遠端執行）。
    final sessionServerKey = server ?? '';
    final sessionProjPath = _projectPathByKey['$sessionServerKey:${session.projectId}'];
    final sessionWorkDir = sessionWorkPath(session.worktree, sessionProjPath, session.directory);
    final sessionReplica = _poolReplicaIndexes[sessionServerKey]?.matchSession(session, sessionWorkDir);
    final ownerShare = remoteInLocalFolder
        ? (_localShareIndex.byShareId(session.poolShareId) ??
              _localShareIndex.matchPath(_projectPathByKey[':${session.ownerProjectId}']))
        : null;
    final PoolSidebarBadge? sessionPoolBadge = remoteInLocalFolder
        ? (sessionReplica != null
              ? poolReplicaSidebarBadge(sessionReplica, localOwner: true, localShare: ownerShare)
              : (ownerShare != null ? poolShareSidebarBadge(ownerShare) : null))
        : (sessionReplica != null && where != 'folder'
              ? poolReplicaSidebarBadge(sessionReplica, localOwner: false)
              : null);
    final bool showReplicaIconOnRow = !remoteInLocalFolder && sessionReplica != null;
    final String? replicaRowTip = showReplicaIconOnRow
        ? [
            '由共享文件夹管理',
            if (sessionReplica.serverName.isNotEmpty) '来自「${sessionReplica.serverName}」',
            if ((sessionReplica.branch ?? sessionReplica.sourceBranch)?.isNotEmpty == true)
              '分支 ${sessionReplica.branch ?? sessionReplica.sourceBranch}',
            if (sessionPoolBadge != null) sessionPoolBadge.semantics,
          ].join(' · ')
        : null;
    final String? remoteRowTip = remoteInLocalFolder
        ? [
            '共享文件夹远程会话',
            '运行于 $host',
            if ((sessionReplica?.branch ?? ownerShare?.branch)?.isNotEmpty == true)
              '分支 ${sessionReplica?.branch ?? ownerShare?.branch}',
            if (sessionPoolBadge != null) sessionPoolBadge.semantics,
          ].join(' · ')
        : null;
    String? place;
    if (session.pinnedAt != null || showPlace) {
      final project = widget.workspace.projects.where((item) => item.id == session.projectId).firstOrNull?.name;
      final sharedFrom = showReplicaIconOnRow && sessionReplica.serverName.isNotEmpty
          ? '共享 · 来自 ${sessionReplica.serverName}'
          : null;
      place = [?sharedFrom, ?host, ?project].where((part) => part.isNotEmpty).join(' · ');
      if (place.isEmpty) place = null;
    } else if (where == 'waiting') {
      final sharedFrom = showReplicaIconOnRow && sessionReplica.serverName.isNotEmpty
          ? '共享 · 来自 ${sessionReplica.serverName}'
          : null;
      place = [?sharedFrom, ?host].where((part) => part.isNotEmpty).join(' · ');
      if (place.isEmpty) place = null;
    }
    final status = hibernated
        ? (place != null ? (text: place, tone: RowTone.idle) : null)
        : rowStatus(session, _now, unread, place);
    final glyphState = GlyphState.values.byName(state.name);
    // 一組方案裡的列寫方案字母加 CLI（改過名字的寫名字）。
    final named = session.name?.trim() ?? '';
    final planName = named.isNotEmpty ? named : agentNameOf(session.agent);
    // 在自己的 worktree 裡工作：標題後面一個小標記（方案組裡的列沒有，組名那一列已經寫了）。
    final tree = bundled ? null : liveWorktree(session);
    // 主題的掛勾樣式（`[data-part="sidebar-row"]`）：標題的字色照這一列的 color；主動休眠會話採平靜可讀 c.fg2（非褪色灰）。
    final rowStates = {if (card) 'active', if (checked) 'selected', if (ended) 'ended', if (hibernated) 'hibernated'};
    final rowNode = PartNode('sidebar-row', states: rowStates);
    final rowStyle = PartScope.resolve(context, [rowNode]);
    final timeStyle = PartScope.resolve(context, [rowNode, const PartNode('time')]);
    // 標題的深淺是離上次有動靜多久：一小時內（與正在看的、在忙的、等你的、有新回复的）最深，一天內淡一階，更早的再淡一階。
    final idle = _now - lastActive(session);
    final fresh =
        current ||
        busy ||
        unread ||
        status?.tone == RowTone.attention ||
        idle < const Duration(hours: 1).inMilliseconds;
    final ink = fresh
        ? c.fg
        : idle < const Duration(days: 1).inMilliseconds
        ? c.fg2
        : c.mutedFg;
    final titleColor = ended
        ? c.mutedFg
        : hibernated
        ? (current ? (rowStyle.textColor(inherited: c.fg) ?? c.fg) : (fresh ? c.fg2 : ink))
        : (rowStyle.textColor(inherited: ink) ?? ink);
    // 正在看的那一列登記起來：換會話後捲進看得到的地方（見 _revealActive），同時登記於 _rowContexts 支援「在侧栏中定位」。
    return _RowLocator(
      id: session.id,
      registry: _rowContexts,
      child: _ActiveMark(
        active: current,
        rows: _activeRows,
        child: NotchAnchor(
          slot: NotchSlot.row,
          active: current,
          child: _Pressable(
            part: 'sidebar-row',
            partStates: rowStates,
            label: () {
              final base = bundled ? '${session.compare?.plan ?? ''} $planName'.trim() : title;
              final poolTip = remoteRowTip ?? replicaRowTip;
              return poolTip != null ? '$base，$poolTip' : base;
            }(),
            // 網頁端標記上滑鼠停著時的提示（`title`）：App 沒有，放在無障礙說明裡。
            hint: tree == null ? null : '在 worktree ${tree.name} 里（分支 ${tree.branch}，基于 ${tree.base}）',
            radius: TapSizes.radiusSm,
            background: current ? _currentGround(c) : (checked ? c.brandSoft : null),
            border: card ? Border.all(color: c.border, width: _px) : null,
            shadows: card ? _activeCardShadow(context, _px) : null,
            // 選中的列有滑鼠時滑過加深（品牌色 13%）；觸控點過的列會一直留著 hover，不加。
            hoverBackground: checked ? c.brand.withValues(alpha: 0.13) : null,
            checked: _selecting ? (checked ? Check.on : Check.off) : null,
            hover: _fine,
            onTap: () => _tapRow(session, where: where, bundled: bundled),
            onPointerDown: _selecting ? null : () => _prefetchSessionNow(session),
            onHoverEnter: _fine && !_selecting ? () => _scheduleSessionHoverPrefetch(session) : null,
            onHoverExit: _fine && !_selecting ? () => _cancelPrefetchHover(session.id) : null,
            // 長按（觸控）在這一列左下打開選單（網頁端 rect.left + 24、rect.bottom - 2）；右鍵在指標旁邊。選擇時都沒有。
            onHold: _selecting
                ? null
                : (row) {
                    final rect = overlayRect(row);
                    _openMenu(session, where, Offset(rect.left + 24, rect.bottom - 2));
                  },
            onSecondary: _selecting ? null : (at) => _openMenu(session, where, overlayPoint(context, at)),
            child: ConstrainedBox(
              // 行高：桌面 32px（主題自己畫會話欄時 28px）、觸控 34px；活躍浮卡扣掉上下 1px 邊框維持等高。
              constraints: BoxConstraints(
                minHeight:
                    (_framed
                        ? 32 * desktopPx
                        : _fine
                        ? 28 * desktopPx
                        : 33.43) -
                    (card ? 2 * _px : 0),
              ),
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  // 樹線（派出去的會話）：一條 1 的接縫色細線在圖示正下方（離列的左緣 18）；派它的那一列從圖示下面 3 畫到底，
                  // 派出去的每一列從頂畫到底，一段一段接起來。
                  if ((nested || parent) && !_framed)
                    Positioned(
                      left: 18 * _px - (card ? _px : 0),
                      top: parent ? (_rowPad - (card ? _px : 0)) + 3 * _px + (16.9232 + 18 * _px) / 2 : 0,
                      bottom: 0,
                      width: _px,
                      child: ColoredBox(color: c.border),
                    ),
                  if (card)
                    _activeRail(c, _px, inset: 5)
                  else if (!_framed && !current && !_selecting && widget.openIds.contains(session.id))
                    Positioned(
                      // 移至列內 left: 1，避免被 SwipeItem 裁切。
                      left: nested ? 17 * _px : 1,
                      // 對齊標題那一行的中間（nav-pad 加半行 16.92）。
                      top: _rowPad + 16.92 / 2 - 5,
                      child: Container(
                        width: 2.5,
                        height: 10,
                        decoration: BoxDecoration(color: c.ring, borderRadius: BorderRadius.circular(2)),
                      ),
                    ),
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      _framed ? (nested ? 22 : 8) * _px : (nested ? 32 * _px : 9) - (card ? _px : 0),
                      0,
                      _framed ? 6 * _px : 10 - (card ? _px : 0),
                      0,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (_framed)
                          Padding(
                            key: const ValueKey('row-mark'),
                            padding: EdgeInsets.only(top: _rowPad + (16.92 - 10 * _px) / 2, right: 6 * _px),
                            child: StateMark(
                              _selecting ? MarkKind.none : markOf(session, _now, unread: unread),
                              size: 10 * _px,
                            ),
                          ),
                        // CLI 圖示（18 見方，對齊標題那一行），右下角疊著四階狀態點，外面一圈底色。
                        Padding(
                          padding: EdgeInsets.only(top: (_rowPad - (card ? _px : 0)) + (16.92 - 18) / 2),
                          child: _selecting
                              ? SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: Center(child: SelectBox(checked ? Check.on : Check.off)),
                                )
                              : Opacity(
                                  opacity: ended ? 0.6 : (hibernated ? 0.88 : 1),
                                  child: SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: Stack(
                                      clipBehavior: Clip.none,
                                      alignment: Alignment.center,
                                      children: [
                                        AgentIcon(session.agent, size: 15),
                                        if (!_framed)
                                          Positioned(
                                            right: -3,
                                            bottom: -2,
                                            child: Container(
                                              decoration: BoxDecoration(
                                                shape: BoxShape.circle,
                                                color: hibernated ? _groundOf(c, current) : null,
                                                boxShadow: [
                                                  BoxShadow(
                                                    color: _groundOf(c, current),
                                                    spreadRadius: hibernated ? 1.5 : 2,
                                                  ),
                                                ],
                                              ),
                                              child: hibernated
                                                  ? TapIconView(TapIcon.moon, size: 10, stroke: 2.2, color: c.mutedFg)
                                                  : StateGlyph(glyphState, busy: busy),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                        ),
                        SizedBox(width: _framed ? 8 * _px : 10),
                        Expanded(
                          child: Padding(
                            padding: EdgeInsets.symmetric(vertical: _rowPad - (card ? _px : 0)),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                // 手機與桌面統一採 Worktree 兩行排版：第一行完整標題＋時間，不再把分支塞入第一行。
                                _titleLine(
                                  null,
                                  current: current,
                                  children: [
                                    if (pinSlot != null && !widget.mobile)
                                      Padding(
                                        padding: const EdgeInsets.only(right: 5 * desktopPx),
                                        child: Text(
                                          '$pinSlot',
                                          style: TapText.sans(
                                            10.0,
                                            height: 16.9232,
                                            weight: FontWeight.w500,
                                            color: c.mutedFg.withValues(alpha: 0.55),
                                          ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                                        ),
                                      ),
                                    Expanded(
                                      child: bundled
                                          // 一組方案裡的列：方案字母加 CLI（改過名字的寫名字），組名已經在上面那一列。
                                          ? Row(
                                              children: [
                                                _PlanLetter(session.compare?.plan ?? ''),
                                                SizedBox(width: 6 * _px),
                                                Expanded(
                                                  child: Text(
                                                    planName,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TapText.sans(
                                                      12.5357,
                                                      height: 16.9232,
                                                      weight: current || unread ? FontWeight.w500 : FontWeight.w400,
                                                      color: titleColor,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            )
                                          : Text(
                                              title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TapText.sans(
                                                12.5357,
                                                height: 16.9232,
                                                weight: current && !card
                                                    ? FontWeight.w600
                                                    : current || unread
                                                    ? FontWeight.w500
                                                    : FontWeight.w400,
                                                color: titleColor,
                                              ),
                                            ),
                                    ),
                                  ],
                                  trailing: [
                                    if (sessionPoolBadge != null) ...[
                                      const SizedBox(width: 4),
                                      _poolBadgePill(c, sessionPoolBadge),
                                    ],
                                    if (remoteInLocalFolder) ...[
                                      const SizedBox(width: 5),
                                      TitleTip(
                                        message: remoteRowTip ?? '运行于远程内核 $host',
                                        child: Semantics(
                                          label: remoteRowTip ?? '运行于远程内核 $host',
                                          excludeSemantics: true,
                                          child: _fine && sessionPoolBadge != null
                                              ? TapIconView(TapIcon.folderTree, size: 11 * _px, color: c.mutedFg)
                                              : Container(
                                                  padding: EdgeInsets.symmetric(horizontal: 5 * _px, vertical: 1 * _px),
                                                  decoration: BoxDecoration(
                                                    color: c.muted,
                                                    borderRadius: BorderRadius.circular(TapSizes.radiusXs * _px),
                                                  ),
                                                  child: Row(
                                                    mainAxisSize: MainAxisSize.min,
                                                    spacing: 3 * _px,
                                                    children: [
                                                      TapIconView(TapIcon.folderTree, size: 10 * _px, color: c.mutedFg),
                                                      Text(
                                                        host,
                                                        maxLines: 1,
                                                        style: TapText.sans(
                                                          10.0,
                                                          height: 13.5,
                                                          weight: FontWeight.w500,
                                                          letterSpacing: noSpacing,
                                                          color: c.fg2,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                        ),
                                      ),
                                    ] else if (showReplicaIconOnRow) ...[
                                      const SizedBox(width: 5),
                                      TitleTip(
                                        message: replicaRowTip!,
                                        child: Semantics(
                                          label: replicaRowTip,
                                          excludeSemantics: true,
                                          child: TapIconView(TapIcon.folderTree, size: 11 * _px, color: c.mutedFg),
                                        ),
                                      ),
                                    ],
                                    if (unread && !_framed) ...[
                                      const SizedBox(width: 6),
                                      Semantics(
                                        label: '有新回复',
                                        child: Container(
                                          width: 7,
                                          height: 7,
                                          decoration: BoxDecoration(color: c.brandFill, shape: BoxShape.circle),
                                        ),
                                      ),
                                    ],
                                    // 電腦側欄有共享狀態記號時省去右側時間，把寬度讓給會話標題；沒有記號或手機上照舊。
                                    if (hibernated || !(_fine && sessionPoolBadge != null)) ...[
                                      const SizedBox(width: 6),
                                      // 電腦上滑過這一列時右側標籤／時間讓給浮出的微鍵（位置照留著）。
                                      Opacity(
                                        opacity: hover ? 0 : 1,
                                        child: hibernated
                                            ? Container(
                                                padding: _framed
                                                    ? null
                                                    : EdgeInsets.symmetric(horizontal: 5 * _px, vertical: 1.5 * _px),
                                                decoration: BoxDecoration(
                                                  color: _framed ? null : c.muted,
                                                  borderRadius: BorderRadius.circular(TapSizes.radiusXs * _px),
                                                ),
                                                child: Text(
                                                  '已休眠',
                                                  maxLines: 1,
                                                  style: TapText.sans(
                                                    10.5,
                                                    height: 13.5,
                                                    weight: FontWeight.w500,
                                                    letterSpacing: noSpacing,
                                                    color: c.mutedFg,
                                                  ),
                                                ),
                                              )
                                            : Text(
                                                PartText.text(timeStyle, relativeTime(lastActive(session), _now)),
                                                style: PartText.style(
                                                  timeStyle,
                                                  TapText.sans(
                                                    10.6786,
                                                    height: 10.6786,
                                                    color: c.mutedFg,
                                                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                                                ),
                                              ),
                                      ),
                                    ],
                                  ],
                                ),
                                // 手機與桌面同步 Worktree 兩行排版：第二行狀態優先居左，分支標籤 mutedFg 靠右 ≤38%。
                                if (tree != null)
                                  Padding(
                                    padding: EdgeInsets.only(top: 2 * _px),
                                    child: LayoutBuilder(
                                      builder: (context, box) => Row(
                                        spacing: 6 * _px,
                                        children: [
                                          if (status != null)
                                            Expanded(
                                              child: Text(
                                                status.text,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TapText.sans(
                                                  10.6786,
                                                  height: 14.4161,
                                                  weight: status.tone == RowTone.done
                                                      ? FontWeight.w500
                                                      : FontWeight.w400,
                                                  color: _toneColor(c, status.tone),
                                                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                                              ),
                                            ),
                                          WorktreeBadge(
                                            name: tree.name,
                                            maxWidth: status != null ? box.maxWidth * 0.38 : box.maxWidth,
                                            active: current,
                                          ),
                                        ],
                                      ),
                                    ),
                                  )
                                else if (status != null)
                                  Text(
                                    status.text,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TapText.sans(
                                      10.6786,
                                      height: 14.4161,
                                      weight: status.tone == RowTone.done ? FontWeight.w500 : FontWeight.w400,
                                      color: _toneColor(c, status.tone),
                                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ],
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

  /// 會話列標題那一行（`.nav-line`）：標題，在自己的 worktree 裡時後面一個小標記（最寬是這一行的 40%，隔 6），再來是
  /// [trailing]（未讀點、時間）。沒有 worktree 時不量這一行的寬。
  Widget _titleLine(
    Worktree? tree, {
    required bool current,
    required List<Widget> children,
    required List<Widget> trailing,
  }) {
    if (tree == null) return Row(children: [...children, ...trailing]);
    return LayoutBuilder(
      builder: (context, box) => Row(
        children: [
          ...children,
          SizedBox(width: 6 * _px),
          WorktreeBadge(name: tree.name, maxWidth: box.maxWidth * 0.4, active: current),
          ...trailing,
        ],
      ),
    );
  }

  /// 手機統一工具底欄（高 46px，對齊桌面 _deskFoot）：集中 5 顆工具圖示 + 右側常駐緊湊主機晶片（連線狀態已移至頂欄）。
  Widget _foot(TapColors c, {required ServerSpace? machineSpace, required String machineHostLabel}) {
    final px = _px;
    final hit = _fine ? 32 * desktopPx : 34.0;
    final inboxCount = _inboxCount;
    Widget tool(Widget child) => TouchHitPad(minWidth: _fine ? 0 : 38, minHeight: _fine ? 0 : 40, child: child);
    // 上緣的接縫對齊實體像素畫（ui/pixel_seam.dart）；Container 照舊留 1 的位置。
    final seam = Border(
      top: BorderSide(color: c.border, width: px),
    );
    final bar = Container(
      height: 46 * px,
      padding: EdgeInsets.fromLTRB(6 * px, 0, 10 * px, 0),
      decoration: BoxDecoration(border: PixelSeams.placeholder(seam)),
      child: Row(
        spacing: 2 * px,
        children: [
          tool(
            SettingsUpdateHint(
              feed: _localUpdates,
              unit: px,
              ring: c.sidebarBg,
              builder: (label) => _IconButton(
                icon: TapIcon.settings,
                label: label,
                size: hit,
                glyph: 16 * px,
                radius: TapSizes.radiusSm * px,
                onTap: widget._settings,
              ),
            ),
          ),
          tool(
            _IconButton(
              icon: TapIcon.chartColumn,
              label: '用量统计',
              size: hit,
              glyph: 16 * px,
              radius: TapSizes.radiusSm * px,
              onTap: () => widget.onMissing('用量统计'),
            ),
          ),
          tool(
            Stack(
              clipBehavior: Clip.none,
              children: [
                _IconButton(
                  icon: TapIcon.alarmClock,
                  label: inboxCount > 0 ? '定时任务，$inboxCount 个要看' : '定时任务',
                  size: hit,
                  glyph: 16 * px,
                  radius: TapSizes.radiusSm * px,
                  onTap: () => widget.onMissing('定时任务'),
                ),
                if (inboxCount > 0)
                  Positioned(
                    top: 6 * px,
                    right: 6 * px,
                    child: IgnorePointer(
                      child: Container(
                        width: 7 * px,
                        height: 7 * px,
                        decoration: BoxDecoration(
                          color: c.brandFill,
                          shape: BoxShape.circle,
                          boxShadow: [BoxShadow(color: c.sidebarBg, spreadRadius: 1.5 * px)],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (_history)
            tool(
              _IconButton(
                icon: TapIcon.history,
                label: '历史对话',
                size: hit,
                glyph: 16 * px,
                radius: TapSizes.radiusSm * px,
                onTap: () => _openHistory(null),
              ),
            ),
          tool(
            _IconButton(
              icon: TapIcon.puzzle,
              label: '插件',
              size: hit,
              glyph: 16 * px,
              radius: TapSizes.radiusSm * px,
              onTap: () => widget.onMissing('插件'),
            ),
          ),
          if (machineSpace != null)
            Expanded(
              child: Align(
                alignment: Alignment.centerRight,
                child: _MachineChip(
                  space: machineSpace,
                  hostLabel: machineHostLabel,
                  compact: true,
                  onTap: () => widget.onMissing('本机'),
                ),
              ),
            ),
        ],
      ),
    );
    return PixelSeams(border: seam, child: bar);
  }
}

extension on SidebarState {
  /// 本機（目前的根伺服器）的更新摘要：設定鍵上「客户端有新版本」的小點照它（還沒有伺服器時沒有）。
  UpdateFeed? get _localUpdates => switch (widget.workspace.spaces.firstOrNull) {
    final space? => updateFeedOf(space.api, backendId: space.server.id),
    null => null,
  };

  /// 電腦版的底部工具列（`.sidebar-foot`）：上排為設定、用量、定时任务、历史对话与插件图标按钮（帶 TitleTip），
  /// 下排為當前範圍主機資源晶片與連線狀態微膠囊。
  Widget _deskFoot(
    TapColors c,
    Link link, {
    required bool canSwitch,
    required ServerSpace? machineSpace,
    required String machineHostLabel,
  }) {
    final host = machineHostLabel;
    final showLink = !canSwitch;
    final hasMachine = machineSpace != null;
    final inboxCount = _inboxCount;
    final taskLabel = inboxCount > 0 ? '定时任务（$inboxCount 个待查看）' : '定时任务';
    // 上緣的接縫對齊實體像素畫（ui/pixel_seam.dart）；Container 照舊留 1 的位置。
    final seam = Border(
      top: BorderSide(color: c.border, width: desktopPx),
    );
    final bar = Container(
      padding: const EdgeInsets.fromLTRB(8 * desktopPx, 6 * desktopPx, 10 * desktopPx, 8 * desktopPx),
      decoration: BoxDecoration(border: PixelSeams.placeholder(seam)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * desktopPx,
        children: [
          Row(
            spacing: 2 * desktopPx,
            children: [
              SettingsUpdateHint(
                feed: _localUpdates,
                unit: desktopPx,
                ring: c.sidebarBg,
                builder: (label) => DeskIconButton(icon: TapIcon.settings, label: label, onTap: widget._settings),
              ),
              DeskIconButton(icon: TapIcon.chartColumn, label: '用量统计', onTap: () => widget.onMissing('用量统计')),
              DeskIconButton(
                icon: TapIcon.alarmClock,
                label: taskLabel,
                onTap: () => widget.onMissing('定时任务'),
                child: inboxCount > 0
                    ? Stack(
                        clipBehavior: Clip.none,
                        children: [
                          TapIconView(TapIcon.alarmClock, size: 16 * desktopPx, color: c.mutedFg),
                          Positioned(
                            right: -3 * desktopPx,
                            top: -3 * desktopPx,
                            child: Container(
                              width: 7 * desktopPx,
                              height: 7 * desktopPx,
                              decoration: BoxDecoration(
                                color: c.brandFill,
                                shape: BoxShape.circle,
                                boxShadow: [BoxShadow(color: c.sidebarBg, spreadRadius: 1.5 * desktopPx)],
                              ),
                            ),
                          ),
                        ],
                      )
                    : null,
              ),
              if (_history) DeskIconButton(icon: TapIcon.history, label: '历史对话', onTap: () => _openHistory(null)),
              DeskIconButton(icon: TapIcon.puzzle, label: '插件', onTap: () => widget.onMissing('插件')),
              if (widget.onVersion case final open?)
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: SidebarVersion(info: widget.workspace.spaces.firstOrNull?.info, onTap: open),
                  ),
                ),
            ],
          ),
          if (hasMachine || showLink)
            Row(
              spacing: 6 * desktopPx,
              children: [
                if (hasMachine)
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: _MachineChip(
                        space: machineSpace,
                        hostLabel: machineHostLabel,
                        compact: true,
                        onTap: () => widget.onMissing('本机'),
                      ),
                    ),
                  )
                else
                  const Spacer(),
                if (showLink) _LinkStatusPill(link: link, host: hasMachine ? '' : host, px: desktopPx, plain: _framed),
              ],
            ),
        ],
      ),
    );
    return PixelSeams(border: seam, child: bar);
  }
}

/// 底部連線狀態微膠囊（支援手機與電腦，依連線狀態呈現柔和語意底色）。
class _LinkStatusPill extends StatelessWidget {
  const _LinkStatusPill({required this.link, this.host = '', required this.px, this.plain = false});

  final Link link;
  final String host;
  final double px;

  /// 用外框時：連著的時候只有點與字，沒有底；斷線時底色照舊，看得到。
  final bool plain;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    Color lab(Color a, double share, Color b) => mix(a, share, b, space: MixSpace.oklab);
    final bg = switch (link) {
      Link.online => lab(c.success, dark ? 0.16 : 0.10, c.surface),
      Link.connecting => lab(c.warning, dark ? 0.18 : 0.12, c.surface),
      _ => c.muted,
    };
    final small = TapText.sans(10.6786, height: 15.5, color: c.mutedFg);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 8 * px, vertical: 3 * px),
      decoration: BoxDecoration(
        color: plain && link == Link.online ? null : bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5.5 * px,
        children: [
          LinkDot(link, size: 6 * px),
          if (host.isNotEmpty)
            Flexible(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 9 * 10.6786),
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: host,
                        style: small.copyWith(color: c.fg2, fontWeight: tapWeight(FontWeight.w500)),
                      ),
                      WidgetSpan(child: SizedBox(width: 5 * px)),
                      const TextSpan(text: '·'),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: small,
                ),
              ),
            ),
          Text(switch (link) {
            Link.online => '已连接',
            Link.connecting => '正在连接',
            _ => '未连接',
          }, style: small),
        ],
      ),
    );
  }
}

/// 電腦版快捷列的一列（`.quick-row`）：32 高，主操作（「新会话」）採中性浮起卡片（`c.panelBg` ＋細框＋淺色微影），
/// 僅左側圖示保留品牌橘，不與活躍會話列搶視覺重心；其餘列滑過時底色 --muted。
class QuickRow extends StatefulWidget {
  const QuickRow({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.primary = false,
    this.shortcut,
    this.count = 0,
    this.flat = false,
    this.compact = false,
  });

  final TapIcon icon;
  final String label;
  final VoidCallback onTap;

  /// 右邊的品牌色小膠囊（`.quick-count`）：「定时任务」收件箱裡要你看的有幾個；0 不畫。
  final int count;

  /// 新会话：中性浮卡，字是 --fg、圖示是品牌色。
  final bool primary;

  /// 右邊的快捷鍵提示（搜索的 ⌘K）。
  final String? shortcut;

  /// 用外框時：沒有底與框，快捷鍵只有字；滑過才有淡淡的底。
  final bool flat;

  /// 只留圖示與快捷鍵（名稱在滑鼠停著的說明與讀屏裡），寬度照內容。
  final bool compact;

  @override
  State<QuickRow> createState() => _QuickRowState();
}

class _QuickRowState extends State<QuickRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final primaryBg = _hover ? (dark ? mix(c.fg, 0.05, c.panelBg) : mix(c.fg, 0.03, c.panelBg)) : c.panelBg;
    final primaryBorder = _hover ? c.borderStrong : c.border;
    final primaryShadow = !dark
        ? const [BoxShadow(color: Color(0x0d141413), offset: Offset(0, desktopPx), blurRadius: 2 * desktopPx)]
        : null;
    // 鍵盤焦點（ui/key_focus.dart）：`.quick-row` 的外框照圓角 8。
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * desktopPx,
      unit: desktopPx,
      child: Semantics(
        button: true,
        label: widget.count > 0 ? '${widget.label} ${widget.count} 个要看' : widget.label,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              height: 32 * desktopPx,
              padding: EdgeInsets.fromLTRB(8 * desktopPx, 0, (widget.compact ? 8 : 10) * desktopPx, 0),
              decoration: BoxDecoration(
                color: widget.primary ? primaryBg : (_hover ? c.muted : null),
                border: widget.primary ? Border.all(color: primaryBorder, width: desktopPx) : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * desktopPx),
                boxShadow: widget.primary ? primaryShadow : null,
              ),
              child: Row(
                mainAxisSize: widget.compact ? MainAxisSize.min : MainAxisSize.max,
                spacing: (widget.compact ? 6 : 10) * desktopPx,
                children: [
                  TapIconView(
                    widget.icon,
                    size: (widget.flat ? 15 : 16) * desktopPx,
                    color: widget.primary
                        ? c.brand
                        : widget.flat && !widget.compact
                        ? c.fg2
                        : (_hover ? c.fg2 : c.mutedFg),
                  ),
                  if (!widget.compact)
                    Expanded(
                      child: Text(
                        widget.label,
                        style: TapText.sans(
                          12.5357,
                          height: 18.8036,
                          weight: widget.primary || widget.flat ? FontWeight.w500 : FontWeight.w400,
                          color: widget.primary || widget.flat ? c.fg : (_hover ? c.fg : c.fg2),
                        ),
                      ),
                    ),
                  if (widget.shortcut != null && widget.flat)
                    Text(widget.shortcut!, style: TapText.mono(10.2143, height: 15.7857, color: c.mutedFg))
                  else if (widget.shortcut != null)
                    Container(
                      height: 19 * desktopPx,
                      padding: const EdgeInsets.symmetric(horizontal: 5 * desktopPx),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: dark ? mix(c.fg, 0.06, c.panelBg) : c.bg,
                        border: Border.all(color: c.border),
                        borderRadius: BorderRadius.circular(TapSizes.radiusXs * desktopPx),
                      ),
                      child: Text(widget.shortcut!, style: TapText.mono(10.2143, height: 15.7857, color: c.mutedFg)),
                    ),
                  if (widget.count > 0)
                    Container(
                      constraints: const BoxConstraints(minWidth: 18 * desktopPx),
                      padding: const EdgeInsets.symmetric(horizontal: 5 * desktopPx, vertical: 1 * desktopPx),
                      // 網頁端寫死 999px（不跟著主題的 --radius-pill）。
                      decoration: BoxDecoration(color: c.brand, borderRadius: BorderRadius.circular(999)),
                      child: Text(
                        '${widget.count}',
                        textAlign: TextAlign.center,
                        style: TapText.sans(
                          11 * 13 / 14,
                          height: 15.4 * 13 / 14,
                          weight: FontWeight.w600,
                          color: _white,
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

/// 電腦版的圖示鍵（`.icon-button`、`.rail-button`）：32 見方、圖示 16，滑過時底色淡淡的 --fg。
class DeskIconButton extends StatefulWidget {
  const DeskIconButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.tip,
    this.color,
    this.background,
    this.child,
    this.steady = false,
    this.ring = const RingStyle(),
    this.height = 32 * desktopPx,
  });

  /// 收起那一排的會話圖示下面多一行短名，比較高。
  final double height;
  final TapIcon icon;
  final String label;
  final String? tip;
  final VoidCallback onTap;

  /// 鍵盤焦點的外框：會話欄、頂端的 `.icon-button` 照全域的；收起那一排的 `.rail-button` 是 --brand-fill、離 1
  /// （[railRing]）。
  final RingStyle ring;

  /// 圖示的顏色（預設 --muted-fg）；底色（看著的那一個會話）。
  final Color? color;
  final Color? background;

  /// 滑過時照樣用 [color]、[background]（收起那一排的更新鍵：`.rail-button.is-update` 寫在 `:hover` 後面，蓋過它）。
  final bool steady;

  /// 換掉圖示（收起那一排的會話：CLI 的小圖加狀態點）。
  final Widget? child;

  @override
  State<DeskIconButton> createState() => _DeskIconButtonState();
}

class _DeskIconButtonState extends State<DeskIconButton> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final hover = _hover && !widget.steady;
    final button = FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * desktopPx,
      unit: desktopPx,
      ring: widget.ring,
      child: Semantics(
        button: true,
        label: widget.label,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              width: 32 * desktopPx,
              height: widget.height,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                // color-mix(in oklch, var(--fg) 7%, transparent)：就是 7% 的 --fg。
                color: hover ? c.fg.withValues(alpha: 0.07) : widget.background,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * desktopPx),
              ),
              child:
                  widget.child ??
                  TapIconView(widget.icon, size: 16 * desktopPx, color: hover ? c.fg : (widget.color ?? c.mutedFg)),
            ),
          ),
        ),
      ),
    );
    final message = widget.tip ?? widget.label;
    if (message.isEmpty || Overlay.maybeOf(context) == null) return button;
    return TitleTip(message: message, child: button);
  }
}

/// 收起那一排的按鈕（`.rail-button:focus-visible`）：2 寬的 --brand-fill、離 1。
RingStyle railRing(BuildContext context) => RingStyle(offset: 1, color: TapTheme.colorsOf(context).brandFill);

/// 資料夾、「已结束」的箭頭：展開時轉 90 度（150 毫秒）。
class _Chevron extends StatelessWidget {
  const _Chevron({required this.open, required this.color});

  final bool open;
  final Color color;

  @override
  Widget build(BuildContext context) => AnimatedRotation(
    turns: open ? 0.25 : 0,
    duration: TapMotion.fast,
    child: TapIconView(TapIcon.chevronRight, size: 13, color: color, stroke: 2),
  );
}

/// 按著時亮一下的一塊（觸控裝置不用 hover）。選擇時是勾選框（[checked]：無障礙念「已勾选／未勾选」，資料夾選了一些時
/// 是「部分勾选」）。
class _Pressable extends StatefulWidget {
  const _Pressable({
    required this.label,
    required this.radius,
    required this.onTap,
    required this.child,
    this.background,
    this.hoverBackground,
    this.border,
    this.shadows,
    this.checked,
    this.hover = false,
    this.focusable = true,
    this.accessibleTap = false,
    this.onPointerDown,
    this.onHoverEnter,
    this.onHoverExit,
    this.onHold,
    this.onSecondary,
    this.hint,
    this.part,
    this.partStates = const {},
  });

  /// 主題的掛勾（會話的一列是 `sidebar-row`）：底、框、圓角、陰影照主題的 theme.css；null 是沒有掛勾的。
  final String? part;
  final Set<String> partStates;

  /// 無障礙的說明（名稱之後念；worktree 的分支與 base）。
  final String? hint;

  /// 主鍵或觸控按下當下立即觸發（用於會話切換前的 0ms 意圖預取）。
  final VoidCallback? onPointerDown;
  final VoidCallback? onHoverEnter;
  final VoidCallback? onHoverExit;

  /// 觸控長按（按住 500ms、手指移動不超過 10，網頁端 longPress.ts 的 HOLD、HOLD_SLOP）：拿到這一塊的 context（選單照它的
  /// 位置擺）；長按之後放開手指不算點擊。
  final void Function(BuildContext context)? onHold;

  /// 右鍵（滑鼠）：指標在畫面上的位置。
  final ValueChanged<Offset>? onSecondary;

  final String label;
  final double radius;
  final VoidCallback onTap;
  final Widget child;
  final Color? background;

  /// 有 [background] 時滑鼠滑過的底色（選中的列加深）；沒給時滑過不變（看著的那一列）。
  final Color? hoverBackground;
  final Border? border;
  final List<BoxShadow>? shadows;

  /// 選擇時的勾選狀態；不在選擇時是 null（一般的按鈕）。
  final Check? checked;

  /// 滑鼠操作：滑過時底色 --muted（觸控不用，點過之後手指下面那一列會一直亮著）。
  final bool hover;

  /// 是否納入 Tab 鍵盤焦點巡覽（分組標題列僅承載右鍵／長按選單時設為 false）。
  final bool focusable;
  final bool accessibleTap;

  @override
  State<_Pressable> createState() => _PressableState();
}

class _PressableState extends State<_Pressable> {
  bool _down = false;
  bool _over = false;
  PointerDeviceKind? _downKind;

  void _handleTap() {
    final kind = _downKind;
    _downKind = null;
    if (kind != PointerDeviceKind.mouse) {
      widget.onPointerDown?.call();
    }
    widget.onTap();
  }

  Widget _box(TapColors c, bool hot) {
    final core = BoxDecoration(
      // 看著的那一列（中性浮卡）滑過不變；選中的列滑過加深。
      color: widget.background != null
          ? (widget.hover && _over && widget.hoverBackground != null ? widget.hoverBackground : widget.background)
          : (hot ? c.muted : null),
      border: widget.border,
      boxShadow: widget.shadows,
      borderRadius: BorderRadius.circular(widget.radius),
    );
    final part = widget.part;
    if (part == null) {
      return AnimatedContainer(duration: TapMotion.fast, decoration: core, child: widget.child);
    }
    // 主題的掛勾樣式（`[data-part="sidebar-row"]`）：滑過只給滑鼠（`:hover`），按著是 `:active`。
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return ThemePart(
      part: part,
      states: widget.partStates,
      hover: widget.hover && _over,
      active: _down,
      builder: (context, style) => AnimatedContainer(
        duration: TapMotion.fast,
        decoration: style.isEmpty
            ? core
            : PartSurface(
                style,
                color: core.color ?? const Color(0x00000000),
                border: widget.border,
                radius: core.borderRadius as BorderRadius,
                shadows: widget.shadows,
                current: c.fg,
                scale: px,
              ).decoration(context),
        child: widget.child,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final checked = widget.checked;
    final hot = _down || (widget.hover && _over);
    // 鍵盤焦點（ui/key_focus.dart）：會話欄的一列、資料夾、分段標題都是 button，外框照圓角。
    return FocusTap(
      onTap: _handleTap,
      radius: widget.radius,
      enabled: widget.focusable,
      traverse: widget.focusable,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: checked == null,
        checked: checked == null ? null : checked == Check.on,
        mixed: checked == Check.mixed ? true : null,
        label: widget.label,
        hint: widget.hint,
        excludeSemantics: true,
        onTap: widget.accessibleTap ? _handleTap : null,
        onLongPress: widget.onHold == null ? null : () => widget.onHold!(context),
        child: MouseRegion(
          cursor: widget.accessibleTap ? SystemMouseCursors.click : MouseCursor.defer,
          onEnter: (widget.hover || widget.onHoverEnter != null)
              ? (event) {
                  if (widget.hover) setState(() => _over = true);
                  if (event.kind == PointerDeviceKind.mouse) widget.onHoverEnter?.call();
                }
              : null,
          onExit: (widget.hover || widget.onHoverExit != null)
              ? (event) {
                  if (widget.hover) setState(() => _over = false);
                  if (event.kind == PointerDeviceKind.mouse) widget.onHoverExit?.call();
                }
              : null,
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: widget.onPointerDown == null
                ? null
                : (event) {
                    _downKind = event.kind;
                    if (event.kind != PointerDeviceKind.mouse) return;
                    if ((event.buttons & kPrimaryButton) == 0) return;
                    widget.onPointerDown!();
                  },
            child: RawGestureDetector(
              behavior: HitTestBehavior.opaque,
              gestures: {
                TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                  () => TapGestureRecognizer(debugOwner: this),
                  (recognizer) => recognizer
                    ..onTapDown = ((_) => setState(() => _down = true))
                    ..onTapCancel = (() {
                      _downKind = null;
                      setState(() => _down = false);
                    })
                    ..onTapUp = ((_) => setState(() => _down = false))
                    ..onTap = _handleTap
                    ..onSecondaryTapUp = widget.onSecondary == null
                        ? null
                        : (details) => widget.onSecondary!(details.globalPosition),
                ),
                if (widget.onHold != null)
                  _Hold: GestureRecognizerFactoryWithHandlers<_Hold>(
                    () => _Hold(debugOwner: this),
                    (recognizer) => recognizer.onLongPress = () {
                      HapticFeedback.selectionClick();
                      widget.onHold!(context);
                    },
                  ),
              },
              child: _box(c, hot),
            ),
          ),
        ),
      ),
    );
  }
}

/// 伺服器的圖示（`.server-icon`）：15 的圖示，右下角是狀態點（綠、紅、琥珀，其餘灰），外面一圈會話欄的底色。
class _ServerIcon extends StatelessWidget {
  const _ServerIcon({required this.icon, required this.tone});

  final TapIcon icon;
  final ServerTone tone;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return SizedBox(
      width: 15 * px,
      height: 15 * px,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          TapIconView(icon, size: 15 * px, color: c.fg2),
          Positioned(
            right: -3 * px,
            bottom: -2 * px,
            child: Container(
              width: 7 * px,
              height: 7 * px,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: switch (tone) {
                  ServerTone.online => c.success,
                  ServerTone.offline => c.destructiveFill,
                  ServerTone.denied => c.warning,
                  ServerTone.idle => c.ring,
                },
                border: Border.all(color: c.sidebarBg, width: 1.5 * px),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 後端重啟過（部署了新的後端），還在跑的會話跟著停了：會話欄最上面一塊（`.restart-note`，品牌色薄染），按「全部恢复」
/// 一個一個接著原來的對話重新開（不送任何訊息），不自動開；沒恢復成的換成紅色的原因；按叉這台不再提示這幾個。網頁端
/// Sidebar.tsx 的 RestartNote。排法是三欄（圖示、字、叉），按鈕在字的下面；手機 307 寬，留白 9 4 10 10。
class RestartNote extends StatelessWidget {
  const RestartNote({super.key, required this.prompt});

  final RestartPrompt prompt;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 網頁端的固定 CSS 像素：電腦上乘 desktopPx（整個畫面放大過）。
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final error = prompt.error;
    final accent = error != null ? c.destructive : c.brand;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        margin: EdgeInsets.fromLTRB(8 * px, 4 * px, 8 * px, 10 * px),
        padding: EdgeInsets.fromLTRB(10 * px, 9 * px, 4 * px, 10 * px),
        decoration: BoxDecoration(
          color: error != null ? mix(c.destructive, 0.06, c.bg) : mix(c.brandSoft, 0.7, c.bg),
          border: Border.all(
            color: error != null ? mix(c.destructive, 0.35, c.border) : mix(c.brand, 0.28, c.border),
            width: px,
          ),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 2 * px),
              child: TapIconView(TapIcon.rotateCcw, size: 14 * px, color: accent),
            ),
            SizedBox(width: 8 * px),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (error != null)
                    Text(error, style: TapText.sans(11.6071, height: 17.4107, color: c.destructive))
                  else ...[
                    Text(
                      '执行内核已重启，${prompt.count} 个会话已停止',
                      style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w600, color: c.fg),
                    ),
                    SizedBox(height: 2 * px),
                    Text('接着原来的对话，不发任何消息', style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
                    SizedBox(height: 6 * px),
                    // 自己一個節點：不然名稱併進整塊的說明（「后端重启过…\n全部恢复」），照名稱找不到。
                    Semantics(
                      container: true,
                      child: TapButton(
                        label: prompt.busy ? '正在恢复…' : '全部恢复',
                        small: true,
                        spin: prompt.busy,
                        iconSize: 13 * px,
                        gap: 5 * px,
                        onPressed: prompt.busy ? null : prompt.onRestore,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            SizedBox(width: 8 * px),
            // 叉往上挪 4（`margin-top: -4px`），佔的高度也少 4：只有一行字時，整塊跟網頁端一樣高。
            SizedBox(
              width: 26 * px,
              height: 22 * px,
              child: OverflowBox(
                alignment: Alignment.bottomCenter,
                maxHeight: 26 * px,
                child: _IconButton(
                  icon: TapIcon.x,
                  label: '不再提示',
                  size: 26 * px,
                  glyph: 14 * px,
                  radius: TapSizes.radiusXs * 6 / 5 * px,
                  onTap: prompt.busy ? null : prompt.onDismiss,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 只有圖示的按鈕（`.icon-button`，會話欄的大小：40 見方、圖示 18）：按著時 --muted 的底、--fg 的圖示。
class _IconButton extends StatefulWidget {
  const _IconButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.size = 40,
    this.glyph = 18,
    this.radius,
    this.rotate = 0,
    this.stroke,
    this.pressed = false,
  });

  final TapIcon icon;
  final String label;

  /// 按下的狀態（`aria-pressed`）：淡品牌底、圖示是品牌色（選擇多個會話時的「完成选择」）。
  final bool pressed;

  /// 是 null 時按不下（淡到 0.4，`.icon-button:disabled`）。
  final VoidCallback? onTap;
  final double size;
  final double glyph;
  final double? radius;

  /// 圖示轉幾圈（展開了的箭頭轉 90 度：0.25），轉的時候 150 毫秒。
  final double rotate;

  /// 線寬（箭頭是 2）。
  final double? stroke;

  @override
  State<_IconButton> createState() => _IconButtonState();
}

class _IconButtonState extends State<_IconButton> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = widget.onTap != null;
    // 按著時 --muted 的底、--fg 的圖示（`.icon-button:active`）；按下的開關鍵按著照舊是品牌色。
    Widget glyph(Color ink) => TapIconView(widget.icon, size: widget.glyph, color: ink, stroke: widget.stroke);
    // 自己一個節點：「会话」標題那一列只有這一顆能點，不然名稱併進那一列（「会话\n选择多个会话」）。
    // 鍵盤焦點見 ui/key_focus.dart。
    return FocusTap(
      onTap: widget.onTap,
      radius: widget.radius ?? TapSizes.radiusSm,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: widget.label,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: widget.onTap,
          child: Opacity(
            opacity: enabled ? 1 : 0.4,
            // 主題的掛勾樣式（`[data-part="icon-button"]`）：底、圓角、圖示的顏色。
            child: PartIconBox(
              width: widget.size,
              height: widget.size,
              radius: BorderRadius.circular(widget.radius ?? TapSizes.radiusSm),
              color: widget.pressed ? c.brandSoft : (_down ? c.muted : null),
              ink: widget.pressed ? c.brand : (_down ? c.fg : c.mutedFg),
              active: _down,
              disabled: !enabled,
              builder: (ink) => AnimatedRotation(turns: widget.rotate, duration: TapMotion.fast, child: glyph(ink)),
            ),
          ),
        ),
      ),
    );
  }
}

/// 底部的當前主機資源晶片：那台機器的 CPU 與記憶體，每 10 秒問一次（GET /system/resources）。
class _MachineChip extends StatefulWidget {
  const _MachineChip({required this.space, required this.onTap, this.hostLabel = '本机', this.compact = false});

  final ServerSpace space;
  final VoidCallback onTap;
  final String hostLabel;

  /// 精簡晶片模式：在未讀到數據前也保留可點擊的主機入口。
  final bool compact;

  @override
  State<_MachineChip> createState() => _MachineChipState();
}

class _MachineChipState extends State<_MachineChip> {
  String? _text;
  bool _busy = false;
  var _hover = false;

  /// 停止看該主機的資源（工作區那台每 10 秒讀一次，有人在看才讀）。
  VoidCallback? _unwatch;

  @override
  void initState() {
    super.initState();
    widget.space.machine.addListener(_read);
    _unwatch = widget.space.watchMachine();
    _read();
  }

  @override
  void didUpdateWidget(_MachineChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.space != widget.space) {
      oldWidget.space.machine.removeListener(_read);
      _unwatch?.call();
      _text = null;
      _busy = false;
      widget.space.machine.addListener(_read);
      _unwatch = widget.space.watchMachine();
      _read();
    }
  }

  @override
  void dispose() {
    widget.space.machine.removeListener(_read);
    _unwatch?.call();
    super.dispose();
  }

  void _read() {
    final report = widget.space.machine.value;
    final cpu = report?['cpu'];
    final memory = report?['memory'];
    // 讀不到就先不寫（剛啟動的後端第一次量只回時間）。
    if (cpu is! num || memory is! Map) return;
    final used = (memory['used'] as num) / (memory['total'] as num) * 100;
    // 85 以上換成提醒的顏色（machine.ts 的 MACHINE_HIGH）。
    String percent(num value) => percentText(value.toDouble());
    if (mounted) {
      setState(() {
        _text = 'CPU ${percent(cpu)} · 内存 ${percent(used)}';
        _busy = cpu >= 85 || used >= 85;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final text = _text;
    if (text == null && !widget.compact) return const SizedBox.shrink();
    // `.machine-chip`：手機至少 36 高、左右 8；電腦精簡列 26 高，附 CPU 圖示與 hover 底色。
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final hostLabel = widget.hostLabel;
    final shown = text ?? hostLabel;
    final fg = _busy ? mix(c.warning, 0.75, c.fg) : c.mutedFg;
    final chip = FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * px,
      unit: px,
      child: Semantics(
        button: true,
        label: text == null ? hostLabel : '$hostLabel：$text',
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              height: (widget.compact ? 26 : 36) * px,
              padding: EdgeInsets.symmetric(horizontal: (widget.compact ? 6 : 8) * px),
              decoration: widget.compact
                  ? BoxDecoration(
                      color: _hover ? c.fg.withValues(alpha: 0.06) : null,
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
                    )
                  : null,
              alignment: widget.compact ? Alignment.centerLeft : Alignment.center,
              child: widget.compact
                  ? Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 5 * px,
                      children: [
                        TapIconView(TapIcon.cpu, size: 12 * px, color: fg),
                        Flexible(
                          child: Text(
                            shown,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(
                              10.6786,
                              height: 16.0,
                              letterSpacing: noSpacing,
                              color: fg,
                            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                          ),
                        ),
                      ],
                    )
                  : Text(
                      shown,
                      style: TapText.sans(
                        11.1429,
                        height: 16.7143,
                        color: fg,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
            ),
          ),
        ),
      ),
    );
    if (!widget.compact || Overlay.maybeOf(context) == null) return chip;
    return TitleTip(message: text == null ? '$hostLabel资源与进程占用' : '$hostLabel · $text', child: chip);
  }
}

/// 滑鼠移上去時換樣子的一列（「已隐藏 N 个」）。
class _HoverRow extends StatefulWidget {
  const _HoverRow({required this.onTap, required this.builder});

  final VoidCallback onTap;
  final Widget Function(bool hover) builder;

  @override
  State<_HoverRow> createState() => _HoverRowState();
}

class _HoverRowState extends State<_HoverRow> {
  var _hover = false;
  var _down = false;

  @override
  Widget build(BuildContext context) => FocusTap(
    onTap: widget.onTap,
    radius: TapSizes.radiusSm * (UiScale.touchOf(context) ? 1 : desktopPx),
    onPress: (down) => setState(() => _down = down),
    child: MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _down = true),
        onTapCancel: () => setState(() => _down = false),
        onTapUp: (_) => setState(() => _down = false),
        onTap: widget.onTap,
        child: widget.builder(_hover || _down),
      ),
    ),
  );
}

/// 觸控長按：按住 500ms、手指移動不超過 10 才算（網頁端 longPress.ts 的 HOLD、HOLD_SLOP；在捲清單、往左推回會話欄時
/// 不算）；滑鼠用右鍵。
class _Hold extends LongPressGestureRecognizer {
  _Hold({super.debugOwner})
    : super(supportedDevices: {PointerDeviceKind.touch, PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus});

  @override
  double? get preAcceptSlopTolerance => 10;
}

/// 方案字母（`.nav-plan-letter`）：18 見方（至少），左右留 3，淡品牌色的底、品牌色的粗字。
class _PlanLetter extends StatelessWidget {
  const _PlanLetter(this.letter);

  final String letter;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Container(
      constraints: BoxConstraints(minWidth: 18 * px),
      height: 18 * px,
      padding: EdgeInsets.symmetric(horizontal: 3 * px),
      alignment: Alignment.center,
      decoration: BoxDecoration(color: c.brandSoft, borderRadius: BorderRadius.circular(TapSizes.radiusXs * px)),
      child: Text(
        letter,
        style: TapText.sans(10.6786, height: 14.4161, weight: FontWeight.w600, color: c.brand),
      ),
    );
  }
}

/// 電腦上滑過會話列時右邊浮出的「⋯」（`.nav-more.icon-button.is-small`）：26 見方、會話欄的底色（蓋住時間），滑過時
/// 圖示變深。
class _MoreButton extends StatefulWidget {
  const _MoreButton({required this.label, required this.onTap, this.hover = true, this.surface});

  final String label;
  final VoidCallback onTap;

  /// 滑鼠在這一列上（看得到）。不在時是用鍵盤移進這一列：照網頁端是透明的，用鍵盤移到這一顆才看得到
  /// （`.nav-more:focus-visible { opacity: 1 }`）。
  final bool hover;

  /// 所在列的底色（活躍列為 `c.panelBg`），避免蓋住時間時露出深淺色差。
  final Color? surface;

  @override
  State<_MoreButton> createState() => _MoreButtonState();
}

class _MoreButtonState extends State<_MoreButton> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final base = widget.surface ?? c.bg;
    final radius = TapSizes.radiusXs * 6 / 5 * desktopPx;
    return FocusTap.builder(
      onTap: widget.onTap,
      builder: (context, focused) => Opacity(
        opacity: widget.hover || focused ? 1 : 0,
        child: FocusRing(
          on: focused,
          radius: radius,
          unit: desktopPx,
          child: Semantics(
            container: true,
            button: true,
            label: widget.label,
            onTap: widget.onTap,
            excludeSemantics: true,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (_) => setState(() => _hover = true),
              onExit: (_) => setState(() => _hover = false),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onTap,
                child: Container(
                  width: 26 * desktopPx,
                  height: 26 * desktopPx,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: _hover ? Color.alphaBlend(c.fg.withValues(alpha: 0.07), base) : base,
                    borderRadius: BorderRadius.circular(radius),
                  ),
                  child: TapIconView(TapIcon.ellipsis, size: 14 * desktopPx, color: _hover ? c.fg : c.mutedFg),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 改名的輸入框（`.nav-rename`）：calc(26 * var(--u)) 高、左右留 8、圓角 6，品牌色的框；一出現就拿到焦點、選好全部的字。
/// Enter、離開輸入框（點別的地方）時 [onDone] 拿到字（存不存由呼叫的決定），Esc 時拿到 null（不改）。
class _RenameField extends StatefulWidget {
  const _RenameField({required this.label, required this.initial, required this.onDone});

  final String label;
  final String initial;
  final ValueChanged<String?> onDone;

  @override
  State<_RenameField> createState() => _RenameFieldState();
}

class _RenameFieldState extends State<_RenameField> {
  late final _text = TextEditingController(text: widget.initial)
    ..selection = TextSelection(baseOffset: 0, extentOffset: widget.initial.length);
  late final _focus = FocusNode(onKeyEvent: _key);
  var _done = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      // 離開輸入框（點了別的地方、換了會話）：照現在的字存。
      if (!_focus.hasFocus) _finish(_text.text);
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    _text.dispose();
    super.dispose();
  }

  /// Esc 只取消改名、不往外傳（浮出的會話欄、手機的抽屜不跟著收）；打字選字時的 Esc 是給輸入法的。
  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent || event.logicalKey != LogicalKeyboardKey.escape) return KeyEventResult.ignored;
    if (_text.value.composing.isValid) return KeyEventResult.ignored;
    _finish(null);
    return KeyEventResult.handled;
  }

  void _finish(String? text) {
    if (_done) return;
    _done = true;
    widget.onDone(text);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Semantics(
      label: widget.label,
      textField: true,
      child: Container(
        height: 26 * 13 / 14,
        padding: EdgeInsets.symmetric(horizontal: 7 * px),
        alignment: Alignment.centerLeft,
        decoration: BoxDecoration(
          color: c.bg,
          borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * px),
          border: Border.all(color: c.brand.withValues(alpha: 0.55), width: px),
        ),
        child: CupertinoTextField(
          cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
          controller: _text,
          focusNode: _focus,
          autofocus: true,
          decoration: null,
          padding: EdgeInsets.zero,
          style: TapText.sans(12.5357, height: 18.8036, color: c.fg),
          cursorColor: c.brand,
          autocorrect: false,
          enableSuggestions: platformEnableSuggestions(),
          inputFormatters: [LengthLimitingTextInputFormatter(100)],
          textInputAction: TextInputAction.done,
          // 點了輸入框外面：離開輸入框（照網頁端 input 的 blur，存起來）。
          onTapOutside: (_) => _focus.unfocus(),
          onSubmitted: (_) => _focus.unfocus(),
        ),
      ),
    );
  }
}

/// 「接着之前的对话」的標題（`.nav-label-toggle`）：箭頭（展開時轉 90 度）、History 圖示、字與有幾段；觸控時至少 36 高。
/// 滑鼠移上去時淡灰的底、字深一點。
class _RecentToggle extends StatefulWidget {
  const _RecentToggle({required this.open, required this.count, required this.onTap});

  final bool open;
  final int count;
  final VoidCallback onTap;

  @override
  State<_RecentToggle> createState() => _RecentToggleState();
}

class _RecentToggleState extends State<_RecentToggle> {
  var _hover = false;
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final hot = _hover || _down;
    // 這顆按鈕在標題（`h3.nav-label`）裡：字體、字重、字色照主題寫給標題的（`font: inherit`、`color: inherit`；按鈕的字距與
    // 大小寫照瀏覽器不繼承）；滑過的字色照核心的。
    final label = PartScope.resolve(context, [const PartNode('nav-label')]);
    final color = hot ? c.fg2 : (label.textColor(inherited: c.mutedFg) ?? c.mutedFg);
    var style = TapText.sans(11.1429, height: 16.7143, weight: label.fontWeight ?? FontWeight.w500, color: color);
    if (label.fontFamily case final family?) {
      final face = partFace(family);
      if (face != null) style = style.copyWith(fontFamily: face.family, fontFamilyFallback: face.fallback);
    }
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * 7 / 8 * px,
      unit: px,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        expanded: widget.open,
        label: '接着之前的对话 ${widget.count}',
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: touch ? null : (_) => setState(() => _hover = true),
          onExit: touch ? null : (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => setState(() => _down = true),
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.onTap,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 6 * px),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: hot ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * px),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6 * px,
                children: [
                  AnimatedRotation(
                    turns: widget.open ? 0.25 : 0,
                    duration: TapMotion.fast,
                    child: TapIconView(TapIcon.chevronRight, size: 12 * px, stroke: 2, color: c.mutedFg),
                  ),
                  TapIconView(TapIcon.history, size: 12 * px, stroke: 2, color: c.mutedFg),
                  Text('接着之前的对话', style: style),
                  Opacity(
                    opacity: 0.8,
                    child: Text(
                      '${widget.count}',
                      style: style.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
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

/// 正在看的那一列（`.nav-row[aria-current="page"]`）：畫出來時把自己登記在 [rows]，拿掉或不再是正在看的就移除；
/// 會話欄照它把那一列捲進看得到的地方。
class _ActiveMark extends StatefulWidget {
  const _ActiveMark({required this.active, required this.rows, required this.child});

  final bool active;
  final Set<BuildContext> rows;
  final Widget child;

  @override
  State<_ActiveMark> createState() => _ActiveMarkState();
}

class _ActiveMarkState extends State<_ActiveMark> {
  @override
  void initState() {
    super.initState();
    if (widget.active) widget.rows.add(context);
  }

  @override
  void didUpdateWidget(_ActiveMark old) {
    super.didUpdateWidget(old);
    if (old.rows != widget.rows) old.rows.remove(context);
    widget.active ? widget.rows.add(context) : widget.rows.remove(context);
  }

  @override
  void dispose() {
    widget.rows.remove(context);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 平常透明、[shown] 時看得到的小按鈕（資料夾那一列右邊的幾顆）：用鍵盤移到它時也看得到（網頁端 opacity 0 的按鈕在
/// `:focus-visible` 時是 1）。
class _RevealOnFocus extends StatefulWidget {
  const _RevealOnFocus({required this.shown, required this.child});

  final bool shown;
  final Widget child;

  @override
  State<_RevealOnFocus> createState() => _RevealOnFocusState();
}

class _RevealOnFocusState extends State<_RevealOnFocus> {
  var _focused = false;

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    includeSemantics: false,
    onFocusChange: (inside) => setState(() => _focused = inside),
    child: ValueListenableBuilder<bool>(
      valueListenable: KeyModality.instance.keyboard,
      builder: (context, keyboard, child) =>
          Opacity(opacity: widget.shown || (_focused && keyboard) ? 1 : 0, child: child),
      child: widget.child,
    ),
  );
}

/// 電腦上懸停會話列時浮出的情境微鍵（未讀→已讀、已結束→隱藏、其餘→置頂），與 [_MoreButton] 並排呈現。
class _QuickMicroButton extends StatefulWidget {
  const _QuickMicroButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.hover = true,
    this.surface,
  });

  final TapIcon icon;
  final String label;
  final VoidCallback onTap;
  final bool hover;
  final Color? surface;

  @override
  State<_QuickMicroButton> createState() => _QuickMicroButtonState();
}

class _QuickMicroButtonState extends State<_QuickMicroButton> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final base = widget.surface ?? c.sidebarBg;
    final radius = TapSizes.radiusXs * 6 / 5 * desktopPx;
    final btn = FocusTap.builder(
      onTap: widget.onTap,
      builder: (context, focused) => Opacity(
        opacity: widget.hover || focused ? 1 : 0,
        child: FocusRing(
          on: focused,
          radius: radius,
          unit: desktopPx,
          child: Semantics(
            container: true,
            button: true,
            label: widget.label,
            onTap: widget.onTap,
            excludeSemantics: true,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (_) => setState(() => _hover = true),
              onExit: (_) => setState(() => _hover = false),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onTap,
                child: Container(
                  width: 26 * desktopPx,
                  height: 26 * desktopPx,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: _hover ? Color.alphaBlend(c.fg.withValues(alpha: 0.07), base) : base,
                    borderRadius: BorderRadius.circular(radius),
                  ),
                  child: TapIconView(widget.icon, size: 13.5 * desktopPx, color: _hover ? c.fg : c.mutedFg),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (Overlay.maybeOf(context) == null) return btn;
    return TitleTip(message: widget.label, child: btn);
  }
}

/// 登記每一列的 BuildContext，供「在侧栏中定位」精準捲動至指定會話列。
class _RowLocator extends StatefulWidget {
  const _RowLocator({required this.id, required this.registry, required this.child});

  final String id;
  final Map<String, BuildContext> registry;
  final Widget child;

  @override
  State<_RowLocator> createState() => _RowLocatorState();
}

class _RowLocatorState extends State<_RowLocator> {
  @override
  void initState() {
    super.initState();
    widget.registry[widget.id] = context;
  }

  @override
  void didUpdateWidget(_RowLocator old) {
    super.didUpdateWidget(old);
    if (old.id != widget.id || old.registry != widget.registry) {
      if (old.registry[old.id] == context) old.registry.remove(old.id);
      widget.registry[widget.id] = context;
    }
  }

  @override
  void dispose() {
    if (widget.registry[widget.id] == context) widget.registry.remove(widget.id);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
