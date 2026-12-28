// 工作區：手機上會話佔滿畫面，會話欄是左邊的抽屜；電腦上會話欄固定在左邊（desktop_shell.dart）。對應 web/src/App.tsx 的 Workspace：
// - 進來時回到上次看的會話；不在了（或沒有記著）就打開最近有動靜、還在跑的會話；都沒有時是新會話的首頁。
// - 換會話時收起抽屜、記住它。
// - 手機上左右滑頂欄的標題換到會話欄裡相鄰的會話（App.tsx 的 topbarNav）。
// - 新的執行接替了舊的（恢復、重新連接；別的裝置做的也算）：正在看的換到最新的那一個，重新連接換好了提示一聲
//   （lib/logic/succession.dart）。
// - 後端重啟停掉的會話：會話欄頂上一塊提示與「全部恢复」，那幾個會話的結束卡片多一顆「全部恢复（N 个）」
//   （lib/state/restarts.dart）。
// - 電腦上中間欄頂端是會話的標籤（session_tabs.dart）：換到一個會話就替它開標籤（放在剛才看的右邊，最多 8 個），開著
//   標籤、最近看過的 3 個保持掛載；關掉標籤只是不再顯示，CLI 繼續跑；刪掉、隱藏的會話不再有標籤，被接替的原地換成新的；
//   標籤記在偏好裡，上次全部關掉的話打開時留在新會話的首頁（網頁端 App.tsx 的 tabs）。
// - 點通知打開的 App 網址（tapcode://，state/app_links.dart）：照網址找出記住的那台伺服器，必要時換過去，再打開那個會話；
//   找不到伺服器或會話時提示（_followLink）。
// - 網頁版的網址跟著正在看的會話（`#/s/<會話>`，state/browser_route.dart）：電腦上點選的換會話新增一筆瀏覽紀錄，自動改選的取代；
//   上一頁、下一頁、點推送通知經同一套（_followLink）換過去。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, visibleForTesting;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../platform/gesture_exclusion.dart' show AndroidSidebarGestureExclusion;
import '../platform/local_service.dart';
import '../platform/platform.dart' show isWebApp;
import '../platform/window_chrome.dart';
import 'local_service.dart';

import '../api/events.dart' show Link;
import '../state/servers.dart' show directConnect;
import '../ui/controls.dart' show TapButton, TapTextButton;
import '../ui/agent_pages.dart' show DocCard;
import '../ui/icon.dart';
import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import '../ui/notch_frame.dart' show NotchPage;
import '../ui/theme_surface.dart' show AppSurface;
import 'add_project_page.dart';
import 'server_switch.dart';
import '../api/models.dart' show Session;
import '../cli/index.dart' show clis;
import '../logic/agent_kinds.dart' show hasTranscript;
import '../logic/composer.dart' show pillsOf;
import '../logic/dispatch.dart' show canUpgradeToTeam;
import '../logic/format.dart' show SessionState, isSessionBusy, sessionState;
import '../logic/app_link.dart';
import '../logic/page_route.dart';
import '../logic/compat.dart';
import '../logic/client_update.dart' show updatedText;
import '../logic/memory_guard.dart' show MemoryGuardInAppNotifier, MemoryGuardIncident, memoryGuardInAppNotice;
import '../logic/new_session.dart' show basename, resumeArgs;
import '../logic/pool.dart' show PoolReplica;
import '../logic/seen.dart' show needsYou;
import '../logic/session_keys.dart';
import '../logic/session_list.dart' show blankSession, latestOf;
import '../logic/session_order.dart';
import '../logic/settings_nav.dart' show SectionId;
import '../logic/tab_overview.dart' show replaceTabInPiles, sanitizeTabPiles, shouldCompleteTopbarPullOpen;
import '../logic/status_overview.dart'
    show
        AttentionTarget,
        FallbackTeamAttentionTarget,
        SessionAttentionTarget,
        TeamAttentionTarget,
        nextAttentionTarget,
        teamWaitingCount,
        waitingSessions;
import '../logic/succession.dart';
import '../logic/tabs.dart';
import '../logic/team.dart';
import '../logic/team_session.dart' show fallbackTeamGroups;
import '../logic/title.dart' show displayTitle, memberTitle;
import '../logic/title_swipe.dart';
import '../logic/worktree.dart' show WorktreeKind;
import '../plugins/host.dart' show PluginHost;
import '../state/app_links.dart';
import '../state/draft_store.dart' show newSessionDraft;
import '../state/notice_feeds.dart' show nativeClientPlatform, ownClientVersion, updateFeedOf;
import '../state/browser_route.dart';
import '../state/client_memory.dart';
import '../state/client_update.dart';
import '../state/prefs.dart';
import '../state/restarts.dart';
import '../state/session_digest.dart' show SessionDigests;
import '../state/session_handles.dart';
import '../state/session_ops.dart';
import '../state/session_requests.dart';
import '../state/teams.dart' show teamSpaceFor, upgradeSessionToTeam;
import '../state/themes.dart' show seeHarness;
import '../state/transcript_snapshot_cache.dart';
import '../state/workspace.dart';
import '../ui/context_menu.dart' show contextMenuOpen;
import '../ui/menu_focus.dart' show MenuFocus;
import '../ui/drawer.dart';
import '../ui/float_portal.dart' show RouteBackScope;
import '../ui/git_notice.dart';
import '../ui/toast.dart';
import '../ui/ui_scale.dart';
import 'new_draft.dart';
import 'new_session.dart';
import 'settings/plugin_pages.dart' show activePageMetas;
import 'settings/settings.dart';
import 'settings/update_page.dart' show showStandaloneClientUpdateSheet;
import 'session/image_markup.dart' show MarkupRefused;
import 'session/session_screen.dart';
import 'session/swipe_title.dart';
import 'session/terminal_view.dart' show TerminalStage;
import 'automations_page.dart';
import 'compare_sheet.dart';
import 'desktop_shell.dart';
import 'hidden_sessions.dart';
import 'machine_sheet.dart';
import 'palette.dart';
import 'row_browse.dart';
import 'search_sheet.dart';
import 'self_annotate.dart';
import 'session_manage.dart';
import 'session_tabs.dart';
import 'sidebar.dart';
import 'sidebar_rail.dart';
import 'tab_overview.dart';
import 'team/team_create_sheet.dart';
import 'team/team_lead.dart' show TeamLeadSetup;
import 'team/team_page.dart';
import 'usage_sheet.dart';
import 'worktree_sheets.dart';

export '../state/client_memory.dart' show mountedSessionLimit;

class WorkspacePage extends StatefulWidget {
  const WorkspacePage({super.key, required this.workspace, required this.prefs});

  /// 測試覆寫 Android 根頁面連續兩次返回觸發的退出動作（正式環境呼叫 `SystemNavigator.pop`）。
  @visibleForTesting
  static VoidCallback? debugOnAndroidSystemPop;

  final Workspace workspace;
  final Prefs prefs;

  @override
  State<WorkspacePage> createState() => _WorkspacePageState();
}

class _WorkspacePageState extends State<WorkspacePage> with WidgetsBindingObserver {
  String? _active;
  String? _activeTeam;

  /// 電腦上按住會話欄的記號上下滑時翻看到哪一個會話（pages/row_browse.dart）。
  final RowBrowse _browse = RowBrowse(null);
  late final BrowseDigests _browseDigests = (
    changes: SessionDigests.instance,
    of: SessionDigests.instance.digestOf,
    request: (session) {
      final space = widget.workspace.spaceOf(session.id);
      if (space != null) SessionDigests.instance.request(session, space);
    },
  );
  var _drawer = false;

  /// App 在前景（會話的「设备」照它寫正在看，不在前景時後端才推送系統通知）。
  var _foreground = true;

  /// 視窗仍在螢幕上（包含切到 Finder 拖檔、並排看其他視窗或網頁失焦的 `inactive`；隱藏或退到背景時為 false）。
  var _onScreen = true;

  /// 打開過的會話（會話欄那道短線；手機與電腦最多保持掛載 3 個最近看過的會話畫面）。
  final _opened = <String>[];

  /// 電腦上的標籤（開著哪些會話、排在哪裡），記在偏好裡。
  late TabState _tabs;

  /// 剛才看的會話（不算新會話的首頁）：新標籤放在它右邊。
  String? _previous;

  /// 手機版（會話欄是抽屜，沒有標籤）；照畫面寬度，第一次在 didChangeDependencies 決定。
  bool? _mobile;

  /// 標籤列：換會話時跟著搬到看著的那一頁（拖動、捲動、浮起的底色都接著）。
  final _tabsKey = GlobalKey(debugLabel: 'tabs');

  /// 側欄控制器鍵：支援頁籤右鍵「在侧栏中定位」與「重命名」。
  final _sidebarKey = GlobalKey<SidebarState>(debugLabel: 'sidebar');

  /// 最近關閉的頁籤堆疊（供 Alt+Shift+T 還原）。
  final _closedTabs = <String>[];

  /// 「搜索所有对话」工作區記憶（保留上次關鍵詞與篩選條件）。
  final _searchMemory = SearchMemory();

  /// 定時任務待看數（由側欄回報，同步至窄軌道角標）。
  var _inboxCount = 0;

  /// 最近打開的會話（新的在前）：「搜索会话与操作」的會話照它排（網頁端 useRecentSessions；這裡只記在記憶體裡）。
  var _recent = <String>[];
  var _restored = false;

  /// 使用者自己打開了新會話的首頁：不自動改選別的會話（網頁端 App.tsx 的 parked）。
  var _parked = false;

  /// 新會話的第一句話（關掉首頁再打開還在）。
  final _draftText = TextEditingController();

  /// 新會話草稿完整配置（切換去其他會話看一眼再回來完整保留，送出或關閉後清空）。
  final _draftConfig = DraftConfig();

  /// 正在背景自動清理的空白會話 ID，避免重複送出刪除請求。
  final _cleaningBlank = <String>{};

  /// 遞增時通知首頁輸入框取得焦點（例如從「添加项目」點「在此项目开始会话」返回）。
  var _draftFocusToken = 0;

  /// 標籤頁總覽是否打開，以及手機頂欄下拉中的即時展開進度。
  var _tabOverviewOpen = false;
  double? _tabOverviewPull;

  /// 會話欄收起的資料夾、展開了「已结束」的資料夾：會話欄與頂欄的左右滑換會話共用（照看得到的列走），並持久化至 [Prefs]。
  final NavFolds _folds = (collapsed: <String>{}, endedOpen: <String>{});

  /// 誰接替了誰：這台按的重新連接、提示過的（網頁端 App.tsx 的 reconnected、announced）。
  final _succession = Succession();

  /// 後端重啟停掉的會話：會話欄頂上的提示與「已中断」畫面的「全部恢复」共用（state/restarts.dart）。
  late final _restarts = Restarts(widget.prefs);

  /// 其他會話收到即時記憶體保護事故時的頁內提示去重器。
  final _memoryGuardNotifier = MemoryGuardInAppNotifier();

  /// Android 根頁面防誤退：首次未命中排除區的系統返回時間與提示收起函式（2 秒內再按一次才退回桌面）。
  DateTime? _lastRootBackAt;
  VoidCallback? _dismissExitToast;

  void _clearRootBackPrompt() {
    _lastRootBackAt = null;
    _dismissExitToast?.call();
    _dismissExitToast = null;
  }

  void _onAndroidRootBack() {
    final now = clock.now();
    final last = _lastRootBackAt;
    if (last != null && now.difference(last) <= const Duration(seconds: 2)) {
      _clearRootBackPrompt();
      final custom = WorkspacePage.debugOnAndroidSystemPop;
      if (custom != null) {
        custom();
      } else {
        unawaited(SystemNavigator.pop());
      }
      return;
    }
    _lastRootBackAt = now;
    _dismissExitToast?.call();
    _dismissExitToast = showToast(context, '再按一次退出应用', duration: const Duration(seconds: 2));
  }

  @override
  void initState() {
    super.initState();
    widget.workspace.beforeRootChange = _unmountRoot;
    if (widget.workspace.switchError case final error?) {
      widget.workspace.switchError = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) showGitNotice(context, error);
      });
    }
    final current = widget.workspace.servers.active;
    if (current != null) {
      widget.prefs.useWorkspace(current.id, migrate: current.id == widget.workspace.servers.list.first.id);
    }
    _folds.collapsed.addAll(widget.prefs.sidebarCollapsed);
    _folds.endedOpen.addAll(widget.prefs.endedOpen);
    _tabs = widget.prefs.tabs;
    // 新會話首頁的第一句話跟各會話的草稿一樣存在這台（網頁端 App.tsx 的 loadDraft('new')、changeDraftText）。
    _draftText.text = widget.prefs.drafts.text(newSessionDraft);
    // 存著寫到一半的第一句話：電腦上一打開就有「新会话」標籤（網頁端一載入草稿就照它算）。
    _drafting = _draftText.text.trim().isNotEmpty;
    _draftText.addListener(_saveDraftText);
    WidgetsBinding.instance.addObserver(this);
    ClientMemoryRegistry.instance.attachWorkspace(
      widget.workspace,
      openTabs: () => _tabs.ids.length,
      mountedIds: () => _opened.length,
      mountedTabIds: () => List<String>.unmodifiable(_opened),
    );
    widget.workspace.addListener(_pick);
    widget.workspace.memoryGuardLive.addListener(_onMemoryGuardLive);
    AppLinks.instance.addListener(_linkArrived);
    BrowserRoute.instance.onHome = _routeHome;
    // 網頁版剛為了部署的新版自己重新載入：本機的資訊讀到了就提示「已更新到 …」（網頁端 App.tsx 的 takeUpdated）。
    _updated = ClientUpdate.instance.takeUpdated();
    _draftText.addListener(_draftChanged);
    FocusManager.instance.addEarlyKeyEventHandler(_keys);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final mobile = UiScale.mobileOf(context);
    final first = _mobile == null;
    if (mobile == _mobile) return;
    _mobile = mobile;
    if (first) {
      // 上次把標籤全部關掉了：電腦上留在新會話的首頁，不自動打開會話（網頁端的 tabsParked）。
      if (!mobile && widget.prefs.tabsParked) _parked = true;
      _pick();
    } else if (!mobile && _active != null) {
      // 從手機版變成電腦版（視窗拉寬）：正在看的會話開一個標籤。
      _openTabFor(_active!);
    }
  }

  void _saveDraftText() => widget.prefs.drafts.change(newSessionDraft, _draftConfig.withoutStagedRefs(_draftText.text));

  void _saveFolds() {
    widget.prefs.sidebarCollapsed = {..._folds.collapsed};
    widget.prefs.endedOpen = {..._folds.endedOpen};
  }

  /// 切換離開未發送過任何訊息且無草稿的空白會話時，靜默自動清理避免殘留。
  void _maybeCleanupBlank(String? leavingId, {String? enteringId}) {
    if (leavingId == null || leavingId == enteringId || _cleaningBlank.contains(leavingId)) return;
    final session = widget.workspace.session(leavingId);
    if (session == null || !blankSession(session)) return;
    if (widget.workspace.teamInfoOfSession(leavingId) != null) return;
    if (widget.prefs.drafts.text(leavingId).trim().isNotEmpty) return;
    _cleaningBlank.add(leavingId);
    unawaited(_cleanupBlankSession(session));
  }

  Future<void> _cleanupBlankSession(Session session) async {
    try {
      await SessionOps(widget.workspace).remove(session);
      for (final space in widget.workspace.spaces) {
        TranscriptSnapshotCache.shared.evictSession(space, session.id);
      }
      if (!mounted) return;
      setState(() {
        _opened.remove(session.id);
        if (_tabs.ids.contains(session.id)) _setTabs(closeTabs(_tabs, [session.id]).state);
      });
    } catch (_) {
      // 靜默忽略：後端可能已移除或暫時離線。
    } finally {
      _cleaningBlank.remove(session.id);
    }
  }

  Future<void> _unmountRoot() {
    TranscriptSnapshotCache.shared.clear();
    // 主頁切換前收起設定與其子頁，避免保留仍指向舊根的控制器。
    final navigator = Navigator.of(context);
    final routes = <Route<dynamic>>[];
    navigator.popUntil((route) {
      if (route.isFirst) return true;
      routes.add(route);
      return true;
    });
    while (routes.isNotEmpty) {
      navigator.removeRoute(routes.removeLast());
      navigator.popUntil((route) {
        if (!route.isFirst) routes.add(route);
        return true;
      });
    }
    return WidgetsBinding.instance.endOfFrame;
  }

  Future<void> _switchServer() async {
    final servers = widget.workspace.servers;
    final previous = servers.active;
    final selected = await showServerSwitch(context, servers, link: widget.workspace.spaces.firstOrNull?.link);
    if (selected == null || !mounted) return;
    FocusManager.instance.primaryFocus?.unfocus();
    widget.prefs.drafts.flush();
    setState(() => _drawer = false);
    try {
      await widget.workspace.switchTo(
        selected.id,
        unmount: () async {
          // 切換中的畫面先排完，所有 SessionScreen.dispose 關掉串流與背景補齊，再連下一台。
          await WidgetsBinding.instance.endOfFrame;
        },
      );
      _searchMemory
        ..machine = null
        ..project = null;
      if (mounted && previous != null && previous.id != selected.id) {
        showToast(
          context,
          '已切换到「${selected.name}」',
          note: '草稿与登录凭据已保留',
          action: (label: '撤销', run: () => unawaited(widget.workspace.switchTo(previous.id))),
          close: '关闭提示',
        );
      }
    } catch (error) {
      if (mounted) showGitNotice(context, '切换失败：$error');
    }
  }

  @override
  void dispose() {
    _browse.dispose();
    _dismissExitToast?.call();
    _dismissExitToast = null;
    ClientMemoryRegistry.instance.detachWorkspace(widget.workspace);
    WidgetsBinding.instance.removeObserver(this);
    if (widget.workspace.beforeRootChange == _unmountRoot) widget.workspace.beforeRootChange = null;
    widget.workspace.removeListener(_pick);
    widget.workspace.memoryGuardLive.removeListener(_onMemoryGuardLive);
    AppLinks.instance.removeListener(_linkArrived);
    if (BrowserRoute.instance.onHome == _routeHome) BrowserRoute.instance.onHome = null;
    FocusManager.instance.removeEarlyKeyEventHandler(_keys);
    _draftText.removeListener(_draftChanged);
    _draftText.removeListener(_saveDraftText);
    _draftText.dispose();
    _draftConfig.reset();
    _restarts.dispose();
    super.dispose();
  }

  /// 首頁的第一句話從空的變成有字（或反過來）：電腦上「新会话」標籤跟著出現、收掉（寫了字之後看別的會話也留著）。
  var _drafting = false;
  void _draftChanged() {
    final drafting = _draftText.text.trim().isNotEmpty;
    if (drafting != _drafting && mounted) setState(() => _drafting = drafting);
  }

  /// 換掉標籤：記在偏好裡。等這一輪做完再存（偏好一變整個 App 重畫，不能在排版的途中通知上層）。
  void _setTabs(TabState next) {
    if (next == _tabs) return;
    _tabs = next;
    final server = widget.workspace.servers.active?.id;
    scheduleMicrotask(() {
      if (mounted && widget.workspace.servers.active?.id == server) widget.prefs.tabs = _tabs;
    });
  }

  /// 會話清單變了：刪掉或隱藏的會話不再有標籤（正在看的那個等清單推過來，先留著）；被接替的原地換成新的。其他
  /// 伺服器的會話要等那台的清單到了（或確定連不上）才算不在了。
  void _syncTabs() {
    if (_mobile == null || !widget.workspace.settled) return;
    final sessions = widget.workspace.sessions;
    final known = {for (final session in sessions) session.id: session};
    var next = pruneTabs(_tabs, (id) => id == _active || (known.containsKey(id) && known[id]!.hiddenAt == null));
    var piles = widget.prefs.tabPiles;
    for (final id in [...next.ids]) {
      final latest = latestOf(sessions, id);
      if (latest != null && latest.id != id) {
        next = replaceTab(next, id, latest.id);
        piles = replaceTabInPiles(piles, id, latest.id);
      }
    }
    piles = sanitizeTabPiles(piles, next.ids);
    if (piles != widget.prefs.tabPiles) {
      final server = widget.workspace.servers.active?.id;
      scheduleMicrotask(() {
        if (mounted && widget.workspace.servers.active?.id == server) widget.prefs.tabPiles = piles;
      });
    }
    if (next != _tabs) setState(() => _setTabs(next));
  }

  @override
  void didHaveMemoryPressure() {
    _draftConfig.pruneUnreferenced(_draftText.text);
    TranscriptSnapshotCache.shared.clear();
    ClientMemoryRegistry.instance.handleMemoryPressure();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 回到前景：告訴後端在眼前（不推送系統通知），順便確認連線還活著；到背景或失焦時說不在眼前。
    // 視窗僅失焦（inactive，例如從 Finder 拖檔或並排視窗）時畫面仍在螢幕上，保留拖放收件與底部狀態列訂閱。
    final foreground = state == AppLifecycleState.resumed;
    final onScreen = switch (state) {
      AppLifecycleState.hidden || AppLifecycleState.paused || AppLifecycleState.detached => false,
      _ => true,
    };
    widget.workspace.foreground(foreground, viewing: _active ?? '');
    if (foreground != _foreground || onScreen != _onScreen) {
      setState(() {
        _foreground = foreground;
        _onScreen = onScreen;
      });
    }
  }

  void _onMemoryGuardLive() {
    if (!mounted || !_foreground) return;
    final event = widget.workspace.memoryGuardLive.value;
    if (event == null) return;
    final incident = event.incident;
    final routeCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    final viewingSameSession =
        routeCurrent &&
        _openSettings == null &&
        _activeTeam == null &&
        incident.sessionId != null &&
        _active == incident.sessionId;
    if (!_memoryGuardNotifier.shouldNotify(incident, viewingSameSession: viewingSameSession)) {
      return;
    }
    _showMemoryGuardToast(incident);
  }

  void _showMemoryGuardToast(MemoryGuardIncident incident) {
    final sid = incident.sessionId;
    final session = sid == null ? null : widget.workspace.session(sid);
    final sessionName = session != null
        ? ((session.name ?? '').trim().isNotEmpty ? session.name!.trim() : session.title)
        : incident.sessionTitle;
    final notice = memoryGuardInAppNotice(incident, sessionName: sessionName);
    void openTarget() {
      if (!mounted || sid == null) return;
      // 若開著設定頁或其他覆蓋路由，先收起回到工作區，再切換會話並捲到事故卡片。
      Navigator.of(context).popUntil((route) => route.isFirst);
      SessionRequests.instance.requestMemoryGuard(sid, incident.incidentId);
      _select(sid);
    }

    showToast(
      context,
      notice.title,
      note: notice.note,
      duration: const Duration(seconds: 8),
      onTap: sid == null ? null : openTarget,
      action: sid == null ? null : (label: '查看', run: openTarget),
      close: '关闭提示',
      toastKey: ValueKey('memory-guard-toast:${incident.incidentId}'),
    );
  }

  /// 決定打開哪個會話（網頁端 App.tsx 512–560 行）。
  void _pick() {
    final workspace = widget.workspace;
    // 還不知道是手機版還是電腦版（didChangeDependencies 之前）。
    if (_mobile == null) return;
    // 點通知打開的網址先照它打開那個會話；還在找時不自動打開上次看的。
    if (_followLink()) return;
    // 各台都有了清單、或已經知道連不上（連上的其他伺服器連不上時不必等它）。
    if (!workspace.settled) return;
    _syncTabs();
    final sessions = workspace.sessions;
    if (!_restored) {
      _restored = true;
      final last = widget.prefs.lastSession;
      if (!_parked && last != null && sessions.any((session) => session.id == last)) {
        _select(last, replace: true);
        return;
      }
    }
    if (_follow()) return;
    if (_active != null && sessions.any((session) => session.id == _active)) return;
    if (_active == null && _parked) return;
    // 正在看團隊頁：不自動打開別的會話（避免送出第一條需求、統籌剛啟動時畫面自動跳離團隊頁）。
    if (_activeTeam != null) return;
    final running = [
      for (final session in sessions)
        if (session.running && session.hiddenAt == null) session,
    ]..sort((a, b) => lastActive(b) - lastActive(a));
    if (running.isNotEmpty) {
      _select(running.first.id, replace: true);
    } else if (_active != null) {
      setState(() => _active = null);
    }
  }

  /// 收到新的網址（App 已開著時點了通知）。
  void _linkArrived() {
    if (mounted) _followLink();
  }

  /// 為了網址換伺服器的那一次已經排下去（這一頁之後換成那台的工作區頁）。
  var _linkSwitching = false;

  /// 點通知打開的 App 網址（`tapcode://session/<會話>?server=<backendId>`，見 logic/app_link.dart）：目前的工作區（根伺服器與它的
  /// 中轉）裡有那個會話就打開；不在這台時換到網址寫的那台（跟「切换服务器」確認之後同一套），換好的工作區頁接著找；找不到伺服器
  /// 或會話時提示。網址還在等清單、在切換時傳回 true（不自動打開上次看的會話）。
  bool _followLink() {
    final links = AppLinks.instance;
    if (links.invalid) {
      links.shownInvalid();
      _notice('无法打开该链接', '链接格式有误。');
    }
    final link = links.pending;
    if (link == null) return false;
    final workspace = widget.workspace;
    if (_mobile == null || _linkSwitching || workspace.switching) return true;
    final servers = workspace.servers;
    final active = servers.active?.id;
    final pool = link.pool;
    // 共享資料夾：它所在的那台就是目前的根（relay 是 null），或是連得上的中轉。
    final poolSpace = pool == null || !workspace.settled
        ? null
        : workspace.spaces
              .where(
                (space) =>
                    space.link != Link.offline &&
                    (space.relay == null ? active : space.remote?.backendId ?? space.info?.backendId) == pool.server,
              )
              .firstOrNull;
    // 「共享文件夹」能不能開要看那台的功能旗標：讀到之前等著。
    if (poolSpace != null && poolSpace.info == null && poolSpace.infoError == null) return true;
    final step = nextLinkStep(
      link,
      saved: [for (final server in servers.list) server.id],
      active: active,
      found: pool != null ? poolSpace != null : workspace.session(link.session!) != null,
      settled: workspace.settled,
      tried: links.tried,
    );
    switch (step) {
      case LinkWait():
        return true;
      case LinkOpen():
        links.done();
        if (pool != null) {
          unawaited(_openLinkedPool(pool, poolSpace!.relay));
          // 詳情蓋在上面，底下照常打開上次看的會話。
          return false;
        }
        _openLinked(link.session!, result: link.result);
        return true;
      case LinkSwitch(:final server):
        links.switched(server, active);
        _linkSwitching = true;
        // 不在排版的途中換：切換一開始就通知外層改畫「正在切换服务器…」。
        scheduleMicrotask(() => _switchForLink(server));
        return true;
      case LinkMissingSession():
        links.done();
        if (pool != null) {
          _notice('无法打开该共享文件夹', '当前无法连接它所在的服务器。');
        } else {
          _notice('无法打开该会话', '未找到该会话，可能已删除。');
        }
        return false;
      case LinkMissingServer():
        links.done();
        _notice(
          pool != null ? '无法打开该共享文件夹' : '无法打开该会话',
          '此设备未保存${pool != null ? '它' : '该会话'}所在的服务器。可在「设置 → 本设备 → 已保存的服务器」添加直接连接。',
        );
        return false;
      case LinkDrop():
        links.done();
        return false;
    }
  }

  /// 打開網址說的會話：蓋在上面的頁（設定、管理会话、選單）先收起，會話才看得到；不再自動打開上次看的。[result] 時直接看最後
  /// 一輪的交付卡（網頁版點推送「这一轮完成了」）。
  void _openLinked(String id, {bool result = false}) {
    _restored = true;
    if (result) SessionRequests.instance.requestPanel(id, PanelRequest.result);
    if (Navigator.of(context).canPop()) {
      if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
        unawaited(_unmountRoot());
      } else {
        SchedulerBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_unmountRoot());
        });
      }
    }
    _select(id);
  }

  /// 打開網址說的共享資料夾：蓋在上面的頁先收起，再打開設定裡它的詳情；[relay] 是它在哪一台中轉（null 是目前的根）。
  Future<void> _openLinkedPool(PoolRoute pool, String? relay) async {
    if (SchedulerBinding.instance.schedulerPhase != SchedulerPhase.idle) await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    if (Navigator.of(context).canPop()) await _unmountRoot();
    if (!mounted) return;
    _settings(
      section: SectionId.sharedFolders,
      viewed: relay,
      poolReplicaId: pool.replica ? pool.id : null,
      // 通知說停止寫回時，要處理的就是那個衝突：直接到處理頁。
      poolShare: pool.replica ? null : (id: pool.id, name: '', conflict: true),
    );
  }

  /// 為了網址換到那台：草稿先存好、收起抽屜，再由工作區先卸載會話（收起蓋著的頁，見 [_unmountRoot]）、關掉連線，連上那台。換好
  /// 之後是那台的工作區頁，由它接著找那個會話；失敗時原因記在 Workspace.switchError，重建的工作區頁會提示。
  Future<void> _switchForLink(String server) async {
    if (!mounted) return;
    FocusManager.instance.primaryFocus?.unfocus();
    widget.prefs.drafts.flush();
    setState(() => _drawer = false);
    try {
      await widget.workspace.switchTo(server);
    } catch (_) {
      // 已記在 switchError。
    } finally {
      // 沒有換成（例如另一次切換正在進行）：這一頁還在，照目前的狀況再看一次。
      if (mounted) {
        _linkSwitching = false;
        _followLink();
      }
    }
  }

  /// 網址打不開時的提示（右邊「×」）；正在排版、繪製時等這一格畫完再放。
  void _notice(String title, String note) {
    void show() {
      if (mounted) showToast(context, title, note: note, close: '关闭提示');
    }

    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
      show();
    } else {
      SchedulerBinding.instance.addPostFrameCallback((_) => show());
    }
  }

  /// 網頁版剛為了部署的新版自己重新載入，還沒提示。
  var _updated = false;

  /// 網頁版：下一次改網址時新增一筆瀏覽紀錄（電腦上使用者點選的換會話，見 [_syncRoute]）。
  var _routePush = false;

  /// 網頁版的網址跟著正在看的會話（state/browser_route.dart）。打開頁面、清單還沒到時 [_active] 還沒決定，不寫 `#/`（網址可能是
  /// 通知或書籤給的會話）；決定了（打開了會話、使用者打開首頁、清單到了卻沒有可以打開的）才寫。
  void _syncRoute() {
    final push = _routePush;
    _routePush = false;
    if (_active == null && !_parked && !(_restored && AppLinks.instance.pending == null)) return;
    BrowserRoute.instance.show(_active, push: push);
  }

  /// 網址回到 `#/`（上一頁、手動改網址）：跟網頁端一樣，沒有打開會話時重新挑一個（上次看的不再算）。
  void _routeHome() {
    if (!mounted || _active == null) return;
    setState(() {
      _active = null;
      _parked = false;
    });
    _pick();
  }

  void _rememberClosedTab(String id) {
    _closedTabs
      ..remove(id)
      ..add(id);
    if (_closedTabs.length > 20) _closedTabs.removeAt(0);
  }

  /// 電腦上開啟一個會話頁籤：達 8 上限時優先驅逐已讀空閒頁籤（避開待處理），並彈出可撤銷輕提示。
  void _openTabFor(String id) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final result = openTabResult(
      _tabs,
      id,
      after: _previous,
      recent: _recent,
      evictRank: (item) => tabEvictRank(widget.workspace.session(item), now),
    );
    _setTabs(result.state);
    final evicted = result.evicted;
    if (evicted != null) {
      _rememberClosedTab(evicted);
      final evictedSession = widget.workspace.session(evicted);
      final title = evictedSession == null ? '会话' : displayTitle(evictedSession);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        showToast(
          context,
          '已收起标签「$title」',
          note: '会话仍在后台运行',
          action: (label: '恢复', run: () => _select(evicted)),
          close: '关闭提示',
        );
      });
    }
  }

  /// 換到 [id]。[replace]：自動改選、修正（回到上次看的、改選還在跑的、接替、關標籤），網頁版的網址取代目前這筆，不留瀏覽紀錄。
  void _select(String id, {bool replace = false}) {
    // 目標會話已不存在（例如剛被刪除）：清掉針對該會話的待辦請求，不讓它殘留至下次。
    final target = widget.workspace.session(id);
    if (target == null) {
      SessionRequests.instance.clearPanel(id);
      return;
    }
    if (target.server != null && target.server!.isNotEmpty) {
      unawaited(widget.workspace.wakeRelayIfIdle(target.server!));
    }
    final leaving = _active;
    // 換到別的會話：舊的那個藏起來（Offstage 不拿掉焦點），輸入框照樣拿著焦點時，鍵盤留著、打的字進到看不到的會話
    // （網頁端藏起來的會話輸入框失去焦點）。
    if (id != _active || _activeTeam != null) FocusManager.instance.primaryFocus?.unfocus();
    final desktop = _mobile == false;
    // 手機上換會話不留瀏覽紀錄（網頁端 App.tsx 的 select：有上一頁時 iOS 會把左緣的滑動拿去「返回」）。
    if (id != _active) _routePush = !replace && desktop;
    setState(() {
      _active = id;
      _activeTeam = null;
      _parked = false;
      _drawer = false;
      _tabOverviewOpen = false;
      _tabOverviewPull = null;
      _closedTabs.remove(id);
      _recent = rememberRecent(_recent, id);
      _opened
        ..remove(id)
        ..add(id);
      // 保持掛載：手機與電腦統一最多保留最近看過的 3 個會話畫面（標籤清單仍最多 8 個，其餘點了再連）。
      while (_opened.length > mountedSessionLimit) {
        _opened.removeAt(0);
      }
      // 換到一個會話就替它開標籤，放在剛才看的右邊（電腦與手機共用持久化 TabState，達上限優先驅逐已讀空閒）。
      _openTabFor(id);
      _previous = id;
    });
    if (!replace) _maybeCleanupBlank(leaving, enteringId: id);
    final root = widget.workspace.servers.active?.id;
    // 初次排版可能已收到會話清單；偏好會重建祖先，等目前建置結束才通知。
    scheduleMicrotask(() {
      if (mounted && _active == id && widget.workspace.servers.active?.id == root) widget.prefs.lastSession = id;
    });
    widget.workspace.foreground(true, viewing: id);
    // 選的是已經被接替的會話（恢復、重新連接過）：接著換到最新的那一個。
    _follow();
  }

  /// 新的執行接替了舊的（網頁端 App.tsx 的 successor）：正在看的換到最新的那一個（恢復了又恢復就一路接到最新），重新
  /// 連接換好了、正在看它時提示一聲。傳回換了沒有。
  bool _follow() {
    // 重新連接換上的新執行：舊會話寫到一半的草稿跟過去（新的那邊還沒有草稿時；網頁端的 adopted）。換過去之前先搬，新的
    // 會話畫面一打開就有。
    final drafts = widget.prefs.drafts;
    for (final (:from, :to) in _succession.adoptions(widget.workspace.sessions)) {
      final draft = drafts.text(from);
      if (draft.trim().isEmpty || drafts.text(to).trim().isNotEmpty) continue;
      drafts.change(to, draft);
      drafts.change(from, '');
    }
    // 各台都有了清單、或已經知道連不上（網頁端 workspace.settled）：之前就換好的才記成提示過。
    final step = _succession.follow(widget.workspace.sessions, _active, settled: widget.workspace.settled);
    if (step.announce) _announce('已重新连接，继续当前对话');
    final next = step.select;
    if (next == null || next == _active) return false;
    _select(next, replace: true);
    return true;
  }

  /// 畫面上方的一行提示（網頁端 gitNotice 的 notify）；正在排版、繪製時等這一格畫完再放。
  void _announce(String text) {
    void show() {
      if (mounted) showGitNotice(context, text);
    }

    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
      show();
    } else {
      SchedulerBinding.instance.addPostFrameCallback((_) => show());
    }
  }

  /// 重新連接現在就換好了（這台按的）：先把新的會話放進那台的清單（不等事件連線），接替的那段會換過去、提示一聲。
  void _replaced(String old, Session next) {
    _succession.reconnected.add(next.id);
    widget.workspace.spaceOf(old)?.addSession(next);
  }

  /// 「恢复这段对话」開好了新的執行：記住這次的項目與 CLI，換過去（網頁端 App.tsx 的 launch）。
  void _launched(Session session) {
    widget.prefs.lastProject = session.projectId;
    widget.prefs.lastAgent = session.agent;
    _select(session.id);
  }

  /// 打開會話欄抽屜：輸入框先失去焦點，鍵盤收起（網頁端點選單鈕時編輯器就失去焦點），不疊在抽屜上。
  void _openDrawer() {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _drawer = true);
  }

  /// 新建會話（網頁端 App.tsx 的 openNew）：歷史對話、接著最近的對話打開新会话頁；其他的打開首頁（第一句話送出時才
  /// 建立會話，不會留下空的會話），首頁選上給的項目與 CLI。
  void _openNew({String? projectId, String? agent, bool resume = false, NewSessionMode? mode}) {
    setState(() {
      _drawer = false;
      _tabOverviewOpen = false;
      _tabOverviewPull = null;
    });
    if (mode == NewSessionMode.history || resume) {
      _openSheet(projectId: projectId, agent: agent, resume: resume, mode: mode ?? NewSessionMode.create);
      return;
    }
    final leaving = _active;
    if (agent != null) {
      widget.prefs.lastAgent = agent;
      _draftConfig.agent = agent;
    }
    if (projectId != null) {
      widget.prefs.lastProject = projectId;
      _draftConfig.projectId = projectId;
      _draftConfig.replica = null;
    }
    setState(() {
      _active = null;
      _activeTeam = null;
      _parked = true;
    });
    _maybeCleanupBlank(leaving);
  }

  /// 團隊的統籌會話（照當值統籌 `effectiveLeaderSessionId`）：
  /// 代理生效後連到臨時統籌會話（原控制權不過戶）；當值統籌已啟動、會話在清單裡、後端會投影成員回覆時是它；
  /// 統籌還沒啟動（`pending:`）、舊的後端時是 null，照舊畫 [TeamScreen]。
  Session? _leaderSession(Workspace workspace, TeamSummary team) {
    final leader = team.connectedLeaderMember;
    if (leader == null || leader.isStandby || leader.sessionId.startsWith('pending:')) return null;
    if (!team.members.any((member) => member.reportsActivity)) return null;
    return workspace.session(leader.sessionId);
  }

  /// [id] 這個會話是哪個團隊的統籌（團隊模式）；不是時是 null。
  TeamSummary? _leadOf(Workspace workspace, String id) {
    final team = workspace.teamOfSession(id);
    if (team == null || _leaderSession(workspace, team)?.id != id) return null;
    return team;
  }

  /// 標籤上的標題：團隊的統籌寫團隊名稱，成員只寫成員名稱（視窗窄、標籤縮小時看得出是誰），是哪個團隊寫在停著的說明裡。
  /// 開著的標籤裡有兩個團隊的同名成員時寫完整的標題。
  String _tabTitle(Session session) {
    final workspace = widget.workspace;
    if (_leadOf(workspace, session.id) case final team?) return team.name;
    String? short(Session item) => memberTitle(displayTitle(item), workspace.teamInfoOfSession(item.id)?.teamName);
    final own = short(session);
    if (own == null) return displayTitle(session);
    for (final id in _tabs.ids) {
      final other = id == session.id ? null : workspace.session(id);
      if (other != null && short(other) == own) return displayTitle(session);
    }
    return own;
  }

  /// 切換至團隊：統籌已啟動時就是打開統籌的會話（團隊模式），不然照舊打開團隊頁。
  void _selectTeam(TeamSummary team) {
    if (_leaderSession(widget.workspace, team) case final leader?) {
      _select(leader.id);
      return;
    }
    final leaving = _active;
    if (_activeTeam != team.id) FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _activeTeam = team.id;
      _drawer = false;
      _parked = false;
      _tabOverviewOpen = false;
      _tabOverviewPull = null;
    });
    _maybeCleanupBlank(leaving);
  }

  /// 打開新建團隊協作面板；建立完成後立即切換至該團隊。團隊建在專案所屬的那一台（否則從遠端伺服器的專案新建會失敗）。
  Future<void> _openNewTeam({String? projectId}) async {
    final wanted = projectId ?? widget.prefs.lastProject;
    final space = teamSpaceFor(widget.workspace.spaces, wanted);
    if (space == null) return;
    setState(() => _drawer = false);
    final created = await showCreateTeamSheet(
      context,
      space: space,
      initialProjectId: space.projects.any((project) => project.id == wanted) ? wanted : null,
    );
    if (created != null && mounted) {
      _selectTeam(created.summary);
    }
  }

  /// 將既有原生會話（及其派出的子會話）升級為團隊協作群聊視圖。
  Future<void> _upgradeSessionToTeam(Session item) async {
    final space = widget.workspace.spaceOf(item.id);
    if (space == null) return;
    try {
      final detail = await upgradeSessionToTeam(space, item.id);
      if (mounted) {
        _selectTeam(detail.summary);
        showToast(context, '已升级为团队「${detail.summary.name}」');
      }
    } catch (error) {
      if (mounted) showToast(context, teamFailure(error, '升级为团队协作'));
    }
  }

  /// 打開新会话頁（網頁端的 `setSheet({ kind: 'new', … })`）：沒給的項目與 CLI 照上次用的。開好的會話打開它、記住
  /// 這次的項目與 CLI。
  Future<void> _openSheet({
    String? projectId,
    String? agent,
    bool resume = false,
    NewSessionMode mode = NewSessionMode.create,
  }) async {
    await showNewSession(
      context,
      workspace: widget.workspace,
      prefs: widget.prefs,
      projectId: projectId ?? widget.prefs.lastProject,
      agent: agent ?? widget.prefs.lastAgent,
      resume: resume,
      mode: mode,
      onCreated: (session) {
        widget.prefs.lastProject = session.projectId;
        widget.prefs.lastAgent = session.agent;
        _select(session.id);
      },
      onOpen: _select,
    );
  }

  /// 查詢指定專案所屬的伺服器 ID（本機或未找到回傳 null）。
  String? _serverOfProject(String? projectId) {
    if (projectId == null || projectId.isEmpty) return null;
    final local = widget.workspace.spaces.firstOrNull;
    final found = widget.workspace.spaces
        .where((space) => space.projects.any((item) => item.id == projectId))
        .firstOrNull;
    return found == null || found == local ? null : found.server.id;
  }

  /// 打開「添加项目」獨立分步頁：點「完成」維持原選擇（照首頁實際顯示的專案判斷：只要已有專案就會預設選中第一個，
  /// 僅在打開前完全沒有專案時自動選中新專案且不聚焦輸入框）；點「在此项目开始会话」回到新會話首頁、選中該專案並聚焦輸入框。
  Future<void> _openAddProject({String? serverId}) async {
    final hadSelected = widget.workspace.projects.isNotEmpty;
    final outcome = await showAddProjectPage(context, workspace: widget.workspace, initialServer: serverId);
    if (outcome == null || !mounted) return;
    if (!outcome.startSession) {
      if (!hadSelected) {
        setState(() => widget.prefs.lastProject = outcome.project.id);
      }
      return;
    }
    _openNew(projectId: outcome.project.id);
    setState(() => _draftFocusToken++);
  }

  /// 歷史對話（會話欄、首頁、收起的那一排）：在新会话頁的「历史对话」，CLI 是排第一的那一個。
  void _openHistory([String? projectId]) =>
      _openNew(projectId: projectId, agent: clis.first.id, mode: NewSessionMode.history);

  /// 還沒接上的入口：應用裡已經有的頁面（會話欄的「搜索」「用量统计」）直接打開，其他的說一聲，請到網頁端。會話欄、收起的
  /// 那一排還是照名稱呼叫這裡（之後換成各自的回呼）。
  void _missing(String feature) {
    switch (feature) {
      case '搜索':
        _openPalette();
      case '用量统计':
        _openUsage();
      case '本机':
        _openMachine(widget.workspace.spaces.firstOrNull);
      case '各会话的占用':
        // 狀態列「本机」的小框：正在看的會話所在的那一台。
        _openMachine(_active == null ? null : widget.workspace.spaceOf(_active!));
      case '定时任务':
        _openAutomations();
      case '团队协作':
        unawaited(_openNewTeam());
      // 會話欄的「插件」（手機的圖示鍵、電腦的快捷列與收起後那一排）：打開設定的「插件」（網頁端 Sidebar.tsx 的
      // plugins.manage()）。以前沒接上，點了提示「「插件」尚未在应用中提供」。
      case '插件':
        _settings(section: SectionId.plugins);
      // 沒給回呼時的「设置」（頂欄「⋯」的「设置」已經直接打開；這裡是後備）。
      case '设置':
        _settings();
      // 沒給回呼時的「标注这个画面」（頂欄「⋯」與搜尋面板已經直接接上；這裡是後備）：正在看的會話。
      case '标注这个画面':
        if (_active case final id?) unawaited(_selfAnnotate(id));
      case _ when feature.startsWith('worktree:'):
        // 「worktree:<哪一種>[:<會話>]」：頂欄「⋯」的 worktree 那三項是正在看的會話，「派出去的任务」的「合并…」帶著
        // 那個任務的會話。
        final parts = feature.split(':');
        final id = parts.length > 2 ? parts[2] : _active;
        final kind = WorktreeKind.values.where((item) => item.name == parts[1]).firstOrNull;
        if (id == null || kind == null) return;
        unawaited(showWorktreeSheet(context, workspace: widget.workspace, sessionId: id, kind: kind));
      default:
        // 網頁端沒有這一則（App 自己的）：右邊加「×」，跟 worktree 的提示一樣。
        showToast(context, '「$feature」尚未在应用中提供', note: '当前版本尚未支持此操作。', close: '关闭提示');
    }
  }

  /// 「标注这个画面…」（網頁端 App.tsx 的 SelfAnnotate）：截下 App 現在的畫面、打開圖片標注；按「完成」時先回到那個會話
  /// （網頁端 select(selfAnnotate)），截圖與那段話放進它的輸入卡；按「取消」什麼都不放（lib/pages/self_annotate.dart）。
  /// 等截圖的那半秒裡再點一次不另開一份。
  Future<void> _selfAnnotate(String id) async {
    if (_annotating) return;
    _annotating = true;
    try {
      await showSelfAnnotate(
        context,
        session: id,
        onFeedback: (feedback) async {
          _select(id);
          var put = SessionHandles.feedback(id, feedback);
          if (put == null) {
            // 剛換過去的會話畫面下一格才掛上、登記。
            await WidgetsBinding.instance.endOfFrame;
            put = SessionHandles.feedback(id, feedback);
          }
          if (put == null) throw const MarkupRefused('找不到这个会话了');
          await put;
        },
      );
    } finally {
      _annotating = false;
    }
  }

  /// 「标注这个画面…」正在截圖或標注。
  var _annotating = false;

  /// 「比较方案」（網頁端 App.tsx 的 CompareSheets）：同一組方案放在一起看；「打开」切過去，「看改动」切過去直接看它的
  /// 「改动」，「删除…」「采用…」打開 worktree 的確認畫面。
  void _openCompare(ServerSpace space, String group) {
    unawaited(
      showCompareSheet(
        context,
        workspace: widget.workspace,
        space: space,
        group: group,
        activeId: () => _active,
        onOpen: _select,
        onChanges: (id) {
          SessionRequests.instance.requestPanel(id, PanelRequest.changes);
          _select(id);
        },
        onWorktree: (id, kind) =>
            unawaited(showWorktreeSheet(context, workspace: widget.workspace, sessionId: id, kind: kind)),
      ),
    );
  }

  /// 「本机」（網頁端 App.tsx 的 openMachine、overview.onMachine）：那一台的 CPU、記憶體與各會話的占用。
  void _openMachine(ServerSpace? space) {
    if (space == null) return;
    setState(() => _drawer = false);
    unawaited(showMachineSheet(context, space: space, sessions: () => widget.workspace.sessions, onOpen: _select));
  }

  /// 「定时任务」（網頁端 App.tsx 的 `setSheet({ kind: 'automations' })`）：只屬於本機那台。「看改动」先打開那個會話
  /// （右側欄的「改动」還沒接上）。
  void _openAutomations() {
    final local = widget.workspace.spaces.firstOrNull;
    if (local == null) return;
    setState(() => _drawer = false);
    unawaited(
      showAutomationsPage(
        context,
        space: local,
        onOpen: _select,
        onChanges: _select,
        onMerge: (id) =>
            unawaited(showWorktreeSheet(context, workspace: widget.workspace, sessionId: id, kind: WorktreeKind.merge)),
      ),
    );
  }

  /// 本機的「用量统计」（網頁端 App.tsx 的 openUsage：本機那台有用量統計的功能才有）。
  void _openUsage({bool scrollToPrices = false}) {
    final local = widget.workspace.spaces.firstOrNull;
    if (local == null) return;
    setState(() => _drawer = false);
    unawaited(showUsageSheet(context, space: local, workspace: widget.workspace, scrollToPrices: scrollToPrices));
  }

  /// 「已隐藏的会话」。
  void _openHidden() {
    setState(() => _drawer = false);
    unawaited(
      showHiddenSessions(
        context,
        workspace: widget.workspace,
        onRemoved: _removed,
        onPreview: (session) => _select(session.id),
      ),
    );
  }

  /// 「管理会话」：正在看的那一個（網頁端的 `setSheet({ kind: 'manage', session })`）。
  void _openManage(String id, [String? page]) => unawaited(
    showSessionManage(
      context,
      workspace: widget.workspace,
      sessionId: id,
      activeId: _active,
      onRemoved: _removed,
      onReplaced: (next) => _replaced(id, next),
      initial: page,
    ),
  );

  /// 「搜索会话与操作」（網頁端 App.tsx 的 paletteItems）：手機從會話欄頂上的搜尋鈕打開。
  void _openPalette() {
    setState(() => _drawer = false);
    final workspace = widget.workspace;
    final active = _active == null ? null : workspace.session(_active!);
    // 電腦上右邊標快捷鍵、底部一行快捷鍵提示，切換會話照會話欄由上而下看得到的順序。
    final desktop = _mobile == false;
    final order = _order();
    final items = paletteItems(
      workspace: workspace,
      activeId: _active,
      recent: _recent,
      now: DateTime.now().millisecondsSinceEpoch,
      onNew: () => _openNew(projectId: active?.projectId, agent: active?.agent),
      onSelect: _select,
      onSearch: () => _openSearch(''),
      onUsage: _openUsage,
      onUsagePrices: () => _openUsage(scrollToPrices: true),
      // 「标注这个画面」：正在看的會話（網頁端 setSelfAnnotate(active.id)）；搜尋面板收完才截圖。
      onAnnotate: () {
        final id = _active;
        if (id != null) unawaited(_selfAnnotate(id));
      },
      onMachine: () => _missing('本机'),
      onHistory: () => _openHistory(active?.projectId),
      // 「复制当前输出」：正在看的會話畫面把終端的輸出放進剪貼簿（網頁端 handles 的 copy；跟「更多操作」的「复制终端输出」
      // 同一件事）。
      onCopy: () {
        final id = _active;
        if (id != null) unawaited(SessionHandles.copy(id));
      },
      onHidden: _openHidden,
      onSwitchServer: directConnect && workspace.servers.list.length > 1 ? _switchServer : null,
      onSettings: _settings,
      // 設定的各個分類（搜尋時才列）：點了打開設定的那一類；在作用的插件的設定頁也搜得到。
      onSection: (section) => _settings(section: section),
      pluginPages: activePageMetas(PluginHost.shared.store, workspace.spaces.firstOrNull?.info),
      order: order,
      desktop: desktop,
      mac: _mac,
      sidebar: widget.prefs.sidebar,
      onSidebar: () => widget.prefs.sidebar = !widget.prefs.sidebar,
      activeTeamId: _activeTeam ?? (_active == null ? null : _leadOf(workspace, _active!)?.id),
      onSelectTeam: _selectTeam,
    );
    _paletteOpen = true;
    unawaited(
      showPalette(
        context,
        items: items,
        onSearchAll: _openSearch,
        hints: desktop ? paletteHints(mac: _mac, pinned: order.pinned.isNotEmpty) : const [],
      ).whenComplete(() => _paletteOpen = false),
    );
  }

  /// 「搜索会话与操作」開著（⌘K 再按一次收起）。
  var _paletteOpen = false;
  SettingsController? _openSettings;

  /// Mac（與 iPhone、iPad）的快捷鍵用 ⌘，其他系統用 Ctrl。
  static bool get _mac => defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;

  /// 會話欄由上而下的會話（網頁端 App.tsx 的 order）：Alt＋↑／↓、⌘／Ctrl＋數字、手機頂欄的左右滑都照它。
  NavOrder _order() {
    final workspace = widget.workspace;
    return navOrder(
      NavState(
        sessions: workspace.sessions,
        projects: workspace.projects,
        activeId: _active,
        collapsed: [..._folds.collapsed],
        endedOpen: [..._folds.endedOpen],
        servers: [for (final space in workspace.groups) space.group!],
        excludeIds: workspace.teamIndex.keys.toSet(),
        sort: widget.prefs.sidebarSort,
      ),
    );
  }

  bool _teamWatchdogFor(TeamSummary team) {
    final space = widget.workspace.spaceOfTeam(team.id);
    return space != null && teamWatchdogSupported(space.capabilities);
  }

  /// 全域待處理巡檢（含一般會話與團隊待批告警），供 Alt+Shift+↑/↓ 與後續手機頂欄長按共用。
  void _jumpNextWaiting({int delta = 1}) => _openAttention(_attention(delta: delta));

  /// 對話最後的「下一个待处理」：同一個巡檢，只算真的在等處理的，不含只是未讀的。
  ({String title, VoidCallback open})? _nextWaiting() {
    final target = _attention(delta: 1, unread: false);
    final title = switch (target) {
      SessionAttentionTarget(:final sessionId) => switch (widget.workspace.session(sessionId)) {
        final session? => displayTitle(session),
        null => null,
      },
      TeamAttentionTarget(:final team) => team.name,
      FallbackTeamAttentionTarget(:final group) => displayTitle(group.primarySession),
      null => null,
    };
    return title == null ? null : (title: title, open: () => _openAttention(target));
  }

  AttentionTarget? _attention({required int delta, bool unread = true}) {
    final workspace = widget.workspace;
    final order = _order();
    final fallbackTeams = fallbackTeamGroups(workspace.sessions, workspace.teams, activeId: _active);
    final currentTeamId = _activeTeam ?? (_active == null ? null : _leadOf(workspace, _active!)?.id);
    return nextAttentionTarget(
      orderedSessions: unread ? order.all : [...order.all.where((item) => item.id == _active || needsYou(item))],
      teams: workspace.teams,
      fallbackTeams: fallbackTeams,
      delta: delta,
      watchdogEnabled: _teamWatchdogFor,
      currentSessionId: _active,
      currentTeamId: currentTeamId,
    );
  }

  void _openAttention(AttentionTarget? target) {
    switch (target) {
      case SessionAttentionTarget(:final sessionId):
        _select(sessionId);
      case TeamAttentionTarget(:final team):
        _selectTeam(team);
      case FallbackTeamAttentionTarget(:final group):
        _select(group.primarySession.id);
      case null:
        break;
    }
  }

  /// Alt+[ / Alt+]：在已開啟頁籤之間循環切換。
  void _stepTab(int delta) {
    final ids = _tabs.ids;
    if (ids.isEmpty) return;
    final current = _active == null ? -1 : ids.indexOf(_active!);
    final nextIndex = current < 0 ? (delta > 0 ? 0 : ids.length - 1) : (current + delta + ids.length) % ids.length;
    final target = ids[nextIndex];
    if (target != _active) _select(target);
  }

  /// Alt+Shift+T：還原最近關閉（或被自動收起）且仍存在的頁籤。
  void _reopenClosedTab() {
    while (_closedTabs.isNotEmpty) {
      final id = _closedTabs.removeLast();
      final session = widget.workspace.session(id);
      if (session != null && session.hiddenAt == null) {
        _select(id);
        return;
      }
    }
  }

  /// 頁籤右鍵「在侧栏中定位」：若側欄收起則自動展開，隨後定位並捲動至目標列。
  void _locateInSidebar(Session session) {
    if (_mobile == false && !widget.prefs.sidebar) {
      widget.prefs.sidebar = true;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _sidebarKey.currentState?.locateSession(session.id);
    });
  }

  /// 頁籤右鍵「重命名」：展開側欄並直接觸發該列行內改名。
  void _renameInSidebar(Session session) {
    if (_mobile == false && !widget.prefs.sidebar) {
      widget.prefs.sidebar = true;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _sidebarKey.currentState?.startRename(session.id);
    });
  }

  /// 頁籤右鍵「置顶」／「取消置顶」。
  Future<void> _togglePinSession(Session session) async {
    final space = widget.workspace.spaceOf(session.id);
    if (space == null) return;
    final path = '/sessions/${Uri.encodeComponent(session.id)}/pin';
    try {
      if (session.pinnedAt != null) {
        await space.api.delete<Object?>(path);
      } else {
        await space.api.put<Object?>(path);
      }
      await space.refresh();
    } catch (error) {
      if (mounted) showToast(context, '操作失败', note: '$error', close: '关闭提示');
    }
  }

  /// 快捷鍵（網頁端 useSessionKeys.ts 與 App.tsx 的 keydown，見 logic/session_keys.dart）：在焦點的元件之前先看（輸入卡有
  /// 焦點時 Alt＋↑ 也是換會話，不移動游標）。⌘B 由 desktop_shell.dart 處理。
  KeyEventResult _keys(KeyEvent event) {
    if (event is KeyUpEvent || !mounted) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final physical = switch (event.physicalKey) {
      PhysicalKeyboardKey.digit1 => '1',
      PhysicalKeyboardKey.digit2 => '2',
      PhysicalKeyboardKey.digit3 => '3',
      PhysicalKeyboardKey.digit4 => '4',
      PhysicalKeyboardKey.digit5 => '5',
      PhysicalKeyboardKey.digit6 => '6',
      PhysicalKeyboardKey.digit7 => '7',
      PhysicalKeyboardKey.digit8 => '8',
      PhysicalKeyboardKey.digit9 => '9',
      // macOS Option+鍵會產出特殊字元，改依實體鍵位對映頁籤與新建快捷鍵。
      PhysicalKeyboardKey.bracketLeft => '[',
      PhysicalKeyboardKey.bracketRight => ']',
      PhysicalKeyboardKey.keyW => 'w',
      PhysicalKeyboardKey.keyT => 't',
      PhysicalKeyboardKey.keyN => 'n',
      PhysicalKeyboardKey.keyE => 'e',
      _ => null,
    };
    final KeyPress press = (
      key: switch (event.logicalKey) {
        LogicalKeyboardKey.arrowUp => 'ArrowUp',
        LogicalKeyboardKey.arrowDown => 'ArrowDown',
        // 依按鍵的位置判斷數字與 Alt 組合鍵。
        _ => physical ?? event.logicalKey.keyLabel.toLowerCase(),
      },
      meta: keyboard.isMetaPressed,
      ctrl: keyboard.isControlPressed,
      alt: keyboard.isAltPressed,
      shift: keyboard.isShiftPressed,
    );
    final focus = FocusManager.instance.primaryFocus;
    final focused = focus?.context;
    // 終端有焦點時按鍵都屬於 CLI。
    final terminal = focused?.findAncestorWidgetOfExactType<TerminalStage>() != null;
    if (_tabOverviewOpen && ModalRoute.isCurrentOf(context) != false && !contextMenuOpen) {
      if (event is! KeyRepeatEvent && event.logicalKey == LogicalKeyboardKey.escape) {
        _closeTabOverview();
        return KeyEventResult.handled;
      }
      if (event is! KeyRepeatEvent && appKey(press, mac: _mac, terminal: false, desktop: true) == AppKey.tabOverview) {
        _closeTabOverview();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    final step = sessionKey(press, mac: _mac);
    if (step != null && !terminal && _sessionKeysOpen(focused)) {
      final order = _order();
      switch (step) {
        case StepKey(:final delta, :final calling):
          // 沒有下一個時也吃掉這個鍵：不會有時切換、有時在輸入卡裡移動游標。
          if (calling) {
            _jumpNextWaiting(delta: delta);
          } else {
            final id = stepSession(order.all, order.visible, _active, delta);
            if (id != null) _select(id);
          }
          return KeyEventResult.handled;
        case PinnedKey(:final slot):
          // 沒有那一個置頂的會話：交給系統（不攔）。
          if (slot >= order.pinned.length) return KeyEventResult.ignored;
          final pinned = order.pinned[slot];
          if (pinned.id != _active) _select(pinned.id);
          return KeyEventResult.handled;
        case TabStepKey(:final delta):
          if (_mobile != false) return KeyEventResult.ignored;
          _stepTab(delta);
          return KeyEventResult.handled;
        case CloseTabKey():
          if (_mobile != false) return KeyEventResult.ignored;
          if (event is KeyRepeatEvent) return KeyEventResult.handled;
          if (_active != null && _tabs.ids.contains(_active)) {
            _closeTabs([_active!]);
          } else if (_active == null && _drafting) {
            _closeDraft();
          }
          return KeyEventResult.handled;
        case ReopenTabKey():
          if (_mobile != false) return KeyEventResult.ignored;
          if (event is KeyRepeatEvent) return KeyEventResult.handled;
          _reopenClosedTab();
          return KeyEventResult.handled;
        case NewSessionKey():
          if (event is KeyRepeatEvent) return KeyEventResult.handled;
          final active = _active == null ? null : widget.workspace.session(_active!);
          _openNew(projectId: active?.projectId, agent: active?.agent);
          return KeyEventResult.handled;
      }
    }
    if (event is KeyRepeatEvent) return KeyEventResult.ignored;
    switch (appKey(press, mac: _mac, terminal: terminal, desktop: _mobile == false)) {
      case AppKey.palette:
        // 中轉設定的搜尋只找適用於該連線的項目，避免關掉設定而回到直連。
        if (_openSettings case final settings? when settings.viewingRelay) {
          if (_mobile == false && !contextMenuOpen) settings.searchFocus.requestFocus();
          return KeyEventResult.handled;
        }
        _togglePalette();
        return KeyEventResult.handled;
      case AppKey.searchAll:
        _closeSheets();
        _openSearch('');
        return KeyEventResult.handled;
      case AppKey.tabOverview:
        _toggleTabOverview();
        return KeyEventResult.handled;
      case AppKey.sidebar || null:
        return KeyEventResult.ignored;
    }
  }

  /// 會話的快捷鍵這一刻收不收（useSessionKeys 不攔的情況）：輸入法正在組字、上面蓋著一頁或一個對話框、開著右鍵選單、焦點
  /// 在選單裡（從按鈕拉出的選單換到下一層時焦點在裡面，網頁端 OWNED 的 `[role="menu"]`）、焦點在單行的輸入框（改名、搜尋）裡
  /// 都不收。
  bool _sessionKeysOpen(BuildContext? focused) {
    if (ModalRoute.isCurrentOf(context) == false || contextMenuOpen || MenuFocus.holds(focused)) return false;
    final editable = focused?.findAncestorStateOfType<EditableTextState>();
    if (editable == null) return true;
    final composing = editable.textEditingValue.composing;
    if (composing.isValid && !composing.isCollapsed) return false;
    return editable.widget.maxLines != 1;
  }

  /// ⌘K：搜尋面板開著就收起；不然收掉其他的面板再打開。網頁端只換掉 App 那一層的面板（设置、用量…），會話自己開的面板
  /// （导出对话、目标…）留著，在搜尋面板裡換到別的會話後可能還蓋在新會話上，這裡一律收掉。
  void _togglePalette() {
    if (_paletteOpen) {
      Navigator.of(context).maybePop();
      return;
    }
    _closeSheets();
    _openPalette();
  }

  /// 收掉蓋在工作區上面的面板、頁（網頁端同時只開一個面板，打開新的就換掉舊的）。
  void _closeSheets() => Navigator.of(context).popUntil((route) => route.isFirst);

  /// 「搜索所有对话」：同時查詢本機與所有已連線的中轉伺服器。
  void _openSearch(String query) {
    final spaces = widget.workspace.spaces;
    if (spaces.isEmpty) return;
    unawaited(
      showSearchSheet(
        context,
        spaces: spaces,
        projects: widget.workspace.projects,
        sessions: widget.workspace.sessions,
        teams: widget.workspace.teams,
        initial: query,
        memory: _searchMemory,
        onOpen: _openSearchResult,
      ),
    );
  }

  /// 搜尋結果（網頁端 App.tsx 的 openSearchResult）：在 Tap-Code 裡有這段對話的會話就打開它，沒有就照「历史对话」在所屬伺服器恢復
  /// （目錄還不是項目時先建一個）。點的是某一處時，打開後往前讀到那裡、捲過去（會話畫面照 state/session_requests.dart 做）。
  Future<void> _openSearchResult(SearchConversation conversation, SearchHit? hit) async {
    final workspace = widget.workspace;
    void target(String id) {
      if (hit != null) SessionRequests.instance.requestJump(id, (at: hit.at, uuid: hit.uuid, kind: hit.kind));
    }

    final existing = conversation.tapSessionId == null ? null : workspace.session(conversation.tapSessionId!);
    if (existing != null) {
      target(existing.id);
      _select(existing.id);
      return;
    }
    final targetSpace = conversation.server == null
        ? workspace.spaces.firstOrNull
        : workspace.spaces.where((space) => space.group == conversation.server).firstOrNull;
    if (targetSpace == null) return;
    try {
      var projectId =
          conversation.projectId ??
          targetSpace.projects.where((project) => project.path == conversation.cwd).firstOrNull?.id;
      if (projectId == null) {
        final name = basename(conversation.cwd);
        final created = await targetSpace.createProject(
          name: name.isNotEmpty ? name : conversation.cwd,
          path: conversation.cwd,
        );
        projectId = created.id;
      }
      final session = await targetSpace.createSession(
        projectId: projectId,
        agent: conversation.agent,
        args: resumeArgs(conversation.agent, conversation.agentSessionId),
        replaces: conversation.tapSessionId,
      );
      target(session.id);
      if (mounted) _launched(session);
    } catch (error) {
      // 網頁端開不成時不提示（App.tsx 的 openSearchResult 吞掉錯誤）：App 自己的提醒，右邊加「×」。
      if (mounted) showToast(context, '无法打开这段对话', note: '$error', close: '关闭提示');
    }
  }

  /// 打開設定（會話欄底部的「设置」；那台伺服器一組的「管理服务器…」「重新连接」打開「服务器」裡那一台；底部「有未识别的
  /// 记录」那一行打開「对话解析」裡那個 CLI；會話內共享同步浮層打開「共享文件夹」裡那個副本）。
  /// 打開設定；[item] 是要定位的那一個設定項（與 [section] 一起給）；[viewed] 是最上面先選好的那台中轉。
  void _settings({
    String? server,
    SectionId? section,
    String? item,
    String? parser,
    String? viewed,
    String? poolReplicaId,
    ({String id, String name, bool conflict})? poolShare,
  }) {
    setState(() => _drawer = false);
    SettingsController? opened;
    showSettings(
      context,
      workspace: widget.workspace,
      prefs: widget.prefs,
      servers: widget.workspace.servers,
      section: section ?? (server == null ? null : SectionId.servers),
      targetId: item,
      server: server,
      parser: parser,
      viewed: viewed,
      poolReplicaId: poolReplicaId,
      poolShare: poolShare,
      // 設定 → Agent 的「仍在使用旧配置的会话」：點了打開那個會話（設定已收起）。
      onOpenSession: (session) => _select(session.id),
      // 設定 → 共享文件夹的「新建会话」：帶著該共享副本進入新會話首頁（不立即取得副本）。
      onNewReplicaSession: _openNewReplica,
      onReady: (controller) => _openSettings = opened = controller,
    ).whenComplete(() {
      if (_openSettings == opened) _openSettings = null;
    });
  }

  /// 執行內核有更新、太舊或要處理更新：打開「版本与更新」的執行內核那一頁。
  void _openCoreUpdate() => _settings(section: SectionId.update, item: 'update-now');

  /// 側欄點擊「全部更新」按鈕：打開「版本与更新」並直接展開／推入確認介面。
  void _openUpdateAllConfirm() => _settings(section: SectionId.update, item: 'update-all-confirm');

  /// 帶著共享副本切換到新會話首頁（設定已收起），等到首次送出第一則訊息時才由後端取得副本。
  void _openNewReplica(PoolReplica replica) {
    final leaving = _active;
    _draftConfig.selectReplica(replica);
    setState(() {
      _drawer = false;
      _active = null;
      _activeTeam = null;
      _parked = true;
      _draftFocusToken++;
    });
    _maybeCleanupBlank(leaving);
  }

  /// 會話欄裡這個會話上面、下面那一列（看得到的列，網頁端 App.tsx 的 topbarNav.neighbours）：開始滑標題時才算。
  Neighbours _neighbours(String id) => neighboursOf(_order(), id);

  bool _isSessionLiveMounted(String id) =>
      _activeTeam == null &&
      _active != null &&
      widget.workspace.session(_active!) != null &&
      _opened.contains(id) &&
      (id == _active || _tabs.ids.contains(id));

  void _prefetchSession(Session target) {
    if (_isSessionLiveMounted(target.id)) return;
    if (!hasTranscript(target.agent)) return;
    if (widget.workspace.isProjectRemoving(target.projectId)) return;
    final space = widget.workspace.spaceOf(target.id);
    if (space == null || TranscriptSnapshotCache.shared.isLive(space, target.id)) return;
    unawaited(TranscriptSnapshotCache.shared.prefetch(space, target.id, agent: target.agent));
  }

  /// 關掉一個開著的會話（會話欄選單的「关闭」，網頁端 App.tsx 的 unload）：只是不再保持掛載，CLI 繼續跑；正在看的不關。
  void _unload(String id) {
    if (id == _active) return;
    setState(() => _opened.remove(id));
  }

  /// 會話欄一次刪除、隱藏了幾個（網頁端 App.tsx 的 actions.batch）：不再保持掛載，正在看的那個被拿掉時離開它，
  /// 照平常的規則換到別的會話（或新會話的首頁）。
  void _removed(Set<String> ids) {
    for (final id in ids) {
      SessionHandles.removeDigest(id);
      for (final space in widget.workspace.spaces) {
        TranscriptSnapshotCache.shared.evictSession(space, id);
      }
    }
    final leaving = _active != null && ids.contains(_active);
    setState(() {
      _opened.removeWhere(ids.contains);
      if (_tabs.ids.any(ids.contains)) _setTabs(closeTabs(_tabs, ids.toList()).state);
      if (leaving) _active = null;
    });
    if (leaving) _pick();
  }

  List<String> _effectiveOverviewTabIds() {
    final ids = <String>[
      for (final id in _tabs.ids)
        if (widget.workspace.session(id) != null) id,
    ];
    if (_active != null && widget.workspace.session(_active!) != null && !ids.contains(_active)) {
      ids.add(_active!);
    }
    return ids;
  }

  void _openTabOverview() {
    if (_effectiveOverviewTabIds().isEmpty) return;
    _closeSheets();
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _drawer = false;
      _tabOverviewPull = null;
      _tabOverviewOpen = true;
    });
  }

  void _closeTabOverview() {
    if (!_tabOverviewOpen && _tabOverviewPull == null) return;
    setState(() {
      _tabOverviewOpen = false;
      _tabOverviewPull = null;
    });
  }

  void _toggleTabOverview() {
    if (_tabOverviewOpen) {
      _closeTabOverview();
    } else {
      _openTabOverview();
    }
  }

  void _updateTabOverviewPull(double dy) {
    if (_effectiveOverviewTabIds().isEmpty) return;
    setState(() {
      _drawer = false;
      _tabOverviewPull = (dy / 220.0).clamp(0.0, 1.0);
    });
  }

  void _endTabOverviewPull(double dy, double vyPxPerSec) {
    if (shouldCompleteTopbarPullOpen(dy: dy, vyPxPerSec: vyPxPerSec) && _effectiveOverviewTabIds().isNotEmpty) {
      setState(() {
        _tabOverviewPull = null;
        _tabOverviewOpen = true;
      });
    } else {
      setState(() => _tabOverviewPull = null);
    }
  }

  void _setOverviewOrder(List<String> ids) => setState(() => _setTabs(TabState(ids)));

  void _restoreOverviewTabs(List<String> ids, String? activeId) {
    final keepOpen = _tabOverviewOpen;
    setState(() => _setTabs(TabState(ids)));
    if (activeId != null && activeId != _active && widget.workspace.session(activeId) != null) {
      _select(activeId, replace: true);
      if (keepOpen && mounted) {
        setState(() => _tabOverviewOpen = true);
      }
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 電腦上的標籤（網頁端 App.tsx 的 closeTabsOf、keepOnly、onMove、onEnd）。

  /// 關掉標籤：不再保持連線，CLI 繼續跑；關的是正在看的，就換到右邊（沒有就左邊）那個，都沒有了留在新會話的首頁。一組
  /// 方案的標籤是一起關的。
  void _closeTabs(List<String> ids) {
    for (final id in ids) {
      if (_tabs.ids.contains(id)) _rememberClosedTab(id);
    }
    final closed = closeTabs(_tabs, ids);
    final leaving = _active != null && ids.contains(_active);
    setState(() {
      _setTabs(closed.state);
      _opened.removeWhere(ids.contains);
      if (leaving && closed.next == null) {
        _active = null;
        _parked = true;
      }
    });
    if (leaving && closed.next != null) _select(closed.next!, replace: true);
    for (final id in ids) {
      _maybeCleanupBlank(id, enteringId: closed.next);
    }
  }

  /// 只留下這幾個標籤；正在看的被關掉時改看 [focus]。
  void _keepOnly(List<String> ids, String focus) {
    final kept = keepTabs(_tabs, ids);
    for (final id in _tabs.ids) {
      if (!kept.ids.contains(id)) _rememberClosedTab(id);
    }
    setState(() {
      _setTabs(kept);
      _opened.removeWhere((id) => !kept.ids.contains(id));
    });
    if (_active != null && !kept.ids.contains(_active)) _select(focus, replace: true);
  }

  /// 拖動排序：把這幾個標籤（一組方案是一起的）移到第 [index] 個位置。
  void _moveTabs(List<String> ids, int index) => setState(() => _setTabs(moveTabs(_tabs, ids, index)));

  /// 結束還在跑的（送 terminate），再關掉它們的標籤。
  Future<void> _endTabs(List<String> ids) async {
    final ops = SessionOps(widget.workspace);
    final running = [
      for (final session in widget.workspace.sessions)
        if (ids.contains(session.id) && session.running) session,
    ];
    await Future.wait([for (final session in running) ops.terminate(session)]);
    if (mounted) _closeTabs(ids);
  }

  /// 「新会话」標籤的 X：清掉寫到一半的字與草稿配置；正在看首頁時換到最後一個標籤。
  void _closeDraft() {
    _draftText.clear();
    _draftConfig.reset();
    if (_active != null) return;
    final next = _tabs.ids.lastOrNull;
    if (next != null) _select(next);
  }

  /// 會話在哪裡（標籤底下、說明裡寫的）：團隊成員頁籤顯示「团队名 · 项目名」，其他伺服器的先寫主機名。
  String? _placeOf(Session session) {
    final workspace = widget.workspace;
    final server = session.server;
    final host = server == null
        ? null
        : workspace.groups.where((space) => space.group == server).firstOrNull?.remote?.name;
    final teamName = workspace.teamInfoOfSession(session.id)?.teamName;
    final project = workspace.projects.where((item) => item.id == session.projectId).firstOrNull?.name;
    final place = [
      for (final part in [host, teamName, project])
        if (part != null && part.isNotEmpty) part,
    ].join(' · ');
    return place.isEmpty ? null : place;
  }

  String? _harnessSeen;

  /// 記下現在的 harness（lib/state/themes.dart 的 seeHarness）：偏好一改整個 App 跟著重畫，等這一格畫完再改。
  void _seeHarness(String? agent) {
    if (agent == _harnessSeen) return;
    _harnessSeen = agent;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted) seeHarness(widget.prefs, agent);
    });
  }

  @override
  Widget build(BuildContext context) {
    final workspace = widget.workspace;
    final mobile = UiScale.mobileOf(context);
    // 整個工作區是網頁端的 `.app`（掛勾 app）：主題的底（「视差滚动」的山脊）畫在會話欄、會話區底下，不跟著捲動。
    // 外層掛 Android 根路由防誤退（位於 LIFO 返回堆疊最底層，抽屜、浮層、查找列與二級推入頁皆優先一次返回關閉）。
    return RouteBackScope(
      active: ModalRoute.of(context)?.isFirst ?? true,
      onPop: _onAndroidRootBack,
      child: AppSurface(child: _build(context, workspace, mobile)),
    );
  }

  Widget _build(BuildContext context, Workspace workspace, bool mobile) {
    return ListenableBuilder(
      listenable: Listenable.merge([workspace, _restarts]),
      builder: (context, _) {
        if (workspace.switching) {
          return Center(
            child: Text('正在切换服务器…', style: TapText.sans(14, color: TapTheme.colorsOf(context).fg)),
          );
        }
        final session = _active == null ? null : workspace.session(_active!);
        final activeTeam = _activeTeam == null ? null : workspace.team(_activeTeam!);
        final activeTeamSpace = activeTeam == null ? null : workspace.spaceOfTeam(activeTeam.id);
        // 團隊頁開著時統籌啟動了（送出第一則需求之後）：換成統籌的會話（團隊模式）。
        if (activeTeam != null) {
          if (_leaderSession(workspace, activeTeam) case final leader?) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _activeTeam == activeTeam.id) _select(leader.id, replace: true);
            });
          }
        }
        _syncRoute();
        if (workspace.spaces.firstOrNull?.info case final info? when _updated) {
          _updated = false;
          final version = ClientUpdate.instance.updatedVersion ?? info.version;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) showGitNotice(context, updatedText(version));
          });
        }
        // 正在看的會話是哪個 CLI（首頁是選的那一個）：主題為它寫的顏色與像素小圖換過去（網頁端 App.tsx、NewDraft.tsx 的
        // seeHarness）。
        _seeHarness(session == null ? widget.prefs.lastAgent : session.agent);
        final now = DateTime.now().millisecondsSinceEpoch;
        // 這次後端重啟停掉的會話（本機的）：會話欄頂上一塊提示，那幾個會話的「已中断」畫面多一顆「全部恢复」。
        final local = workspace.spaces.firstOrNull;
        final restartIds = _restarts.idsOf(local, _active);
        final restart = _restarts.promptOf(local, restartIds);
        // 「在等你」角標納入團隊待批告警，與側欄待處理篩選、Alt+Shift+↑/↓ 巡檢使用同一全域口徑。
        final activeTeamScope = _activeTeam ?? (_active == null ? null : _leadOf(workspace, _active!)?.id);
        final fallbackTeams = fallbackTeamGroups(workspace.sessions, workspace.teams, activeId: _active);
        final waiting =
            waitingSessions(
              workspace.sessions,
              activeId: _active,
              teamIndex: workspace.teamIndex,
              excludeActive: true,
            ).length +
            teamWaitingCount(
              workspace.teams,
              fallbackTeams,
              watchdogEnabled: _teamWatchdogFor,
              excludeTeamId: activeTeamScope,
            );
        // 手機：頂欄的按鈕打開抽屜；電腦：會話欄固定在左邊，沒有這顆按鈕。
        final VoidCallback? onMenu = mobile ? _openDrawer : null;
        // 手機：本機有新版可以更新時，選單鈕上一個小點（網頁端 App.tsx 的 updateDot，只在手機上問）。
        final updates = mobile && local != null ? updateFeedOf(local.api, backendId: local.server.id) : null;
        // 手機：左右滑頂欄的標題換到相鄰的會話（電腦上沒有）。
        final nav = mobile ? TopbarNav(neighbours: _neighbours, projects: workspace.projects, go: _select) : null;
        // 電腦：中間欄頂端的標籤（開著標籤的會話；新会话頁開著、或第一句話寫了字時最後多一個「新会话」）。看著會話時
        // 併在它的頂欄那一行，首頁時在首頁上面。以獨立 ListenableBuilder 訂閱 workspace，讓其他分頁的 20Hz 輸出忙碌點在
        // 標籤列即時更新，而不必每次重繪整頁 SessionScreen 與 Conversation。
        final tabSessions = mobile ? const <Session>[] : [for (final id in _tabs.ids) ?workspace.session(id)];
        final draftTab = !mobile && (session == null || _drafting);
        final hasTabs = tabSessions.isNotEmpty || draftTab;
        final tabsSignature = (
          Object.hashAll([for (final s in tabSessions) s.id]),
          Object.hashAll([for (final p in workspace.projects) Object.hash(p.id, p.name, p.server)]),
          activeTeam != null ? null : session?.id,
          draftTab,
          activeTeam == null && session == null,
        );
        // 只有開著標籤的會話（與正在看的）保持連線，最多保留最近看過的 3 個掛載畫面。
        final live = [
          for (final id in _opened)
            if (id == session?.id || _tabs.ids.contains(id)) id,
        ];
        final liveSet = activeTeam == null && session != null ? live.toSet() : const <String>{};
        Widget buildSessionTabs() {
          final currentTabSessions = [for (final id in _tabs.ids) ?workspace.session(id)];
          final currentDraftTab = !mobile && (session == null || _drafting);
          if (currentTabSessions.isEmpty && !currentDraftTab) return const SizedBox.shrink();
          return SessionTabs(
            key: _tabsKey,
            sessions: currentTabSessions,
            everyone: workspace.sessions,
            placeOf: _placeOf,
            activeId: activeTeam != null ? null : session?.id,
            liveIds: liveSet,
            onSelect: _select,
            onClose: _closeTabs,
            onEnd: _endTabs,
            onKeepOnly: _keepOnly,
            onMove: _moveTabs,
            onNew: () => _openNew(),
            onLocate: _locateInSidebar,
            onPin: (target) => unawaited(_togglePinSession(target)),
            onRename: _renameInSidebar,
            onPrefetch: _prefetchSession,
            onCompare: (target, group) {
              final sp = workspace.spaceOf(target.id);
              if (sp != null) _openCompare(sp, group);
            },
            titleOf: _tabTitle,
            browse: _browse,
            draft: currentDraftTab ? (active: activeTeam == null && session == null, onClose: _closeDraft) : null,
          );
        }

        final tabs = !hasTabs
            ? null
            : ListenableBuilder(listenable: workspace, builder: (context, _) => buildSessionTabs());
        final unavailable =
            directConnect &&
            local != null &&
            !local.loaded &&
            (local.link == Link.offline || local.link == Link.denied || local.link == Link.disconnected);
        final localInfo = local?.info;
        final localCompat = localInfo == null
            ? null
            : assessServerCompat(
                compat: localInfo.compat,
                protocolVersion: localInfo.protocolVersion,
                coreVersion: localInfo.version,
                isWeb: isWebApp,
              );
        final incompatible = !unavailable && local != null && (localCompat?.isBlocked ?? false);
        final main = unavailable
            ? NotchPage(
                bar: 0,
                paint: ThemePaints.of(context).session,
                color: TapTheme.colorsOf(context).sessionBg,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(20),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 420),
                          child: DocCard(
                            gap: 12,
                            children: [
                              Row(
                                spacing: 10,
                                children: [
                                  TapIconView(TapIcon.server, size: 20, color: TapTheme.colorsOf(context).mutedFg),
                                  Expanded(
                                    child: Text(
                                      '无法连接「${local.server.name}」',
                                      style: TapText.sans(
                                        15,
                                        weight: FontWeight.w600,
                                        color: TapTheme.colorsOf(context).fg,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              Text(
                                local.link == Link.denied
                                    ? '登录已失效，请在服务器设置中重新登录。'
                                    : (local.linkReason ?? '请检查服务器与网络后重试。'),
                                style: TapText.sans(12, height: 19, color: TapTheme.colorsOf(context).mutedFg),
                              ),
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  TapButton(
                                    label: '重试连接',
                                    icon: TapIcon.refreshCw,
                                    primary: true,
                                    onPressed: workspace.retry,
                                  ),
                                  TapTextButton(label: '切换服务器', onPressed: _switchServer),
                                  if (LocalService.supported)
                                    TapTextButton(
                                      label: '本机执行内核',
                                      onPressed: () => showLocalService(context, servers: workspace.servers),
                                    ),
                                  if (!isWebApp && nativeClientPlatform() != null)
                                    TapTextButton(
                                      label: '客户端更新',
                                      onPressed: () => showStandaloneClientUpdateSheet(
                                        context,
                                        prefs: widget.prefs,
                                        servers: workspace.servers,
                                      ),
                                    ),
                                  TapTextButton(
                                    label: '管理服务器',
                                    onPressed: () => _settings(section: SectionId.servers),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (WindowChrome.isMacOS)
                      const Positioned(top: 0, left: 0, right: 0, height: 46, child: WindowDragSurface()),
                  ],
                ),
              )
            : incompatible
            ? NotchPage(
                bar: 0,
                paint: ThemePaints.of(context).session,
                color: TapTheme.colorsOf(context).sessionBg,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(20),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 440),
                          child: DocCard(
                            gap: 12,
                            children: [
                              Row(
                                spacing: 10,
                                children: [
                                  TapIconView(
                                    TapIcon.circleAlert,
                                    size: 20,
                                    color: TapTheme.colorsOf(context).destructive,
                                  ),
                                  Expanded(
                                    child: Text(
                                      localCompat!.headline,
                                      style: TapText.sans(
                                        15,
                                        weight: FontWeight.w600,
                                        color: TapTheme.colorsOf(context).fg,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              Text(
                                localCompat.describe(
                                  clientVersion: ownClientVersion,
                                  clientChannel: ownClientChannel(version: ownClientVersion),
                                ),
                                style: TapText.sans(12, height: 19, color: TapTheme.colorsOf(context).mutedFg),
                              ),
                              Text(
                                '当前客户端：${clientChannelVersion(ownClientVersion, channel: ownClientChannel(version: ownClientVersion))}\n'
                                '当前执行内核：${versionWithChannel(localInfo?.version, channel: localInfo?.compat.channel).isEmpty ? '未知版本' : versionWithChannel(localInfo?.version, channel: localInfo?.compat.channel)}',
                                style: TapText.sans(11.5, height: 18, color: TapTheme.colorsOf(context).fg2),
                              ),
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  if (localCompat.status == CompatStatus.incompatibleCoreOutdated)
                                    TapButton(
                                      label: '前往更新执行内核',
                                      icon: TapIcon.cloudDownload,
                                      primary: true,
                                      onPressed: _openCoreUpdate,
                                    )
                                  else
                                    TapButton(
                                      label: '前往更新客户端',
                                      icon: TapIcon.cloudDownload,
                                      primary: true,
                                      onPressed: () => _settings(section: SectionId.update, item: 'client-about'),
                                    ),
                                  TapTextButton(label: '重新检查', onPressed: workspace.retry),
                                  if (directConnect) TapTextButton(label: '切换服务器', onPressed: _switchServer),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (WindowChrome.isMacOS)
                      const Positioned(top: 0, left: 0, right: 0, height: 46, child: WindowDragSurface()),
                  ],
                ),
              )
            : activeTeam != null && activeTeamSpace != null
            ? TeamScreen(
                key: ValueKey('team:${activeTeam.id}'),
                teamId: activeTeam.id,
                space: activeTeamSpace,
                prefs: widget.prefs,
                onOpenSession: _select,
                onArchived: () => setState(() => _activeTeam = null),
                onMenu: onMenu,
                waiting: waiting,
                updates: updates,
                tabs: tabs,
                onMissing: _missing,
              )
            : session == null
            ? NewDraft(
                workspace: workspace,
                text: _draftText,
                config: _draftConfig,
                agent: widget.prefs.lastAgent,
                projectId: widget.prefs.lastProject,
                waiting: waiting,
                onMenu: onMenu,
                onMenuLongPress: _jumpNextWaiting,
                updates: updates,
                tabs: tabs,
                onCreated: (session) {
                  _draftConfig.reset(
                    keepStagedPaths: {
                      for (final pill in pillsOf(_draftText.text))
                        if (_draftConfig.stagedUploads.containsKey(pill.path)) pill.path,
                    },
                  );
                  widget.prefs.lastAgent = session.agent;
                  widget.prefs.lastProject = session.projectId;
                  _select(session.id);
                },
                onMissing: _missing,
                onPick: ({agent, projectId}) {
                  if (agent != null) widget.prefs.lastAgent = agent;
                  if (projectId != null) widget.prefs.lastProject = projectId;
                },
                onHistory: () => _openHistory(widget.prefs.lastProject),
                onAddProject: () => unawaited(_openAddProject(serverId: _serverOfProject(widget.prefs.lastProject))),
                onNewTeam: () => unawaited(_openNewTeam(projectId: widget.prefs.lastProject)),
                focusToken: _draftFocusToken,
                // 電腦上會話欄收著時才列「接着之前的对话」。
                prefs: widget.prefs,
              )
            // 最近打開的會話保持掛載（網頁端手機上 3 個）：切回來時草稿、連線、捲動的位置都還在。
            : Stack(
                children: [
                  for (final id in live)
                    if (workspace.session(id) case final item?)
                      () {
                        final isCurrent = id == session.id;
                        final itemSpace = workspace.spaceOf(id)!;
                        final itemProjectName = itemSpace.projects
                            .where((p) => p.id == item.projectId)
                            .firstOrNull
                            ?.name;
                        final itemTeam = workspace.teamOfSession(id);
                        final itemLead = _leadOf(workspace, id);
                        final canUpgrade =
                            workspace.teamInfoOfSession(id) == null && canUpgradeToTeam(itemSpace.sessions, item);
                        final itemRestartCount = restartIds.contains(id) ? restartIds.length : 0;
                        return _MountedTabSlot(
                          key: ValueKey(id),
                          offstage: !isCurrent,
                          session: item,
                          visualState: sessionState(item, now),
                          busy: isSessionBusy(item, now),
                          space: itemSpace,
                          localSpace: local,
                          spaceSnapshot: isCurrent ? SessionSpaceSnapshot.capture(item, itemSpace, local) : null,
                          projectName: itemProjectName,
                          waiting: waiting,
                          visible: isCurrent && _foreground,
                          onScreen: isCurrent && _onScreen,
                          current: isCurrent,
                          mobile: mobile,
                          updates: updates,
                          prefs: widget.prefs,
                          restartCount: itemRestartCount,
                          restoringAll: _restarts.busy,
                          hasTabs: hasTabs,
                          tabsSignature: tabsSignature,
                          team: itemTeam,
                          hasBackToTeam: itemTeam != null && itemLead == null,
                          leadTeamId: itemLead?.id,
                          canUpgrade: canUpgrade,
                          builder: () => SessionScreen(
                            session: item,
                            space: itemSpace,
                            localSpace: local,
                            now: now,
                            waiting: waiting,
                            visible: isCurrent && _foreground,
                            onScreen: isCurrent && _onScreen,
                            current: isCurrent,
                            onMenu: onMenu,
                            updates: updates,
                            onMissing: _missing,
                            prefs: widget.prefs,
                            onSelect: _select,
                            nextWaiting: _nextWaiting,
                            nav: nav,
                            // 手機上「更多操作」的「新建会话」：同一個專案、同一個 CLI（電腦上在會話欄）。
                            onNew: mobile ? () => _openNew(projectId: item.projectId, agent: item.agent) : null,
                            // 會話結束的卡片上的「新会话」：一樣打開首頁、選上這個專案與 CLI。
                            onNewHere: () => _openNew(projectId: item.projectId, agent: item.agent),
                            // 重新連接換好了、恢復開好了：換到新的執行。
                            onReplaced: (next) => _replaced(id, next),
                            onLaunched: _launched,
                            restartCount: itemRestartCount,
                            restoringAll: _restarts.busy,
                            onRestoreAll: local == null ? null : () => _restarts.restoreAll(local, restartIds),
                            onManage: () => _openManage(id),
                            onManagePage: (page) => _openManage(id, page),
                            onUsage: _openUsage,
                            onCompare: (group) => _openCompare(itemSpace, group),
                            // 標籤列跟著看著的那一個會話（換會話時搬過去，拖動、捲動都接著）；藏起來的會話那一行照樣
                            // 留著高度（換回來時對話不必重排）。
                            tabs: !hasTabs ? null : (isCurrent ? tabs : const SizedBox.shrink()),
                            onSettings: (section) =>
                                section == SectionId.update ? _openCoreUpdate() : _settings(section: section),
                            onOpenPoolReplica: (replicaId) =>
                                _settings(section: SectionId.sharedFolders, poolReplicaId: replicaId),
                            onOpenPoolShare: (shareId, shareName) => _settings(
                              section: SectionId.sharedFolders,
                              poolShare: (id: shareId, name: shareName, conflict: false),
                            ),
                            onNewLocalProjectSession: item.ownerProjectId != null
                                ? () => _openNew(projectId: item.ownerProjectId)
                                : null,
                            // 頂欄「⋯」的「标注这个画面…」：截下畫面、標注，放進這個會話的輸入卡。
                            onAnnotate: () => unawaited(_selfAnnotate(id)),
                            team: itemTeam,
                            onBackToTeam: itemTeam != null && itemLead == null ? () => _selectTeam(itemTeam) : null,
                            // 團隊的統籌會話就是團隊頁（團隊模式）。
                            teamLead: itemLead == null
                                ? null
                                : TeamLeadSetup(
                                    teamId: itemLead.id,
                                    onOpenSession: _select,
                                    onArchived: () => setState(() => _activeTeam = null),
                                  ),
                            onUpgradeToTeam: canUpgrade ? () => unawaited(_upgradeSessionToTeam(item)) : null,
                          ),
                        );
                      }(),
                ],
              );
        Sidebar sidebar({required bool mobile}) => Sidebar(
          key: _sidebarKey,
          workspace: workspace,
          activeId: _active,
          // 桌面側欄與 8 頁籤共用真源（_tabs.ids）；手機仍讀 _opened。
          openIds: mobile ? _opened.toSet() : _tabs.ids.toSet(),
          liveIds: liveSet,
          onSelect: (session) => _select(session.id),
          onClose: () => setState(() => _drawer = false),
          onNew: (project) => _openNew(projectId: project?.id),
          onHistory: (project) => _openHistory(project?.id),
          onMissing: _missing,
          onSettings: _settings,
          onSwitchServer: directConnect ? _switchServer : null,
          onRemoved: _removed,
          mobile: mobile,
          browse: mobile || _tabOverviewOpen ? null : _browse,
          folds: _folds,
          onFoldsChanged: _saveFolds,
          restart: restart,
          onHidden: _openHidden,
          // 會話欄的長按、右鍵選單：管理会话、比较方案（推入一頁，抽屜照舊開著，跟網頁端一樣）、关闭（桌面同步關閉頁籤）、
          // 恢復開好了換過去。
          onManage: (session) => _openManage(session.id),
          onCompare: (session, group) {
            final space = workspace.spaceOf(session.id);
            if (space != null) _openCompare(space, group);
          },
          onUnload: mobile ? _unload : (id) => _closeTabs([id]),
          onLaunched: _launched,
          prefs: widget.prefs,
          // 手機上抽屜打開時才看得到（第一次打開時往右露一下動作）。
          onScreen: !mobile || _drawer,
          // 底部的更新與對話解析提示：打開設定「版本与更新」的執行內核、「对话解析」裡那個 CLI；版本號打開「版本与更新」。
          onUpdates: _openCoreUpdate,
          onUpdateAllConfirm: _openUpdateAllConfirm,
          onVersion: () => _settings(section: SectionId.update),
          onParser: (agent) => _settings(section: SectionId.parser, parser: agent),
          activeTeamId: activeTeamScope,
          onSelectTeam: _selectTeam,
          onNewTeam: (project) => unawaited(_openNewTeam(projectId: project?.id)),
          onTeamArchived: (teamId) {
            if (_activeTeam == teamId && mounted) setState(() => _activeTeam = null);
          },
          onInboxCount: (count) {
            if (mounted && _inboxCount != count) setState(() => _inboxCount = count);
          },
        );
        final overviewIds = _effectiveOverviewTabIds();
        final overviewWaitingCount = [
          for (final id in overviewIds)
            if (workspace.session(id) case final item? when needsYou(item)) item,
        ].length;
        final stagedMain = unavailable || incompatible
            ? main
            : TabOverviewStage(
                open: _tabOverviewOpen && overviewIds.isNotEmpty,
                pullProgress: _tabOverviewPull,
                mobile: mobile,
                workspace: workspace,
                prefs: widget.prefs,
                openIds: overviewIds,
                activeId: activeTeam != null ? null : session?.id,
                placeOf: _placeOf,
                titleOf: _tabTitle,
                onSelect: _select,
                onCloseOverview: _closeTabOverview,
                onSetOrder: _setOverviewOrder,
                onCloseTab: (id) => _closeTabs([id]),
                onRestoreTabs: _restoreOverviewTabs,
                bar: tabs == null ? 0 : 46 * desktopPx,
                // 手機沒有翻看；樹的形狀不隨視窗大小變，頁面的狀態都留著。
                child: RowBrowseStage(
                  browse: _browse,
                  workspace: workspace,
                  activeId: _activeTeam == null ? _active : null,
                  top: tabs == null ? 0 : 46 * desktopPx,
                  digests: _browseDigests,
                  child: main,
                ),
              );
        Widget wrapOverviewScope(Widget shell) => overviewIds.isEmpty
            ? shell
            : TabOverviewScope(
                open: _tabOverviewOpen,
                tabCount: overviewIds.length,
                waitingCount: overviewWaitingCount,
                mac: _mac,
                toggle: _toggleTabOverview,
                openOverview: _openTabOverview,
                closeOverview: _closeTabOverview,
                updatePull: _updateTabOverviewPull,
                endPull: _endTabOverviewPull,
                child: shell,
              );
        if (mobile) {
          final androidBodySwipe = !isWebApp && defaultTargetPlatform == TargetPlatform.android;
          final hasInspectorTarget =
              !unavailable && !incompatible && !_tabOverviewOpen && activeTeam == null && session != null;
          return wrapOverviewScope(
            AndroidSidebarGestureExclusion(
              excludeLeft: !_drawer,
              excludeRight: !_drawer && hasInspectorTarget,
              allowBodySwipe: androidBodySwipe,
              child: TapDrawer(
                open: _drawer,
                allowBodySwipe: androidBodySwipe,
                onClose: () => setState(() => _drawer = false),
                // 從螢幕左緣或正文區往右拉出會話欄（跟著手指走），拉開當下收起焦點避免鍵盤干擾。
                onOpen: () {
                  _clearRootBackPrompt();
                  _openDrawer();
                },
                onDragStart: () {
                  _clearRootBackPrompt();
                  FocusManager.instance.primaryFocus?.unfocus();
                },
                panel: sidebar(mobile: true),
                child: stagedMain,
              ),
            ),
          );
        }
        return wrapOverviewScope(
          DesktopShell(
            prefs: widget.prefs,
            waiting: waiting,
            active: _activeTeam ?? _active,
            lifted: _tabOverviewOpen && overviewIds.isNotEmpty,
            hasMainTabBar:
                !unavailable && !(activeTeam != null && activeTeamSpace != null) && (session != null || tabs != null),
            sidebar: sidebar(mobile: false),
            rail: SidebarRail(
              workspace: workspace,
              activeId: _active,
              activeTeamId: activeTeamScope,
              now: now,
              inboxCount: _inboxCount,
              onSelect: (session) => _select(session.id),
              onSelectTeam: _selectTeam,
              onCloseSession: (id) => _closeTabs([id]),
              onExpand: () => widget.prefs.sidebar = true,
              onNew: _openNew,
              onHistory: _openHistory,
              onMissing: _missing,
              onSettings: _settings,
              onSwitchServer: directConnect ? _switchServer : null,
              // 本機有新版本：更新鍵打開設定「版本与更新」的執行內核（跟展開時底部那一行一樣）。
              onUpdates: _openCoreUpdate,
            ),
            child: stagedMain,
          ),
        );
      },
    );
  }
}

/// 保持掛載的會話分頁槽位：
/// - 退居背景（[offstage] 為真）後凍結快取子樹，不再因其他分頁的 20Hz `output` 時間戳每秒重建 20 次；切回眼前時立即刷新。
/// - 位於前景（[offstage] 為假）時，若僅其他會話或本會話的 `lastOutputAt` 推進，而會話欄位、忙碌態與待處理數均未變化，
///   亦沿用既有 [SessionScreen] 實例，避免整棵對話樹無謂重排。
class _MountedTabSlot extends StatefulWidget {
  const _MountedTabSlot({
    super.key,
    required this.offstage,
    required this.session,
    required this.visualState,
    required this.busy,
    required this.space,
    required this.localSpace,
    required this.spaceSnapshot,
    required this.projectName,
    required this.waiting,
    required this.visible,
    required this.onScreen,
    required this.current,
    required this.mobile,
    required this.updates,
    required this.prefs,
    required this.restartCount,
    required this.restoringAll,
    required this.hasTabs,
    required this.tabsSignature,
    required this.team,
    required this.hasBackToTeam,
    required this.leadTeamId,
    required this.canUpgrade,
    required this.builder,
  });

  final bool offstage;
  final Session session;
  final SessionState visualState;
  final bool busy;
  final ServerSpace space;
  final ServerSpace? localSpace;
  final SessionSpaceSnapshot? spaceSnapshot;
  final String? projectName;
  final int waiting;
  final bool visible;
  final bool onScreen;
  final bool current;
  final bool mobile;
  final Object? updates;
  final Prefs prefs;
  final int restartCount;
  final bool restoringAll;
  final bool hasTabs;
  final Object tabsSignature;
  final TeamSummary? team;
  final bool hasBackToTeam;
  final String? leadTeamId;
  final bool canUpgrade;
  final Widget Function() builder;

  @override
  State<_MountedTabSlot> createState() => _MountedTabSlotState();
}

class _MountedTabSlotState extends State<_MountedTabSlot> {
  Widget? _cached;

  @override
  void didUpdateWidget(_MountedTabSlot old) {
    super.didUpdateWidget(old);
    if (widget.offstage && old.offstage) {
      // 背景分頁僅在會話身分、所屬空間、顯示旗標、標籤佔位或統籌歸屬改變時更新，其餘待切回前景時一次刷新。
      if (old.session.id != widget.session.id ||
          !identical(old.space, widget.space) ||
          !identical(old.localSpace, widget.localSpace) ||
          old.visible != widget.visible ||
          old.onScreen != widget.onScreen ||
          old.current != widget.current ||
          old.hasTabs != widget.hasTabs ||
          old.leadTeamId != widget.leadTeamId) {
        _cached = null;
      }
      return;
    }
    if (old.offstage != widget.offstage ||
        !_sameSessionExceptLastOutput(old.session, widget.session) ||
        old.visualState != widget.visualState ||
        old.busy != widget.busy ||
        !identical(old.space, widget.space) ||
        !identical(old.localSpace, widget.localSpace) ||
        old.spaceSnapshot != widget.spaceSnapshot ||
        old.projectName != widget.projectName ||
        old.waiting != widget.waiting ||
        old.visible != widget.visible ||
        old.onScreen != widget.onScreen ||
        old.current != widget.current ||
        old.mobile != widget.mobile ||
        !identical(old.updates, widget.updates) ||
        !identical(old.prefs, widget.prefs) ||
        old.restartCount != widget.restartCount ||
        old.restoringAll != widget.restoringAll ||
        old.hasTabs != widget.hasTabs ||
        old.tabsSignature != widget.tabsSignature ||
        !identical(old.team, widget.team) ||
        old.hasBackToTeam != widget.hasBackToTeam ||
        old.leadTeamId != widget.leadTeamId ||
        old.canUpgrade != widget.canUpgrade) {
      _cached = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final screen = _cached ??= widget.builder();
    return Offstage(
      offstage: widget.offstage,
      // 藏起來的會話不在 Tab 的順序裡（Offstage 不拿掉焦點，按鈕照樣移得到）。
      child: ExcludeFocus(
        excluding: widget.offstage,
        child: TickerMode(enabled: !widget.offstage, child: screen),
      ),
    );
  }
}

bool _sameSessionExceptLastOutput(Session a, Session b) {
  if (identical(a, b)) return true;
  return a.id == b.id &&
      a.projectId == b.projectId &&
      a.title == b.title &&
      a.agent == b.agent &&
      a.executable == b.executable &&
      identical(a.args, b.args) &&
      a.createdAt == b.createdAt &&
      a.status == b.status &&
      a.exitCode == b.exitCode &&
      a.interruptedAt == b.interruptedAt &&
      a.hibernated == b.hibernated &&
      a.terminalTitle == b.terminalTitle &&
      a.agentSessionId == b.agentSessionId &&
      a.replaces == b.replaces &&
      a.parent == b.parent &&
      a.name == b.name &&
      a.topic == b.topic &&
      identical(a.activity?.attention, b.activity?.attention) &&
      identical(a.queue, b.queue) &&
      identical(a.ports, b.ports) &&
      identical(a.goal, b.goal) &&
      a.seenAt == b.seenAt &&
      a.pinnedAt == b.pinnedAt &&
      a.hiddenAt == b.hiddenAt &&
      identical(a.cli, b.cli) &&
      identical(a.worktree, b.worktree) &&
      a.directory == b.directory &&
      identical(a.compare, b.compare) &&
      a.origin == b.origin &&
      a.reviewOf == b.reviewOf &&
      a.aside == b.aside &&
      a.teamId == b.teamId &&
      a.teamName == b.teamName &&
      a.memberName == b.memberName &&
      a.teamRole == b.teamRole &&
      identical(a.approval, b.approval) &&
      a.pendingApprovalCount == b.pendingApprovalCount &&
      identical(a.reconnect, b.reconnect) &&
      a.contextWindow == b.contextWindow &&
      a.server == b.server &&
      a.profile == b.profile &&
      a.automation == b.automation &&
      a.restartEnds == b.restartEnds &&
      a.ownerBackendId == b.ownerBackendId &&
      a.ownerProjectId == b.ownerProjectId &&
      a.poolShareId == b.poolShareId &&
      a.poolReplicaId == b.poolReplicaId &&
      identical(a.hooks, b.hooks);
}
