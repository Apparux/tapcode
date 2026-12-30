// 一個會話的畫面（手機版）：頂部列、對話或終端、下面的輸入區。對應 web/src/SessionView.tsx。
// 會話的串流（輸入權、送出、程序狀態）在這裡開著；最近打開的幾個會話保持掛載（工作區決定），切回來時
// 草稿、連線都還在。
// 終端畫面（terminal_view.dart）、鍵帽列（key_bar.dart）、直接鍵入、終端的大小怎麼告訴後端也在這裡接起來。
// 對話頁不顯示終端畫面：CLI 在等你時一律是卡片上的選項按鈕，讀不到選項時卡片寫「未能识别选项」、給「在终端中处理」
// （切到終端畫面）。提問卡讀不到提問前的說明時從終端讀、少了交出說明的 hook 時可以重新連接，也在這裡接起來。
// 右側欄（inspector.dart）：手機上從右推入的一頁（頂欄的按鈕、從螢幕右緣往左拉），電腦上固定在右邊。
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart' show PointerDeviceKind, VelocityTracker;
import 'package:flutter/rendering.dart' show HitTestResult;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/events.dart' show Link;
import '../../api/models.dart';
import '../../api/stream.dart';
import '../../cli/agy.dart' show agyEffortOfArgs, agyModelOfArgs;
import '../../cli/agy_auto_mode.dart' show agyDisplayMode;
import '../../cli/agy_permissions.dart';
import '../../cli/agy_session.dart' show agyLabelEffort, agySlugEffort, isAgyAuthenticatingStatusLine;
import '../../state/config_doc.dart';
import '../../state/control_identity.dart';
import '../../cli/session.dart' show LastSettings;
import '../../cli/types.dart' show RewindOutcome;
import '../../logic/pet.dart' show PetMood, PetPerch, petPerch;
import '../../logic/queue_source.dart' show teamBlocker, teamCounts, teamQueue, userQueue;
import '../../logic/agent_kinds.dart';
import '../../logic/answered_wait.dart';
import '../../logic/approval_flow.dart'
    show
        screenInputFailure,
        ApprovalFailureKind,
        ApprovalRoute,
        WaitGrace,
        approvalBody,
        approvalFailure,
        approvalPlan,
        screenApprovalsOwned;
import '../../logic/ask_lead.dart';
import '../../logic/cli_menu.dart' show MenuKind, MenuStep, menuKey, menuLabel, parseMenu, samePrompt;
import '../../logic/agent_launch.dart';
import '../../logic/aside.dart' show quoteBlock, withQuote;
import '../../logic/away.dart';
import '../../logic/context_detail.dart';
import '../../logic/cpa_quota.dart' show cpaPoolLimits;
import '../../logic/control_reclaim.dart'
    show arrivedFromOther, controlAway, isHttpInputControlDenied, sanitizeControlDenialMessage, streamProbeTimeout;
import '../../logic/dev_preview.dart'
    show previewDockRange, previewDockWidth, previewDockable, previewWidthInitial, previewWidthOf;
import '../../logic/format.dart' hide clock;
import '../../logic/git.dart';
import '../../logic/new_session.dart' show basename;
import '../../logic/paths.dart' show isAbsolutePath, isHomeRelativePath;
import '../../logic/devices.dart' show deviceSummary;
import '../../logic/inspector.dart';
import '../../logic/inspector_layout.dart';
import '../../logic/shell_dock.dart';
import '../../logic/limits.dart';
import '../../logic/machine.dart';
import '../../logic/review.dart';
import '../../logic/session_actions.dart';
import '../../logic/steer.dart' show stripLeaderPreface;
import '../../logic/subagents.dart' show DockSubagentsTracker, Subagent, SubagentState;
import '../../logic/title.dart';
import '../../logic/worktree.dart' show liveWorktree, sessionWorkPath;
import '../../logic/export_chat.dart' show ExportMeta;
import '../../logic/keys.dart';
import '../../logic/jump.dart' show searchJumpKey;
import '../../logic/transcript.dart' show Item, MessageOrigin, UserItem, modelLabel, planTasks, toolAnswered;
import '../../logic/view_prefs.dart' show chatColumn;
import '../../logic/dispatch.dart' show dispatchedFrom;
import '../../logic/steps.dart' show chatLive;
import '../../logic/seen.dart' show reconcileAttention;
import '../../logic/work_dock.dart' show WorkDockDispatchSummary, workDockOf;
import '../../logic/yarn.dart' show WeaveDyes;
import '../../logic/turn_result.dart' show latestFinished, testStatus, turnResult;
import '../../logic/composer.dart';
import '../../logic/secret_env.dart';
import '../../logic/send_confirm.dart' show confirmUnknownSend, newlyQueued, queueUnconfirmedNotice, queuedIdsWithText;
import '../../logic/settings_nav.dart' show SectionId;
import '../../logic/backend_info.dart' show BackendInfo;
import '../../logic/pool.dart';
import '../../logic/project_actions.dart' show shellsOf;
import '../../logic/servers.dart' show RemoteServer, isIdleDisconnected;
import '../../logic/status_overview.dart' show workCounts;
import '../../state/ui_card_draft.dart';
import '../../state/servers.dart' show Server;
import '../../logic/team.dart' show TeamSummary, teamSummaryText, teamWatchdogSupported;
import '../../logic/team_session.dart'
    show LeaderPromptKind, LeaderRounds, LeaderTab, leaderPrompt, squashTeamText, looksLikeTeamSystemHead;
import '../../logic/preview_feedback.dart' show ComposerFeedback, devDraftKey, withFeedback;
import '../../plugins/composer_addons.dart';
import '../../plugins/host.dart' show PluginHost, cpaQuotaPlugin;
import '../../plugins/lang_convert/folding.dart' show foldWithLangConvert;
import '../../platform/gesture_exclusion.dart' show AndroidGestureExclusionScope;
import '../../platform/open_url.dart';
import '../../platform/paste_files.dart' show PastedFile;
import '../../platform/photo_album.dart'
    show canShareImage, saveImageActionLabel, saveImageToAlbumOrDisk, savedImageActionLabel, shareImageBytes;
import '../../platform/platform.dart' show copyPng;
import '../../state/cli_menu_controller.dart' show MenuOpen, poll;
import '../../state/client_memory.dart';
import '../../state/client_update.dart';
import '../../state/cpa_quota.dart';
import '../../state/git_feed.dart';
import '../../state/git_runner.dart';
import '../../state/notice_feeds.dart' show UpdateFeed;
import '../../state/plugins.dart' show PluginStore;
import '../../state/prefs.dart';
import '../../state/render_timing.dart';
import '../../state/session_digest.dart';
import '../../state/session_handles.dart';
import '../../state/session_requests.dart';
import '../../state/session_terminal.dart';
import '../../state/steer_watch.dart';
import '../../state/terminal_preload.dart';
import '../../state/transcript_feed.dart';
import '../../state/unsent_watch.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/context_menu.dart';
import '../../ui/controls.dart';
import '../../ui/drop_menu.dart' show DropMenu, LevelsPage;
import '../../ui/float_portal.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/glyph.dart';
import '../../ui/icon.dart';
import '../../ui/image_viewer.dart' show showImageViewer;
import '../../ui/keyboard_bar.dart' show KeyboardLift;
import '../../ui/markdown.dart';
import '../../ui/notch_frame.dart' show NotchPage;
import '../../ui/option_menu.dart' show OptionChip, OptionMenu;
import '../../ui/outset.dart';
import '../../ui/page_sheet.dart' show showPageSheet;
import '../../ui/panel_motion.dart' show panelSimulation, panelReleaseVelocity;
import '../../ui/pet.dart';
import '../../ui/pull_up.dart';
import '../../ui/resize_handle.dart';
import '../../ui/status_popover.dart';
import '../../ui/swipe_lock.dart' show SwipeLock;
import '../../ui/swipe_yield.dart' show SwipeYield, hitsTextInput;
import '../../ui/theme_surface.dart';
import '../../ui/toast.dart';
import '../../ui/ui_scale.dart';
import '../../ui/view_prefs.dart';
import '../../widgets/team_system_message.dart' show sessionSystemRailText, sessionSystemUserItem;
import '../actions_sheet.dart';
import '../aside_sheet.dart';
import '../client_memory_sheet.dart' show showClientMemorySheet;
import '../dispatch_sheet.dart';
import '../export_sheet.dart';
import '../review_sheet.dart';
import '../session_usage_sheet.dart';
import '../settings/pool_detail.dart' show showPoolConflictSheet;
import '../settings/pool_push_sheet.dart' show showPoolPushSheet;
import 'approval.dart';
import 'away_card.dart';
import 'branch_menu.dart';
import 'chat_images.dart' show MarkdownImage;
import 'command_sheet.dart';
import 'rewind_menu.dart';
import 'composer.dart';
import 'conversation.dart';
import 'copy_sheet.dart';
import 'dev_ports.dart' show DevPortChip;
import 'dev_preview.dart';
import 'files_panel.dart' show showFilePreviewSheet;
import 'git_menus.dart';
import 'dispatch_dock.dart';
import 'drop_hint.dart' show DropUpload, SessionDrop, dropUploadOfPasted;
import 'handoff.dart';
import 'inspector.dart';
import 'link_pill.dart';
import 'inspector_parts.dart' show InspIconButton;
import 'result_panel.dart' show ResultActions;
import 'add_menu.dart';
import 'context_panel.dart';
import 'goal.dart';
import 'file_annotator.dart';
import 'image_markup.dart';
import 'machine_panel.dart';
import 'memory_guard_card.dart';
import 'more_panel.dart';
import 'plugin_menu.dart' show PluginMenuList, pluginSummary;
import 'more_menu.dart';
import 'overview_panel.dart';
import 'pool_sync_panel.dart';
import 'queue_panel.dart';
import 'reconnect_note.dart';
import 'secret_env_card.dart';
import 'session_options.dart';
import 'share_image_menu.dart' show ShareSetup;
import 'shell_dock.dart';
import 'status_row.dart';
import 'worktree_setup_note.dart';
import '../team/team_inspector.dart' show TeamInspectorTab;
import '../team/team_dashboard.dart' show TeamDashboardView;
import '../team/team_flow.dart' show TeamFlowView;
import '../team/team_flow_diagram.dart' show TeamFlowDiagramView, TeamFlowMobilePlanGateBar;
import '../team/team_lead.dart';
import '../team/team_lead_tabs.dart';
import '../team/team_live.dart';
import '../team/team_pill.dart';
import 'subagent_preview.dart';
import 'swipe_title.dart';
import 'terminal_queue.dart';
import 'terminal_view.dart';
import 'key_bar.dart';
import 'topbar.dart';

/// 輸入卡上的設定：審批模式（CLI 的值）、模型（顯示的名稱）、思考強度（CLI 的值）、快速模式。
typedef _Options = ({String? mode, String model, String? effort, bool fast});

/// 「+」的上傳圖片、上傳文件叫出的選擇器（一次可以選好幾個）。iOS 相簿裡的照片多半是 HEIC，CLI 讀不了：選圖片時
/// 請相簿給相容的格式（系統轉成 JPEG，避免 file_picker 預設取回原始 HEIC）。上傳文件走「文件」App，照原樣。
@visibleForTesting
Future<List<PlatformFile>> pickUploads({required bool images}) => FilePicker.pickFiles(
  type: images ? FileType.image : FileType.any,
  darwinOptions: images
      ? const DarwinOptions(assetRepresentationMode: DarwinAssetRepresentationMode.compatible)
      : const DarwinOptions(),
);

/// 做完了的回報（「已切换：…」）在輸入卡上方留這麼久就自己收起（web/src/useSession.ts 的 FLASH_MS）。
const flashDuration = Duration(seconds: 4);

/// 頁面上的提示列出現、收起讓終端塞得下的列數變了（視窗大小、鍵盤與字級都沒變）時，穩定多久才回報給後端。
const terminalViewSettle = Duration(milliseconds: 1500);

/// 列數一直在變（例如輸入卡逐行變高）時，從第一次變化起最多等多久就回報，免得一直不回報。
const terminalViewMaxWait = Duration(seconds: 5);

class SessionScreen extends StatefulWidget {
  const SessionScreen({
    super.key,
    required this.session,
    required this.space,
    this.localSpace,
    required this.now,
    required this.waiting,
    required this.visible,
    this.onScreen,
    this.current,
    required this.onMenu,
    required this.onMissing,
    this.prefs,
    this.onNew,
    this.onNewHere,
    this.onSelect,
    this.nextWaiting,
    this.nav,
    this.onReplaced,
    this.onLaunched,
    this.restartCount = 0,
    this.restoringAll = false,
    this.onRestoreAll,
    this.onManage,
    this.onManagePage,
    this.onUsage,
    this.onCompare,
    this.tabs,
    this.onSettings,
    this.updates,
    this.onAnnotate,
    this.team,
    this.onBackToTeam,
    this.onUpgradeToTeam,
    this.onOpenPoolReplica,
    this.onOpenPoolShare,
    this.onNewLocalProjectSession,
    this.teamLead,
  });

  /// 點擊共享同步浮層或衝突提示條的「查看同步详情」時打開副本詳情頁（傳入副本 ID）。
  final ValueChanged<String>? onOpenPoolReplica;

  /// A 端遠端會話同步浮層點擊「共享详情」時打開本機 A3 共享詳情頁（傳入共享 ID 與名稱）。
  final void Function(String shareId, String shareName)? onOpenPoolShare;

  /// A 端遠端會話同步浮層點擊「在本机新建会话」時，帶入本機擁有方專案進入新會話頁。
  final VoidCallback? onNewLocalProjectSession;

  /// 這個會話是某個團隊的統籌：畫成團隊頁（團隊模式，見 pages/team/team_lead.dart）。
  final TeamLeadSetup? teamLead;

  /// 若本會話隸屬某個活躍團隊，頂欄下方顯示精簡折返條以便一鍵返回團隊群聊。
  final TeamSummary? team;
  final VoidCallback? onBackToTeam;

  /// 尚未歸屬團隊時，「更多操作」裡提供「升级为团队协作…」入口。
  final VoidCallback? onUpgradeToTeam;

  /// 打開設定的某一類（狀態列「更多」裡插件那一層的「管理插件」打開「插件」）；null 是設定的首頁（頂欄「⋯」的「设置」）。
  final ValueChanged<SectionId?>? onSettings;

  /// 頂欄「⋯」的「标注这个画面…」（工作區給：截下畫面、標注，放進這個會話的輸入卡，見 lib/pages/self_annotate.dart）。
  final VoidCallback? onAnnotate;

  /// 本機的更新摘要：手機上頂欄的選單鈕沒有角標時，有新版可以更新就畫一個小點（網頁端 SessionView 的 `update`）；電腦版不給。
  final UpdateFeed? updates;

  /// 打開「比较方案」（狀態列的「方案 A」：那一組的 compare.id）。
  final ValueChanged<String>? onCompare;

  /// 電腦上的標籤列（工作區給看著的那一個會話）：頂欄換成標籤列那一行，按鈕併在標籤右邊（topbar.dart 的 `tabs`）。
  final Widget? tabs;

  /// 打開「管理会话」的某一頁（右側欄「详情」的「配置」「权限与设置」：profile、permissions、files）。
  final ValueChanged<String>? onManagePage;

  /// 打開「管理会话」（頂欄「⋯」的「管理会话…」；工作區給，它有會話清單、刪除後離開這個會話）。
  final VoidCallback? onManage;

  /// 打開本機的「用量统计」（「整体状况」小框最下面的入口）。
  final VoidCallback? onUsage;

  final Session session;
  final ServerSpace space;

  /// 主導端本機根伺服器空間（檢視中轉遠端內核上的池化會話時，用於代理同步操作與直達本機處理衝突）。
  final ServerSpace? localSpace;
  final int now;
  final int waiting;

  /// 正在看（是選中的會話且 App 在前景 `resumed`：決定後端通知抑制、已讀標記、離開摘要與自動聚焦）。
  final bool visible;

  /// 顯示在螢幕上（是選中的會話且視窗未隱藏，含切到 Finder 或其他視窗時的 `inactive`；未提供時照 [visible]）。
  final bool? onScreen;

  /// 是目前選中的會話分頁（與 App 是否在前景脫鉤，讓視窗失焦時仍能從 Finder 或外部視窗直接拖入檔案；未提供時照 [visible]）。
  final bool? current;

  /// 打開會話欄（手機）；電腦版是 null。
  final VoidCallback? onMenu;
  final ValueChanged<String> onMissing;

  /// 這台裝置的偏好（CLI 選單的「只用于这个会话」、終端字號）。
  final Prefs? prefs;

  /// 手機上「更多操作」的「新建会话」：在同一個專案、用同一個 CLI 新建（電腦上在會話欄）。
  final VoidCallback? onNew;

  /// 會話結束的卡片上的「新会话」：打開新會話的首頁，選上同一個專案、同一個 CLI（手機、電腦都有）。
  final VoidCallback? onNewHere;

  /// 切到別的會話（「整体状况」裡在等你的會話）。
  final ValueChanged<String>? onSelect;

  /// 處理完批准之後對話最後寫的「下一个待处理」：現在下一個在等處理的是誰、怎麼打開（工作區照全域巡檢算）；沒有時是 null。
  final ({String title, VoidCallback open})? Function()? nextWaiting;

  /// 手機上頂欄的標題左右滑換到會話欄裡相鄰的會話（工作區給；電腦版沒有）。
  final TopbarNav? nav;

  /// 重新連接現在就換好了：取代這個會話的新會話（工作區先放進清單，再照接替的關係換過去）。
  final ValueChanged<Session>? onReplaced;

  /// 「恢复这段对话」「继续最近的对话」開好了新的執行（帶著 replaces）：工作區換過去。
  final ValueChanged<Session>? onLaunched;

  /// 這次後端重啟停掉了幾個會話（這一個也是其中之一時；不是時為 0）、正在一個一個恢復、全部恢復（工作區給，見
  /// state/restarts.dart）：「已中断」的卡片多一顆「全部恢复（N 个）」。
  final int restartCount;
  final bool restoringAll;
  final VoidCallback? onRestoreAll;

  @override
  State<SessionScreen> createState() => _SessionScreenState();
}

class _SessionScreenState extends State<SessionScreen> with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final SessionStream _stream;

  /// 跟 PTY 同大小的終端畫面：對話會話預設 L0（120 行），純終端會話預設 L1（1,500 行），按需升至 L2（5,000 行）。
  late final terminal = SessionTerminal(
    maxLines: hasTranscript(widget.session.agent) ? chatTerminalLines : interactiveTerminalLines,
  );

  /// 終端緩衝層級：0 = L0（32 KB / 120 行），1 = L1（256 KB / 1,500 行），2 = L2（5,000 行完整回放）。
  late var _terminalTier = hasTranscript(widget.session.agent) ? 0 : 1;
  var _loadingOlderTerminal = false;
  FullReplay? _tier1Fetch;
  late final ClientSessionMemoryProbe _memoryProbe = _SessionMemoryProbe(this);

  /// 測試用：當作這個會話的串流剛收到 `screen` 訊息（測試裡串流連不上後端）。
  @visibleForTesting
  void debugStreamScreen(ScreenWait? screen) => setState(() => _stream.screen = screen);

  /// ⚡ 送進 CLI 與空閒直接送出、還沒出現在紀錄裡的訊息（state/steer_watch.dart）。
  late final _steers = SteerWatch()..addListener(_watchChanged);

  /// 統籌頁「对话」「团队动态」兩個分頁共用同一個工作膠囊與同一張目前命令小卡的鍵，切換分頁時保留動畫、計時與展開狀態。
  final _sharedLivePillKey = GlobalKey(debugLabel: 'shared-live-pill');
  final _sharedWorkDockKey = GlobalKey(debugLabel: 'shared-work-dock');

  /// 統籌空閒直發剛建立的「已发送」氣泡與送出前既有的佇列 ID：僅用於識別送達瞬間 CLI 剛好轉忙改由佇列承接的情境，
  /// 下一次排隊送出或該氣泡落地即清除，避免影響先前已送進 CLI 的同文字氣泡。
  ({String id, Set<String> beforeIds})? _leaderSentCheck;

  /// 工作膠囊下方活動區（工作小卡＋派工／子代理）是否整合收合為單行摘要列；null 表示依版型預設（手機收合、電腦展開）。
  /// 統籌頁「对话」與「团队动态」兩個分頁共用此狀態，切換分頁不重置，切換會話時重置為預設。
  bool? _workAreaCollapsed;

  /// 輸入卡上方小卡中正在運行與短暫保留的子代理追蹤器。
  final _dockSubagents = DockSubagentsTracker();
  var _subagentDockShown = false;
  var _subagentDockCounts = (0, 0);
  Timer? _subagentDockExpiry;

  void _scheduleSubagentDockExpiry(int now) {
    _subagentDockExpiry?.cancel();
    _subagentDockExpiry = null;
    final expiry = _dockSubagents.nextExpiry(now);
    if (expiry == null) return;
    _subagentDockExpiry = Timer(expiry + const Duration(milliseconds: 50), () {
      if (!mounted) return;
      final feed = _feed;
      final list = feed == null
          ? const <Subagent>[]
          : _dockSubagents.sync(feed.subagents, clock.now().millisecondsSinceEpoch);
      final has = list.isNotEmpty;
      final counts = (list.length, list.where((agent) => agent.state == SubagentState.running).length);
      if (has != _subagentDockShown || counts != _subagentDockCounts) {
        setState(() {
          _subagentDockShown = has;
          _subagentDockCounts = counts;
        });
      }
      _scheduleSubagentDockExpiry(clock.now().millisecondsSinceEpoch);
    });
  }

  /// 送出後還留在 CLI 輸入框裡的訊息：輸入卡上方的提示與「按回车送出」（state/unsent_watch.dart）。
  late final _unsent = UnsentWatch(read: terminal.lines)..addListener(_unsentChanged);

  /// 對應目前 [_unsent] 追蹤中的待落地氣泡 ID：一旦未送出提示出現，直接移除該氣泡以免同時顯示「已发送」與「没有送出」。
  String? _unsentPendingId;

  void _watchChanged() {
    if (mounted) setState(() {});
  }

  void _unsentChanged() {
    if (_unsent.shown) {
      final id = _unsentPendingId;
      if (id != null) {
        _unsentPendingId = null;
        _steers.remove(id);
      }
    } else if (_unsent.pending == null) {
      _unsentPendingId = null;
    }
    if (mounted) setState(() {});
  }

  var _compacting = false;
  String? _limitNotice;
  String? _dismissedLimit;
  String? _lastAutoFilledSnippet;
  final _dismissedWorktreeSetup = <String>{};
  Timer? _progressTimer;

  void _terminalProgress() {
    final adapter = cliOf(widget.session.agent);
    final readCompact = adapter?.compacting;
    final readLimit = adapter?.limitNotice;
    if ((readCompact == null && readLimit == null) || _progressTimer != null) return;
    // 連續輸出也定時讀取，不能用防抖等輸出停止；只在狀態切換時重建畫面。
    _progressTimer = Timer(const Duration(milliseconds: 120), () {
      _progressTimer = null;
      if (!mounted) return;
      final lines = terminal.lines();
      final nextCompact = readCompact?.call(lines) ?? false;
      final nextLimit = readLimit?.call(lines);
      final clearedDismiss = nextLimit == null ? null : _dismissedLimit;
      if (nextCompact != _compacting || nextLimit != _limitNotice || clearedDismiss != _dismissedLimit) {
        setState(() {
          _compacting = nextCompact;
          _limitNotice = nextLimit;
          _dismissedLimit = clearedDismiss;
        });
      }
    });
  }

  /// 輸入卡上的審批模式、模型、強度選單與 CLI 自己的選單（見 session_options.dart）。
  late final SessionOptions _settings;

  /// 斜杠命令：內建的，加上執行機器上讀得到的項目命令、個人命令與技能（網頁端的 useCommands）。
  late List<SlashCommand> _commands = mergeCommands(widget.session.agent, const []);
  DateTime? _commandsLoadedAt;

  /// 「+」、貼上或拖放正在上傳，以及上傳途中接著排進來的批次（避免上傳中再貼上或拖入時被無聲略過）。
  var _uploading = false;
  final _uploadQueue = <({List<DropUpload> files, bool focus})>[];

  static bool _isLifecycleHidden(AppLifecycleState? state) => switch (state) {
    AppLifecycleState.hidden || AppLifecycleState.paused || AppLifecycleState.detached => true,
    _ => false,
  };

  bool get _onScreen =>
      (widget.onScreen ?? widget.visible) && !_isLifecycleHidden(WidgetsBinding.instance.lifecycleState);
  bool get _current => widget.current ?? widget.visible;

  /// 這次打開時上傳的檔案內容（路徑 → 內容，最近幾個）：標注時不必再向伺服器讀（網頁端的 uploadedUrl）。
  final _uploaded = <String, Uint8List>{};

  /// 狀態列上開著的小框。
  StatusPart? _statusOpen;

  /// 單會話上下文上限的樂觀覆寫（送出 PUT /sessions/{id}/context-window 到推送回來前立即反映）。
  /// [pendingReconnect] 標記是否屬於忙碌會話排定重連，便於使用者取消重連或重連失敗時即時清除。
  ({bool set, int? value, bool pendingReconnect})? _contextWindowOverride;
  var _updatingContextWindow = false;
  ({String? model, String? effort})? _reconnectingModel;

  /// 執行內核支援單會話上下文上限時，離線或執行中且未持有輸入權的唯讀分頁停用分段切換。
  bool get _contextWindowLimitDisabled =>
      widget.space.capabilities['sessionContextWindow'] == true && (!_online || (_running && !_stream.mine));

  /// 這個會話目前套用的自訂上下文上限（null 代表自動）。
  int? get _effectiveSessionContextWindow {
    final override = _contextWindowOverride;
    if (override != null && override.set) return override.value;
    if (widget.space.capabilities['sessionContextWindow'] == true) {
      return widget.session.contextWindow;
    }
    return widget.session.contextWindow ?? widget.prefs?.sessionContextWindow(widget.session.id);
  }

  /// 看著的本機插件清單（打開時那一份）。
  PluginStore? _plugins;

  /// CPA 帳號池額度狀態（僅在啟用 cpa-quota 插件時訂閱並載入）。
  CpaQuotaStore? _cpa;

  void _syncCpa() {
    if (!cpaQuotaPlugin.value) {
      _cpa?.removeListener(_rebuild);
      _cpa = null;
      return;
    }
    final next = cpaQuotaStoreOf(widget.space.api, widget.session.agent);
    if (!identical(_cpa, next)) {
      _cpa?.removeListener(_rebuild);
      _cpa = next..addListener(_rebuild);
    }
    unawaited(_cpa!.load());
  }

  void _cpaPluginChanged() {
    _syncCpa();
    _rebuild();
  }

  /// 對話資料來源給的在跑的子代理（像素寵物的小幫手）。
  List<String> _crew = const [];

  /// 上一次串流通知時連著沒有：剛連上（含重新連上）才送 presence。
  var _wasOnline = false;

  /// 對話紀錄（有對話視圖的 CLI 才有）。
  TranscriptFeed? _feed;

  /// 狀態列要的：工作目錄的 git 狀態（看得到時才跟著推送）、停止看本機資源與今天花費的函式。
  GitFeed? _git;

  /// 狀態列擠的時候收起了哪些（StatusRow 排版之後告訴這裡）：收起的設備、插件、本机放進「更多」的小框。
  Set<StatusPart> _statusFolded = const {};
  late final _statusGitRunner = GitRunner(widget.space, widget.session.id, _git);
  VoidCallback? _unwatchMachine;
  VoidCallback? _unwatchUsage;

  /// 輸入卡打 @ 引用檔案（網頁端 SessionView 的 useProjectFiles）：專案的檔案清單打了 @ 才讀（還沒讀到是 null），讀過
  /// 之後改動一變就重讀；上一次看到的 git 狀態（比對有沒有變）。
  List<String>? _projectFiles;
  var _wantFiles = false;
  var _filesLoading = false;

  /// 讀的期間改動又變了：讀完再讀一次。
  var _filesAgain = false;
  String? _gitSeen;
  final _draft = TextEditingController();
  final _focus = FocusNode();
  late final _uiCardDraft = UiCardDraftController(textController: _draft, onFocus: _focus.requestFocus);

  // ── 右側欄（inspector.dart）：分頁與範圍依會話記在記憶體裡；手機上推入的那一頁拿最新的資料（每次畫完更新）。 ──
  late final _inspectorView = inspectorViewOf(widget.session.id);
  ValueNotifier<InspectorData>? _inspectorData;
  InspectorRoute? _inspectorRoute;

  /// App 到了背景（切到別的 App）：看不見不是因為換了會話。測試裡沒有這個狀態時當成在前景。
  static bool get _inBackground => switch (WidgetsBinding.instance.lifecycleState) {
    AppLifecycleState.inactive || AppLifecycleState.hidden || AppLifecycleState.paused => true,
    _ => false,
  };

  /// 電腦上沒有偏好可存時右側欄開著沒有。
  var _inspectorOpen = false;

  /// 從螢幕右緣或正文區往左拉出右側欄（手機）：手指按下的位置與時刻、拉出了多少、是否自正文區起手。
  ({Offset start, double initial, int pointer, VelocityTracker velocity, bool fromBody})? _edge;
  var _edgeDx = 0.0;
  Duration _edgeMoveAt = Duration.zero;
  final _edgeTouches = <int>{};
  var _edgeMotion = 0;

  /// 從右緣拉出：判定為橫向時讓底下的對話、終端停止上下捲（ui/swipe_lock.dart），並禮讓寬表格／橫向圖片列。
  final _edgeLock = SwipeLock();
  final _scrollYield = _HorizontalSwipeYield();

  /// 事件連線最近一次觀測到的狀態（同步頂欄與斷線提示，消除假在線）。
  late Link _spaceLink = widget.space.link;
  late Link _wakeObservedLink;

  /// 地鐵離線暫存待發草稿：斷線時暫存於記憶體，恢復在線且取得輸入權後自動提交。
  String? _offlineStash;
  var _flushingStash = false;

  /// 「私密写入 .env」卡片是否展開，以及每次開啟的序號（確保每次打開、切換會話都建立全新狀態並清空舊記憶體）。
  var _secretCardOpen = false;
  var _secretCardEpoch = 0;

  void _openSecretEnvCard() {
    if (!mounted) return;
    if (_focus.hasFocus) _focus.unfocus();
    setState(() {
      if (_direct) _direct = false;
      _secretCardOpen = true;
      _secretCardEpoch++;
    });
  }

  void _closeSecretEnvCard() {
    if (!_secretCardOpen) return;
    if (mounted) {
      setState(() => _secretCardOpen = false);
    } else {
      _secretCardOpen = false;
    }
  }

  void _onSecretEnvSaved(SecretEnvSaved saved) {
    final next = appendSecretReceiptToDraft(_draft.text, name: saved.name, file: saved.file);
    setState(() => _secretCardOpen = false);
    _draft.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    if (!UiScale.touchOf(context)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _canInput) _focus.requestFocus();
      });
    }
  }

  /// 輸入卡上的插件（lib/plugins/composer_addons.dart）：這個畫面建立、收掉。
  late final List<ComposerAddon> _addons;

  /// 團隊模式（[SessionScreen.teamLead]）：團隊的資料、成員卡片、收件人與送出。
  TeamLead? _team;

  /// 團隊焦點編輯中暫時保持解鎖：避免編輯 `@成员` 草稿時刪掉前綴中途反鎖，待失焦或清空後再鎖。
  var _teamEditingMember = false;

  /// 對話視圖實際顯示的工作小卡狀態（扣除與末尾展開步驟重複的執行中命令後）；null 時照時間軸估算。
  bool? _conversationDockShown;

  /// 中轉或次要直連遠端伺服器名稱；主伺服器（本機）為 null。
  String? get _remoteMachineName {
    if (widget.space.relay == null && !widget.space.direct) return null;
    final name = (widget.space.remote?.name ?? widget.space.server.name).trim();
    return name.isEmpty ? '服务器' : name;
  }

  String get _machineLabel => _remoteMachineName ?? '本机';

  /// 草稿與送出歷史記在哪：團隊模式照團隊記（統籌換了會話也不丟），其他照會話。
  String get _draftKey => switch (widget.teamLead) {
    final team? => 'team:${team.teamId}',
    null => widget.session.id,
  };

  /// 輸入卡上的像素寵物：跟工作膠囊聯絡的那一份、牠跟著的輸入卡右上角、輸入卡本身（量範圍用）。
  final _petStage = PetStage();
  final _petLink = LayerLink();

  /// 「另一台设备正在输入」的卡片跟著輸入卡的正中間（畫在會話畫面最上層，見 build）。
  final _handoffLink = LayerLink();
  final _petHost = GlobalKey(debugLabel: 'pet-host');

  /// 鍵帽列（寵物蹲在它上面時，走路的範圍、膠囊在哪照它量；網頁端的 `.keybar`）。
  final _keysHost = GlobalKey(debugLabel: 'pet-keys');
  var _view = StageView.chat;

  // ── 終端畫面（terminal_view.dart）：直接鍵入、黏滯的 Ctrl/Alt、塞得下的大小、閱讀版。 ──
  final _termFocus = FocusNode(debugLabel: 'terminal');
  final _termKey = GlobalKey<TerminalStageState>();

  /// 直接鍵入：鍵盤打的字直接送進終端（輸入卡藏起來，狀態列最左邊一顆「直接键入」）。
  var _direct = false;

  /// 電腦上第一次真正能輸入時已經把焦點放進輸入卡了（網頁端 Composer 的 autoFocus，一個會話畫面只做一次）。
  var _autoFocused = false;

  /// 電腦：按了「返回输入框」，記住你要用輸入卡（不再自動換回直接鍵入）。
  var _composing = false;

  /// 鍵帽的黏滯 Ctrl、Alt（只作用於下一個鍵）。
  Modifiers _modifiers = noModifiers;

  /// 這台的終端區塊塞得下的欄列數（終端畫面量的）；上一次告訴後端的（`view`）。
  ({int cols, int rows})? _fit;
  String? _viewSent;

  /// 上一次回報（或確認大小沒變）時的視窗大小、鍵盤高度與終端字級（[_syncTerminal]）：這些沒變、欄數也沒變，只是頁面上的
  /// 提示列、輸入卡讓終端塞得下的列數變了時，等列數穩定 [terminalViewSettle]（每次變化重新計時，最多 [terminalViewMaxWait]）
  /// 才回報，免得 PTY 跟著來回改大小（agy 每次改大小都整屏清除重印）。
  String? _viewCause;
  Timer? _viewSettle;
  Timer? _viewMaxWait;

  /// 已回報的欄數與列數；等著回報的那一個大小（列數變了、還在等穩定）。
  int? _viewCols;
  int? _viewRows;
  String? _viewPending;

  /// 終端比這台寬、改用閱讀版。
  var _reading = false;

  /// 版面是手機版（從頭接上時要不要只拿最近一段照它：手機只看對話時只拿一段）。
  var _mobileLayout = true;

  /// 輸入框有焦點、有字（正在打字時收起鍵帽，把高度讓給終端）。
  var _typing = false;
  var _composerFocused = false;

  /// 上一次回報給 CLI 的焦點（DECSET 1004）。
  bool? _focusReported;

  /// 按了「切换到这台」、還沒拿到輸入權：先解除變灰（輸入框才放得進焦點），4 秒還沒拿到就回到變灰。
  var _switching = false;
  Timer? _switchTimer;

  /// 會話串流中斷超過 4 秒（網頁端 SessionView 的 grace）才浮出「连接已断开，正在重试」，短暫重連時不閃現。
  var _grace = false;
  Timer? _graceTimer;

  /// CLI 剛送出的提醒，在回應（任何輸入）之前都算待處理；輸入卡送出前會先確認。
  Attention? _pending;
  var _answered = 0;

  /// 卡片上答過的那一次等你（見 logic/answered_wait.dart）：答完到 CLI 回報新的狀態之前不再顯示在等你，最多 5 秒。
  AnsweredWait? _answeredWait;
  Timer? _answeredTimer;

  /// 已經收起的提問卡（Codex：紀錄裡出現那一步的結果就交回 terminal），不重複送。
  String? _closedAsk;

  /// 卡片上作答失敗（終端畫面審批的 409 之類，見 logic/approval_flow.dart 的 [approvalFailure]）：哪一個請求、哪一種、寫在卡片上
  /// 的原因。換了請求就清掉；「无法确认」的卡片收起了，原因改寫在輸入卡上方。
  ({String id, ApprovalFailureKind kind, String text})? _failure;

  /// 「要到终端处理」（409 `approval_terminal_required`）且卡片已收起時，顯示在本會話輸入卡上方的提示條。
  /// 掛在會話頁內的 [DockNote] 而不走全域 Toast，確保切到別的會話時不會浮在別的頁面上、也不會切錯會話。
  String? _terminalNotice;

  /// 作答失敗後先按不下的期限（已處理、提示已變化、正在處理）：到了照舊能按，免得後端沒換卡時一直卡著。
  Timer? _failureTimer;

  /// 等你的寬限（agy 的確認面板還沒解析出卡片時先不寫「终端里有选项在等你选择」，見 [WaitGrace]）與寬限到期時重畫。
  final _waitGrace = WaitGrace();
  Timer? _waitGraceTimer;

  /// 卡片上寫的 CLI 正在做的那一步（紀錄的 open）：變了才重畫。
  String? _openKey;

  /// 「恢复这段对话」送出中（按鈕轉圈、按不下）。
  var _launching = false;

  /// 在這個畫面忽略的是哪一次的重新連接提示（沒有偏好可存時也照它收起）。
  String? _reconnectIgnored;

  /// 從終端讀到的提問前說明（網頁端 SessionView 的 lead）：哪一個提問、讀到的字（讀不到是 null）。
  ({String id, String? text})? _lead;

  /// 正在讀哪一個提問的說明、讀的計時器（換了提問、不必讀了就停下）。
  String? _leadReading;
  Timer? _leadTimer;

  /// Agent 設定裡交出說明的那個 hook（`GET /agents/<CLI>/hooks` 的 `display`）：開著、這一版 CLI 加得上；讀過的時刻
  /// （網頁端的查詢 30 秒內不再讀）。
  ({bool enabled, bool supported})? _displayHook;
  DateTime? _displayHookAt;

  /// 剛從另一台切過來：輸入卡外圈亮一下。[_fromOther]：按「切换到这台」的那一刻別台正握著輸入權，之後輸入權到了這台才亮
  /// （logic/control_reclaim.dart 的 arrivedFromOther；打開會話、斷線後申請回來的不亮）。
  var _arrived = false;
  var _fromOther = false;
  Timer? _arrivedTimer;

  /// 會話欄選單的「恢复」由這個畫面做（帶回最後的模型、審批模式與強度；state/session_handles.dart）。
  late final Future<void> Function() _restoreHandle = _restore;

  /// 搜尋面板的「复制当前输出」也由這個畫面做（網頁端 handles 的 copy：跟「更多操作」的「复制终端输出」同一件事）。
  late final Future<void> Function() _copyHandle = _copyTerminal;

  /// 「标注这个画面…」標好的截圖與那段話由這個畫面放進輸入卡（網頁端 handles 的 feedback）。
  late final Future<void> Function(ComposerFeedback) _feedbackHandle = _putFeedback;

  // 會話內共享副本同步狀態（支援直連 B 端與主導端 A 經中轉檢視遠端池化會話）。
  PoolReplica? _poolReplica;
  PoolShare? _poolLocalShare;
  var _poolLocalWritable = true;
  List<PoolPeer> _poolLocalPeers = const [];
  String? _poolEffectiveState;
  List<PoolPush> _poolPushes = const [];
  var _poolRechecking = false;
  var _poolRefreshing = false;
  String? _poolFeedback;
  String? _poolError;
  var _poolConflictDismissed = false;
  var _poolGen = 0;
  String? _poolLoadedKey;
  ServerSpace? _poolListenedSpace;
  ServerSpace? _poolListenedLocalSpace;
  GitFeed? _poolLocalGitFeed;
  String? _poolLocalGitProjectId;
  ServerSpace? _poolLocalGitSpace;

  // 「來源有新版本」與「改動尚未寫回本機」提示：
  var _poolWritable = false;
  var _poolUpdating = false;
  PoolActionOutcome? _poolOutcome;
  String? _poolHintDismissed;
  var _poolPushing = false;
  var _poolSwitching = false;

  /// 正在讀要推送的改動（還沒開始推送）。
  var _poolPushPreparing = false;

  /// 推送前確認開著（不算推送中，只擋住再按一次）。
  var _poolPushConfirming = false;

  /// 推送前確認時填的提交說明；取消或推送沒成時留著。
  final _poolPushMessage = TextEditingController();
  PoolActionOutcome? _poolPushOutcome;
  String? _poolUnpushedDismissed;

  bool get _isRelayedPoolSession => widget.space.relay != null && widget.space.relay!.isNotEmpty;

  bool get _isLocalOwnerView =>
      _isRelayedPoolSession &&
      widget.localSpace != null &&
      (widget.session.ownerProjectId != null || widget.session.poolShareId != null || _poolLocalShare != null);

  bool get _canProxyRemotePool => _isLocalOwnerView && widget.localSpace!.capabilities['kernelPoolReverse'] == true;

  PoolApi get _activePoolApi => _canProxyRemotePool ? PoolApi(widget.localSpace!.api) : PoolApi(widget.space.api);

  String? get _proxyServerId => _canProxyRemotePool ? widget.space.relay : null;

  Future<void> _wakeRelayIfNeeded() async {
    final relayId = widget.space.relay;
    final owner = widget.localSpace;
    if (relayId != null && relayId.isNotEmpty && owner != null && isIdleDisconnected(widget.space.remote)) {
      try {
        await owner.api.put<Object?>('/servers/${Uri.encodeComponent(relayId)}/connection', {'connected': true});
      } catch (_) {}
    }
  }

  String? get _currentSessionWorkPath {
    final project = widget.space.projects.where((p) => p.id == widget.session.projectId).firstOrNull;
    return sessionWorkPath(widget.session.worktree, project?.path, widget.session.directory);
  }

  String _computePoolWatchKey(String? workPath) => '${widget.session.poolReplicaId ?? ''}|${workPath ?? ''}';

  PoolSessionSync? get _currentPoolSync => _poolReplica == null
      ? null
      : resolvePoolSessionSync(
          _poolReplica!,
          effectiveState: _poolEffectiveState,
          pushes: _poolPushes,
          canUpdate: _poolCanUpdate,
          localOwner: _isLocalOwnerView,
          localShare: _poolLocalShare,
        );

  /// 這個會話要提示來源有新版本：工作目錄在副本裡、新後端、可寫入（或主導端支援反向代理）、來源有新版本。
  bool get _poolHasUpdate => poolUpdateHintShown(
    _poolReplica,
    relay: _isRelayedPoolSession,
    writable: _poolWritable,
    canProxyRemote: _canProxyRemotePool,
    effectiveState: _poolEffectiveState,
  );

  /// 本地與來源各有新的提交：提示改寫要先在會話中合併，不給「更新」。
  bool get _poolDiverged => _poolReplica != null && poolDiverged(_poolReplica!);

  /// 能一鍵更新到最新：要提示來源有新版本，且本地沒有提交、單純落後來源。
  bool get _poolCanUpdate => _poolHasUpdate && !_poolDiverged;

  /// 能一鍵推送並寫回本機：有未推送改動、未分叉、未暫停、無共同歷史異常、可寫入或主導端可代理，且同步狀態明確可推送。
  bool get _poolCanPush {
    final replica = _poolReplica;
    if (replica == null || !replica.quickSync || !replica.isCloned) return false;
    if (replica.isSourcePaused || replica.isUnrelated) return false;
    if (_isRelayedPoolSession ? !_canProxyRemotePool : !_poolWritable) return false;
    if (replica.local?.hasLocalChanges != true || _poolDiverged) return false;
    return _poolPushOffline || poolSyncAllowsPush(_currentPoolSync);
  }

  /// 連不上來源、推送會先記下：恢復連線後由執行內核送出。經中轉看的遠端會話沒有這個做法。
  bool get _poolPushOffline {
    final replica = _poolReplica;
    return replica != null &&
        _proxyServerId == null &&
        _currentPoolSync?.kind == PoolSessionSyncKind.disconnected &&
        poolCanQueuePush(replica);
  }

  /// 取消等待恢復連線的推送。
  Future<void> _cancelQueuedPush() async {
    final replica = _poolReplica;
    if (replica == null || _poolPushing) return;
    setState(() {
      _poolPushing = true;
      _poolError = null;
    });
    try {
      await _activePoolApi.cancelQueuedPush(replica.id);
    } catch (err) {
      if (mounted) setState(() => _poolError = err is ApiError ? err.message : '$err');
    }
    if (!mounted) return;
    setState(() => _poolPushing = false);
    unawaited(_loadPoolSync(_currentSessionWorkPath, force: true));
  }

  /// 能一鍵切換到來源分支：來源已切換或無共同歷史、來源未暫停、可寫入或主導端可代理。
  bool get _poolCanSwitch {
    final replica = _poolReplica;
    final target = _currentPoolSync?.switchTargetBranch;
    if (replica == null || !replica.isCloned || replica.isSourcePaused) return false;
    if (target == null || target.isEmpty) return false;
    return _isRelayedPoolSession ? _canProxyRemotePool : _poolWritable;
  }

  String _unpushedHintKey(PoolReplica r) => '${r.id}|${r.head ?? ''}|${r.local?.dirty ?? 0}|${r.local?.ahead ?? 0}';

  bool get _poolUnpushedBarShown {
    final replica = _poolReplica;
    if (replica == null || _poolNoteShown) return false;
    final isLinkedRemote =
        _isLocalOwnerView || widget.session.ownerProjectId != null || widget.session.poolReplicaId != null;
    if (!isLinkedRemote) return false;
    if (_poolPushing || _poolPushOutcome != null) return true;
    if (!_poolCanPush) return false;
    final cliState = widget.session.cli?.state;
    final turnIdle =
        !widget.session.running ||
        cliState == null ||
        (cliState != 'busy' && cliState != 'working' && cliState != 'background');
    return turnIdle && _poolUnpushedDismissed != _unpushedHintKey(replica);
  }

  /// 「來源有新版本」的提示看不看得到：有新版本而且沒忽略這個版本，或正在更新、有結果要看。
  bool get _poolNoteShown {
    final replica = _poolReplica;
    if (replica == null || (_isRelayedPoolSession && !_canProxyRemotePool)) return false;
    if (_poolUpdating || _poolOutcome != null) return true;
    return _poolHasUpdate && _poolHintDismissed != poolUpdateHintKey(replica);
  }

  String get _poolServerName {
    if (_isLocalOwnerView) return '本机';
    final name = _poolReplica?.serverName ?? '';
    return name.isNotEmpty ? name : '来源执行内核';
  }

  /// 「更新」／「同步到远程」：取得最新版本並快進；成功用提醒寫改了幾個檔（或已是最新），沒成功時提示裡寫後端的說明與下一步。
  Future<void> _updatePoolReplica() async {
    final replica = _poolReplica;
    if (replica == null || _poolUpdating) return;
    setState(() {
      _poolUpdating = true;
      _poolOutcome = null;
    });
    try {
      await _wakeRelayIfNeeded();
      final result = await _activePoolApi.remoteReplicaUpdate(replica.id, serverId: _proxyServerId);
      if (!mounted) return;
      setState(() {
        _poolUpdating = false;
        if (result.replica case final next? when next.id == replica.id) _poolReplica = next;
      });
      showToast(context, poolUpdateOutcome(result).text, success: true);
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _poolUpdating = false;
        _poolOutcome = poolUpdateErrorOutcome(err);
      });
    }
    _reloadAfterPool();
  }

  /// 「推送并写回本机」：先列出會提交的檔請使用者確認（舊版執行內核沒有這一步，照舊直接推送），再提交並推送遠端工作區
  /// 改動寫回主導端本機目錄；推送時帶回確認時的指紋，改動在確認後變了就不推送。
  Future<void> _pushPoolReplica() async {
    final replica = _poolReplica;
    if (replica == null || _poolPushing || _poolPushConfirming) return;
    setState(() {
      _poolPushing = _poolPushPreparing = true;
      _poolPushOutcome = null;
    });
    try {
      await _wakeRelayIfNeeded();
      final preview = await _activePoolApi.remoteReplicaPushPreview(
        replica.id,
        serverId: _proxyServerId,
        session: widget.session.id,
      );
      if (!mounted) return;
      if (preview != null) {
        // 確認畫面開著時還沒開始推送：同步浮層的按鈕先恢復原樣，確認後才寫「正在推送…」。
        setState(() {
          _poolPushing = _poolPushPreparing = false;
          _poolPushConfirming = true;
        });
        final confirmed = await showPoolPushSheet(
          context,
          preview: preview,
          target: _poolServerName,
          message: _poolPushMessage,
          readDiff: (path) => _activePoolApi.remoteReplicaPushDiff(replica.id, path, serverId: _proxyServerId),
        );
        _poolPushConfirming = false;
        if (!mounted || !confirmed) return;
      }
      setState(() {
        _poolPushing = true;
        _poolPushPreparing = false;
      });
      final result = await _activePoolApi.remoteReplicaPush(
        replica.id,
        serverId: _proxyServerId,
        message: _poolPushMessage.text,
        expect: preview?.fingerprint,
        queue: _proxyServerId == null && replica.queuesPush,
      );
      if (!mounted) return;
      final outcome = poolPushOutcome(result, serverName: _poolServerName);
      setState(() {
        _poolPushing = false;
        if (result.replica case final next? when next.id == replica.id) _poolReplica = next;
        _poolPushOutcome = outcome.ok ? null : outcome;
        _poolPushMessage.clear();
      });
      if (outcome.ok) {
        showToast(context, outcome.text, success: true);
      }
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _poolPushing = _poolPushPreparing = false;
        _poolPushOutcome = poolPushErrorOutcome(err);
      });
    }
    _reloadAfterPool();
  }

  /// 切換副本到來源分支（`POST /pool/replicas/{id}/switch` 或主導端代理路由）；失敗在同步浮層內顯示後端 `error`。
  Future<void> _switchPoolReplicaBranch(String branch) async {
    final replica = _poolReplica;
    if (replica == null || _poolSwitching) return;
    setState(() {
      _poolSwitching = true;
      _poolFeedback = null;
      _poolError = null;
    });
    try {
      await _wakeRelayIfNeeded();
      final result = await _activePoolApi.remoteReplicaSwitch(
        replica.id,
        serverId: _proxyServerId,
        branch: branch,
        session: widget.session.id,
      );
      if (!mounted) return;
      final outcome = poolSwitchOutcome(result, branch: branch);
      setState(() {
        _poolSwitching = false;
        if (result.replica case final next? when next.id == replica.id) _poolReplica = next;
        _poolFeedback = outcome.text;
        _poolError = null;
      });
      showToast(context, outcome.text, success: outcome.ok);
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _poolSwitching = false;
        _poolError = err is ApiError ? err.message : '$err';
      });
    }
    _reloadAfterPool();
  }

  /// 更新、推送或切換分支之後（沒成功時本地狀態也可能已變）：一併重讀 Git 狀態，讓狀態列與右側欄「Git」的分支、未推送提交數
  /// 立即與共享狀態一致。
  void _reloadAfterPool() {
    unawaited(_git?.refresh());
    unawaited(_loadPoolSync(_currentSessionWorkPath, force: true));
  }

  void _closeUnpushedNotice() {
    final replica = _poolReplica;
    setState(() {
      if (_poolPushOutcome != null) {
        _poolPushOutcome = null;
      } else if (replica != null) {
        _poolUnpushedDismissed = _unpushedHintKey(replica);
      }
    });
  }

  void _openLocalConflictResolution() {
    final owner = widget.localSpace;
    final share = _poolLocalShare;
    final txId = share?.blockedTx;
    if (owner == null || share == null || txId == null || txId.isEmpty) return;
    unawaited(
      showPoolConflictSheet(
        context,
        api: owner.api,
        space: owner,
        shareId: share.id,
        shareName: share.name,
        txId: txId,
        peersById: {for (final p in _poolLocalPeers) p.backendId: p},
        onResolved: (msg) {
          if (!mounted) return;
          showToast(context, msg, success: true);
          unawaited(_loadPoolSync(_currentSessionWorkPath, force: true));
        },
      ),
    );
  }

  /// 「×」：有結果時收起結果（還能更新就回到一般的提示），不然忽略這個版本（來源再有新版本時重新提示）。
  void _closePoolNote() {
    final replica = _poolReplica;
    setState(() {
      if (_poolOutcome != null) {
        _poolOutcome = null;
      } else if (replica != null) {
        _poolHintDismissed = poolUpdateHintKey(replica);
      }
    });
  }

  /// 輸入卡上方的提示；[inGit] 是右側欄「Git」頂端那一份（已經在「Git」裡，不給「在「Git」中处理」）。
  Widget _poolNote({bool inGit = false}) => PoolUpdateNote(
    serverName: _poolServerName,
    localOwner: _isLocalOwnerView,
    updating: _poolUpdating,
    diverged: _poolDiverged,
    outcome: _poolOutcome,
    onUpdate: () => unawaited(_updatePoolReplica()),
    onGit: inGit ? null : () => _showInspector((view) => view.patch(tab: InspectorTab.git)),
    onDetail: widget.onOpenPoolReplica == null || _poolReplica == null
        ? null
        : () => widget.onOpenPoolReplica!(_poolReplica!.id),
    onClose: _closePoolNote,
    margin: inGit ? EdgeInsets.fromLTRB(10 * cssPx(context), 0, 10 * cssPx(context), 6 * cssPx(context)) : null,
  );

  void _onPoolSpaceEvent(Map<String, dynamic> message) {
    final event = PoolEvent.fromMessage(message);
    if (event == null) return;
    if (event.refresh ||
        (event.replicaId != null && (_poolReplica == null || event.replicaId == _poolReplica!.id)) ||
        (event.shareId != null &&
            (_poolLocalShare == null ||
                event.shareId == _poolLocalShare!.id ||
                event.shareId == widget.session.poolShareId))) {
      unawaited(_loadPoolSync(_currentSessionWorkPath, force: true));
      if (_statusOpen == StatusPart.pool) {
        unawaited(_poolLocalGitFeed?.refresh());
      }
    }
  }

  /// 浮層打開時依 `ownerProjectId` 懶載入 A 端本機專案的唯讀 Git 狀態（不輪詢，僅在開啟浮層、`pool` 事件與手動重新檢查時更新）。
  void _ensurePoolLocalGitLoaded({bool refresh = false}) {
    final ownerSpace = _isLocalOwnerView ? widget.localSpace : null;
    final projectId = widget.session.ownerProjectId;
    if (ownerSpace == null || projectId == null || projectId.isEmpty) {
      _disposePoolLocalGitFeed();
      return;
    }
    if (_poolLocalGitFeed != null && _poolLocalGitSpace == ownerSpace && _poolLocalGitProjectId == projectId) {
      if (refresh) unawaited(_poolLocalGitFeed!.refresh());
      return;
    }
    _disposePoolLocalGitFeed();
    final feed = GitFeed.project(ownerSpace, projectId);
    feed.addListener(_onPoolLocalGitChanged);
    _poolLocalGitFeed = feed;
    _poolLocalGitSpace = ownerSpace;
    _poolLocalGitProjectId = projectId;
  }

  void _onPoolLocalGitChanged() {
    if (mounted) setState(() {});
  }

  void _disposePoolLocalGitFeed() {
    final feed = _poolLocalGitFeed;
    if (feed == null) return;
    feed.removeListener(_onPoolLocalGitChanged);
    feed.dispose();
    _poolLocalGitFeed = null;
    _poolLocalGitSpace = null;
    _poolLocalGitProjectId = null;
  }

  void _syncPoolWatch({bool force = false}) {
    final space = widget.space;
    final ownerSpace = _isRelayedPoolSession ? widget.localSpace : null;
    final poolSupported =
        space.capabilities['kernelPool'] == true ||
        (ownerSpace != null && ownerSpace.capabilities['kernelPool'] == true && widget.session.poolReplicaId != null);
    if (!poolSupported) {
      if (_poolListenedSpace != null) {
        _poolListenedSpace!.unlisten(_onPoolSpaceEvent);
        _poolListenedSpace = null;
      }
      if (_poolListenedLocalSpace != null) {
        _poolListenedLocalSpace!.unlisten(_onPoolSpaceEvent);
        _poolListenedLocalSpace = null;
      }
      if (_poolReplica != null) {
        _poolReplica = null;
        _poolLocalShare = null;
        _poolEffectiveState = null;
        _poolPushes = const [];
        _poolOutcome = null;
        _poolPushOutcome = null;
        _poolSwitching = false;
      }
      return;
    }
    if (_poolListenedSpace != space) {
      _poolListenedSpace?.unlisten(_onPoolSpaceEvent);
      _poolListenedSpace = space;
      space.listen(_onPoolSpaceEvent);
    }
    if (_poolListenedLocalSpace != ownerSpace) {
      _poolListenedLocalSpace?.unlisten(_onPoolSpaceEvent);
      _poolListenedLocalSpace = ownerSpace;
      ownerSpace?.listen(_onPoolSpaceEvent);
    }
    final workPath = _currentSessionWorkPath;
    final watchKey = _computePoolWatchKey(workPath);
    if (force || watchKey != _poolLoadedKey) {
      unawaited(_loadPoolSync(workPath, force: force));
    }
  }

  Future<void> _loadPoolSync(String? workPath, {bool force = false, bool showFeedback = false}) async {
    final space = widget.space;
    final ownerSpace = _isRelayedPoolSession ? widget.localSpace : null;
    final poolSupported =
        space.capabilities['kernelPool'] == true ||
        (ownerSpace != null && ownerSpace.capabilities['kernelPool'] == true && widget.session.poolReplicaId != null);
    if (!poolSupported) return;
    final watchKey = _computePoolWatchKey(workPath);
    if (!force && watchKey == _poolLoadedKey) return;
    final gen = ++_poolGen;
    _poolLoadedKey = watchKey;
    if (showFeedback && mounted) {
      setState(() {
        _poolRefreshing = true;
        _poolFeedback = null;
        _poolError = null;
      });
    }
    try {
      final api = PoolApi(space.api);
      final explicitReplicaId = widget.session.poolReplicaId;
      // 只查這個會話的副本：記著的副本，或工作目錄所在的副本（沒有工作目錄時一個也不要）。
      final list = await api.listReplicas(id: explicitReplicaId, path: workPath ?? '');
      if (!mounted || gen != _poolGen) return;
      final matched =
          (explicitReplicaId != null && explicitReplicaId.isNotEmpty
              ? list.replicas.where((r) => r.id == explicitReplicaId).firstOrNull
              : null) ??
          matchReplicaForPath(list.replicas, workPath);
      if (matched == null) {
        setState(() {
          _poolReplica = null;
          _poolLocalShare = null;
          _poolEffectiveState = null;
          _poolPushes = const [];
          _poolRefreshing = false;
          _poolFeedback = null;
          _poolError = null;
          _poolOutcome = null;
          _poolPushOutcome = null;
          if (_statusOpen == StatusPart.pool) _statusOpen = null;
        });
        return;
      }
      final server = list.servers.where((s) => s.id == matched.serverId).firstOrNull;
      List<PoolAvailableShare>? available;
      String? availableErrCode;
      List<PoolPush> pushes = _poolPushes;
      PoolShare? localShare = _poolLocalShare;
      var localWritable = _poolLocalWritable;
      List<PoolPeer> localPeers = _poolLocalPeers;
      await Future.wait([
        api.listReplicaPushes(matched.id).then<void>((v) => pushes = v, onError: (_) {}),
        if (server != null && server.paired && server.connected)
          api
              .listAvailableFromServer(server.id)
              .then<void>(
                (v) {
                  available = v;
                },
                onError: (Object err) {
                  availableErrCode = err is ApiError ? err.code : 'unknown';
                },
              ),
        if (ownerSpace != null && ownerSpace.capabilities['kernelPool'] == true)
          PoolApi(ownerSpace.api).listShares().then<void>((sharesList) {
            localWritable = sharesList.writable;
            final wantedId = widget.session.poolShareId ?? matched.folderId;
            localShare = sharesList.shares.where((s) => s.id == wantedId).firstOrNull;
            if (localShare == null && widget.session.ownerProjectId != null) {
              final ownerProj = ownerSpace.projects.where((p) => p.id == widget.session.ownerProjectId).firstOrNull;
              if (ownerProj != null) {
                localShare = findPoolShareForPath(sharesList.shares, ownerProj.path);
              }
            }
          }, onError: (_) {}),
        if (ownerSpace != null && ownerSpace.capabilities['kernelPool'] == true)
          PoolApi(ownerSpace.api).listPeers().then<void>((v) => localPeers = v, onError: (_) {}),
      ]);
      if (!mounted || gen != _poolGen) return;
      final effState = effectiveReplicaState(
        matched,
        server: server,
        available: available,
        availableErrorCode: availableErrCode,
      );
      final isOwnerView =
          _isRelayedPoolSession &&
          ownerSpace != null &&
          (widget.session.ownerProjectId != null || widget.session.poolShareId != null || localShare != null);
      final sync = resolvePoolSessionSync(
        matched,
        effectiveState: effState,
        pushes: pushes,
        localOwner: isOwnerView,
        localShare: localShare,
      );
      final prevKind = _currentPoolSync?.kind;
      setState(() {
        final replicaChanged = _poolReplica?.id != matched.id;
        final kindChanged = prevKind != null && prevKind != sync.kind;
        if (replicaChanged) {
          _poolOutcome = null;
          _poolPushOutcome = null;
          _poolFeedback = null;
          _poolError = null;
        } else if (kindChanged) {
          // 同步狀態種類改變時，清掉上一次操作留下的成功或失敗說明；同一種狀態的例行更新不清除。
          _poolFeedback = null;
          _poolError = null;
        }
        _poolReplica = matched;
        _poolLocalShare = localShare;
        _poolLocalWritable = localWritable;
        _poolLocalPeers = localPeers;
        _poolWritable = list.writable;
        _poolEffectiveState = effState;
        _poolPushes = pushes;
        _poolRefreshing = false;
        if (showFeedback) _poolError = null;
        if (!sync.isConflict) _poolConflictDismissed = false;
        if (matched.local?.hasLocalChanges != true) _poolPushOutcome = null;
        if (showFeedback) _poolFeedback = '已更新共享同步状态。';
      });
    } catch (err) {
      if (!mounted || gen != _poolGen) return;
      if (showFeedback) {
        setState(() {
          _poolRefreshing = false;
          _poolError = '无法检查共享状态：${err is ApiError ? err.message : '$err'}';
        });
      }
    }
  }

  Future<void> _recheckPoolPushes() async {
    final replica = _poolReplica;
    if (replica == null || _poolRechecking) return;
    setState(() {
      _poolRechecking = true;
      _poolFeedback = null;
      _poolError = null;
    });
    try {
      final pushes = await PoolApi(widget.space.api).listReplicaPushes(replica.id, recheck: true);
      if (!mounted) return;
      final stillUnknown = pushes.any((p) => p.needsRecheck);
      setState(() {
        _poolPushes = pushes;
        _poolRechecking = false;
        _poolFeedback = stillUnknown ? '已完成查询，结果仍待确认，可稍后重试。' : '已重新查询并更新写回结果。';
      });
      unawaited(_loadPoolSync(_currentSessionWorkPath, force: true));
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _poolRechecking = false;
        _poolError = '无法确认写回结果：${err is ApiError ? err.message : '$err'}';
      });
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ClientUpdate.instance.holdWhile(this, () => _uploading);
    ClientMemoryRegistry.instance.registerSession(widget.session.id, _memoryProbe);
    SessionHandles.register(
      widget.session.id,
      _restoreHandle,
      copy: _copyHandle,
      feedback: _feedbackHandle,
      decide: _decideHandle,
    );
    _stream = SessionStream(
      address: widget.space.server.connectAddress,
      token: widget.space.server.token,
      // 連上的其他伺服器的會話：經本機後端轉過去（路徑前綴跟那台的請求一樣）。
      base: widget.space.api.base,
      transport: widget.space.transport,
      session: widget.session.id,
      identity: ControlIdentity.current.forStream(
        address: widget.space.server.connectAddress,
        base: widget.space.api.base,
        server: widget.space.server.id,
        session: widget.session.id,
        purpose: 'session',
      ),
      onChanged: _streamChanged,
      onOutput: (data, live) => terminal.write(data, live: live),
      // 回放裡記著的改大小：照順序改終端，輸出照當時的大小解析（跟當時看著的那一台一樣）。
      onResize: (cols, rows) => terminal.resize(cols, rows),
      onReplay: () {
        // 從頭重新接上（後端重啟、游標對不上、補不成時從頭接上）：背景補齊的那一份作廢，照新接上的重來（有缺口的話這一條
        // 自己會收到 gap）。
        _cancelFetch();
        _gapLater = false;
        if (_terminalShown && _terminalTier == 0) _terminalTier = 1;
        terminal.reset();
      },
      onModes: terminal.applyModes,
      onBatch: terminal.batchWrite,
      // L0（對話 32 KB / 120 行）與 L1（終端 256 KB / 1,500 行）按需拉取尾段；升至 L2 後才拉取完整回放。
      tail: () => _terminalTier < 2,
      tailLimits: () => _terminalShown ? interactiveReplayTail : chatReplayTail,
    );
    // 終端回答查詢（游標位置、裝置屬性）：這台握著輸入權時送回 PTY（網頁端的 xterm.js 也是）。
    terminal.onReply = (data) {
      if (_stream.mine && _online) _stream.send(utf8.encode(data)).catchError((Object _) {});
    };
    // 實體鍵盤、滾輪經終端的編碼送出的。
    terminal.onInput = _raw;
    terminal.addListener(_terminalProgress);
    _settings = SessionOptions(
      space: widget.space,
      agent: widget.session.agent,
      stream: _stream,
      terminal: terminal,
      prefs: widget.prefs,
      onRun: (command) => _send(command, true),
      onNotice: _notice,
      onFlash: flash,
      onSettle: _settle,
      // 卡片上列的 CLI 選單選好了：CLI 回報不再等你之前不再露出卡片，也不當成在工作。
      onAnswered: () => _answer(AnsweredWait(since: _waitingSince, menu: true)),
      // 讀不到 CLI 的選單：切到終端，在它自己的選單裡選。
      onTerminal: _openTerminalMenu,
      // 回到某一輪之前選好了動作：照結果藏起被丟掉的那段、把原本的提問放回輸入框（網頁端的 finishRewind）。
      onRewound: (path) => unawaited(_finishRewind(path)),
      // 換模型、強度：照啟動參數重新連接這個會話（Antigravity 的 /model 會改全機共用的預設）。
      onReconnect: _reconnectWith,
      sessionId: widget.session.id,
      onReplaced: (next) => widget.onReplaced?.call(next),
      inputOwner: () => (page: _stream.page, ownerKey: _stream.ownerKey),
    )..addListener(_settingsChanged);
    // 寫到一半的草稿存在這台：打開時放回來，改了就記（網頁端 App.tsx 的 draftFor、changeDraft；見 state/draft_store.dart）。
    final saved = widget.prefs?.drafts.text(_draftKey) ?? '';
    _lastDraftText = saved;
    if (saved.isNotEmpty) {
      _draft.value = TextEditingValue(
        text: saved,
        selection: TextSelection.collapsed(offset: saved.length),
      );
    }
    _draft.addListener(_saveDraft);
    _focus.addListener(_typingChanged);
    _termFocus.addListener(_termFocusChanged);
    _draft.addListener(_typingChanged);
    if (hasTranscript(widget.session.agent)) {
      _feed = TranscriptFeed(widget.space, widget.session.id)..addListener(_feedChanged);
    }
    cpaQuotaPlugin.addListener(_cpaPluginChanged);
    _syncCpa();
    // 輸入卡上的插件（繁體轉換）：跟著這個會話的草稿與輸入框。
    _addons = [
      for (final plugin in composerPlugins)
        plugin(
          ComposerContext(
            agent: widget.session.agent,
            controller: _draft,
            focusNode: _focus,
            sessionId: widget.session.id,
            api: widget.space.api,
            onMissing: widget.onMissing,
          ),
        ),
    ];
    _startTeam();
    _syncMemberTyped(reset: true);
    // 對話搜尋的簡繁不分：這台的語言轉換插件啟用著才接上它的對照表（關鍵字有中文時才載入）。
    if (hasTranscript(widget.session.agent)) unawaited(foldWithLangConvert(widget.space.api));
    _stream.presence(widget.visible);
    _notePending();
    _projectAvailability = _currentProjectAvailability();
    _spaceSnapshot = SessionSpaceSnapshot.capture(widget.session, widget.space, widget.localSpace);
    _watch();
    _watchAway();
    _syncPoolWatch(force: true);
    _loadCommands();
    _bindSpaceListeners(widget.space, widget.localSpace);
    _maybeCheckAgyAuto();
    if (widget.space.info?.hasMemoryGuard ?? false) unawaited(_loadMemoryGuardIncidents());
    // 本機的插件清單（狀態列「更多」寫幾個插件啟用中）。
    _plugins = PluginHost.shared.store?..addListener(_rebuild);
    SessionRequests.instance.addListener(_requested);
    WidgetsBinding.instance.addPostFrameCallback((_) => _requested());
  }

  void _bindSpaceListeners(ServerSpace space, ServerSpace? localSpace) {
    space.machine.addListener(_rebuild);
    space.memoryGuardIncidents.addListener(_onMemoryGuardIncidentsChanged);
    space.addListener(_spaceInfoChanged);
    _wakeObservedLink = space.link;
    space.addListener(_onEventsLinkWake);
    space.usageToday.addListener(_rebuild);
    space.quota.addListener(_rebuild);
    if (localSpace != null && !identical(localSpace, space)) {
      localSpace.addListener(_spaceInfoChanged);
    }
  }

  void _unbindSpaceListeners(ServerSpace space, ServerSpace? localSpace) {
    space.machine.removeListener(_rebuild);
    space.memoryGuardIncidents.removeListener(_onMemoryGuardIncidentsChanged);
    space.removeListener(_spaceInfoChanged);
    space.removeListener(_onEventsLinkWake);
    space.usageToday.removeListener(_rebuild);
    space.quota.removeListener(_rebuild);
    if (localSpace != null && !identical(localSpace, space)) {
      localSpace.removeListener(_spaceInfoChanged);
    }
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  void _onMemoryGuardIncidentsChanged() {
    if (!mounted) return;
    setState(() {});
    _tryMemoryGuardJump();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 鎖屏喚醒或回到前景時立即喚醒會話串流與事件連線，避免長睡眠後停在假在線或慢重連。
    if (state == AppLifecycleState.resumed) {
      if (widget.onScreen ?? widget.visible) _stream.wake();
      widget.space.events?.wake();
      // 回到前景：看著的會話重讀共享副本（來源可能有新版本），沒看著的等切過去再讀。
      if (widget.visible) _syncPoolWatch(force: true);
    }
    // hidden / paused 時引擎已停掉排程畫面（framesEnabled 為 false），父層 setState 不會立即觸發重建，
    // 在此直接同步更新訂閱，確保視窗隱藏或退到背景時立即停止 GitFeed、本機資源與今日花費訂閱。
    _watch();
  }

  /// 工作區事件連線從斷線或重連恢復為在線時，對當前畫面上看得到的會話立即確認一次串流存活，
  /// 避免事件連線已恢復而會話串流仍停在無聲中斷的舊連線。
  void _onEventsLinkWake() {
    final next = widget.space.link;
    final prev = _wakeObservedLink;
    _wakeObservedLink = next;
    if (prev != Link.online && next == Link.online && _onScreen) {
      _stream.wake();
    }
  }

  /// 畫面顯示在螢幕上（含視窗失焦 `inactive`，如從 Finder 拖檔或並排視窗）時維持 git 推送、本機資源與今日花費訂閱，
  /// 避免視窗失焦時底部分支與改動數消失閃爍；切到別的會話或視窗隱藏時停止訂閱。
  void _watch() {
    _stream.setForeground(_onScreen);
    if (_onScreen && _git == null) {
      _git = GitFeed(widget.space, widget.session.id)..addListener(_gitChanged);
      _statusGitRunner.feed = _git;
      _unwatchMachine = widget.space.watchMachine();
      _unwatchUsage = widget.space.watchUsage();
    } else if (!_onScreen && _git != null) {
      _statusGitRunner.feed = null;
      _git!.dispose();
      _git = null;
      _unwatchMachine?.call();
      _unwatchUsage?.call();
      _unwatchMachine = _unwatchUsage = null;
    }
  }

  @override
  void didUpdateWidget(SessionScreen old) {
    super.didUpdateWidget(old);
    if (!widget.visible) _handled = false;
    final wasCurrent = old.current ?? old.visible;
    if (old.session.id != widget.session.id) {
      ClientMemoryRegistry.instance.unregisterSession(old.session.id, _memoryProbe);
      ClientMemoryRegistry.instance.registerSession(widget.session.id, _memoryProbe);
      _contextWindowOverride = null;
      _updatingContextWindow = false;
      _reconnectingModel = null;
      _conversationDockShown = null;
      _workAreaCollapsed = null;
      _subagentDockExpiry?.cancel();
      _subagentDockExpiry = null;
      _dockSubagents.reset();
      _subagentDockShown = false;
      _subagentDockCounts = (0, 0);
      _teamEditingMember = false;
      _offlineStash = null;
      _flushingStash = false;
      _latchedInitialPrompt = null;
      _secretCardOpen = false;
    } else if (old.session.contextWindow != widget.session.contextWindow) {
      _contextWindowOverride = null;
    } else if (_contextWindowOverride case final override? when override.pendingReconnect) {
      final wasPending = old.session.reconnect?.pending == true;
      final nowPending = widget.session.reconnect?.pending == true;
      final wasRunning = old.session.reconnect?.running == true;
      final nowRunning = widget.session.reconnect?.running == true;
      final hasError = widget.session.reconnect?.error?.isNotEmpty ?? false;
      if ((wasPending && !nowPending && !nowRunning) ||
          (wasRunning && !nowRunning && widget.session.contextWindow != override.value) ||
          hasError) {
        _contextWindowOverride = null;
      }
    }
    if (old.session.id == widget.session.id && widget.session.agent == 'agy') {
      final wasPending = old.session.reconnect?.pending == true;
      final nowPending = widget.session.reconnect?.pending == true;
      final nowRunning = widget.session.reconnect?.running == true;
      final hasError = widget.session.reconnect?.error?.isNotEmpty ?? false;
      if ((wasPending && !nowPending && !nowRunning) || hasError) {
        clearAgyModelSwitch(widget.space, oldSessionId: widget.session.id);
      }
    }
    // 成了（或不再是）團隊的統籌：換掉團隊模式的資料。
    final teamSwitched = old.teamLead?.teamId != widget.teamLead?.teamId;
    if (teamSwitched) _startTeam();
    if (old.session.id != widget.session.id || old.session.teamId != widget.session.teamId || teamSwitched) {
      _syncMemberTyped(reset: true);
    }
    // 新的請求來了：上一次答過的不再算（接著就重畫，不必 setState）。
    final approval = widget.session.approval?.id;
    if (approval != null && approval != old.session.approval?.id) {
      _answeredTimer?.cancel();
      _answeredWait = null;
      _terminalNotice = null;
    }
    _settleFailure(old.session.approval?.id);
    _closeAnswered();
    if (!identical(old.space, widget.space) || !identical(old.localSpace, widget.localSpace)) {
      if (!identical(old.space, widget.space)) _secretCardOpen = false;
      _unbindSpaceListeners(old.space, old.localSpace);
      _bindSpaceListeners(widget.space, widget.localSpace);
      if (widget.space.link != _spaceLink) {
        _spaceLink = widget.space.link;
        _syncLinkGrace();
      }
    }
    _projectAvailability = _currentProjectAvailability();
    _spaceSnapshot = SessionSpaceSnapshot.capture(widget.session, widget.space, widget.localSpace);
    _notePending();
    if (old.visible != widget.visible) {
      _presence();
      _team?.setVisible(widget.visible);
      if (widget.visible) _syncMemberTyped();
    }
    _watch();
    if (old.visible != widget.visible) _watchAway();
    // 換了會話或切到眼前時重讀共享副本（不各自輪詢：其他時候靠核心池事件）。
    final prevCliState = old.session.cli?.state;
    final nextCliState = widget.session.cli?.state;
    final turnFinished =
        ((prevCliState == 'busy' || prevCliState == 'working' || prevCliState == 'background') &&
            nextCliState != prevCliState) ||
        (old.session.running && !widget.session.running);
    if (old.session.id != widget.session.id ||
        old.session.ownerProjectId != widget.session.ownerProjectId ||
        old.localSpace != widget.localSpace) {
      _disposePoolLocalGitFeed();
    }
    _syncPoolWatch(
      force:
          old.session.id != widget.session.id ||
          old.space != widget.space ||
          old.localSpace != widget.localSpace ||
          (widget.visible && !old.visible) ||
          turnFinished,
    );
    // 切到眼前：別處要它做的事（打開「改动」、跳到搜尋結果的那一處）現在做。
    if (widget.visible && !old.visible) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _requested());
      if (_commandsLoadedAt == null || DateTime.now().difference(_commandsLoadedAt!) > const Duration(minutes: 1)) {
        unawaited(_loadCommands());
      }
    }
    // 切走了（換到別的會話）：手機的右側欄收起來（網頁端看不到這個會話時收起面板）。App 只是到背景時（visible 也是 false：
    // 點預覽裡的外部連結去 Safari 再回來）不收，回來時右側欄還在原處，跟網頁端一樣。
    if (!_current && !_inBackground) {
      _closeInspectorSheet();
      _secretCardOpen = false;
    }
    if (wasCurrent && !_current) _demoteBackgroundTab();
    _markSeen();
    // 編輯中的那則已經送出（這一輪剛好結束）：結束編輯，改好的內容留在輸入框。
    final editing = _editingQueue;
    if (editing != null && !widget.session.queue.any((item) => item.id == editing.id)) {
      _editingQueue = null;
      _stream.notice = '这条已经发出，改好的内容还在输入框里';
    }
    _dropQueuedSentIfBusy();
  }

  /// 佇列前方是否有發送失敗的使用者訊息或硬失敗的自動訊息擋住後續送出。
  bool get _queueBlocked =>
      userQueue(widget.session.queue).any((item) => item.state == 'failed') ||
      teamBlocker(widget.session.queue) != null;

  /// 統籌空閒直發途中 CLI 剛好轉忙而被後端留在等待佇列時，撤回剛樂觀建立的那一筆「已发送」氣泡，避免與待發送清單重複。
  /// 只在統籌會話執行，並只核對送出前不存在的新佇列項目，不影響一般會話與既有同文字氣泡。
  void _dropQueuedSentIfBusy() {
    final check = _leaderSentCheck;
    if (_team == null || check == null) return;
    if (!_steers.hasSent(check.id)) {
      _leaderSentCheck = null;
      return;
    }
    final cliState = widget.session.cli?.state;
    final busy = cliState == 'busy' || cliState == 'waiting' || _lastWorking || _lastAsking;
    if (_steers.dropQueuedSentFor(
      check.id,
      widget.session.queue,
      busy: busy,
      beforeIds: check.beforeIds,
      typed: _team?.isUserTyped,
    )) {
      _leaderSentCheck = null;
    }
  }

  void _teamChanged() {
    if (_mobileLayout && _team?.tab == LeaderTab.dashboard && _focus.hasFocus) {
      _focus.unfocus();
    }
    _rebuild();
  }

  // ── 離開期間的摘要（web/src/AwayCard.tsx 的 useAway）：看著這個會話時每半分鐘記一次「看到了」，切走、App 到背景時再記
  // 一次；回來時離開超過三分鐘，就從那之後的紀錄整理出摘要。送出下一句話、或摘要自己消失、被點了就收起。 ──
  ({int at, int back})? _awaySince;
  var _awayDismissed = false;
  Timer? _seenTimer;
  ({List<Item> items, int since, AwaySummary? summary})? _awayCache;

  void _watchAway() {
    final store = widget.prefs?.away;
    if (store == null) return;
    final id = widget.session.id;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (widget.visible) {
      final seen = store.lastSeen(id);
      if (seen != null && now - seen >= awayMs) {
        _awaySince = (at: seen, back: now);
        _awayDismissed = false;
      }
      store.markSeen(id, now);
      _seenTimer?.cancel();
      _seenTimer = Timer.periodic(
        const Duration(seconds: 30),
        (_) => store.markSeen(id, DateTime.now().millisecondsSinceEpoch),
      );
    } else if (_seenTimer != null) {
      _seenTimer!.cancel();
      _seenTimer = null;
      store.markSeen(id, now);
    }
  }

  /// 離開期間的摘要（讀進來的紀錄變了才重算）；回來之後你又送出了話、摘要收起了、什麼都沒發生時是 null。
  AwaySummary? _awaySummary(TranscriptFeed? feed) {
    final since = _awaySince;
    if (since == null || _awayDismissed || feed == null || !feed.loaded) return null;
    final items = feed.timeline.items;
    final cached = _awayCache;
    if (cached != null && identical(cached.items, items) && cached.since == since.at) return cached.summary;
    final spoke = items.any((item) => item is UserItem && item.at != null && item.at! > since.back);
    final summary = spoke ? null : awaySummary(items, since.at);
    _awayCache = (items: items, since: since.at, summary: summary);
    return summary;
  }

  @override
  void dispose() {
    ClientUpdate.instance.release(this);
    ClientMemoryRegistry.instance.unregisterSession(widget.session.id, _memoryProbe);
    _team
      ?..removeListener(_teamChanged)
      ..dispose();
    _poolListenedSpace?.unlisten(_onPoolSpaceEvent);
    _poolListenedSpace = null;
    _poolListenedLocalSpace?.unlisten(_onPoolSpaceEvent);
    _poolListenedLocalSpace = null;
    _disposePoolLocalGitFeed();
    terminal.removeListener(_terminalProgress);
    _progressTimer?.cancel();
    _cancelViewSettle();
    SessionHandles.unregister(
      widget.session.id,
      _restoreHandle,
      copy: _copyHandle,
      feedback: _feedbackHandle,
      decide: _decideHandle,
    );
    SessionDigests.instance.unmountLive(widget.session.id, lastOutputAt: widget.session.lastOutputAt);
    _panelTimer?.cancel();
    if (_seenTimer != null) {
      _seenTimer!.cancel();
      widget.prefs?.away.markSeen(widget.session.id, DateTime.now().millisecondsSinceEpoch);
    }
    _settings
      ..removeListener(_settingsChanged)
      ..dispose();
    _inspectorData?.dispose();
    _devDrag.dispose();
    _edgeLock.release();
    _edgeBack?.dispose();
    _edgeReveal.dispose();
    _cancelFetch();
    // WebSocket 送出途中整頁卸載：_stream.close() 會丟棄未完成的 submit 而不呼叫 _onSendSettled，
    // 訊息多半已送出，將存檔寫回目前草稿（去掉待送原文）並保留送出期間新打的字，避免下次打開殘留重送。
    if (_submittingStream && _pendingSend != null) {
      _pendingSend = null;
      _submittingStream = false;
      widget.prefs?.drafts.change(_draftKey, _draft.text);
    }
    // 頁面銷毀關閉連線時，_stream.close() 會清空未完成的 submit 而不回傳（訊息多半已送出）。
    _stream.close();
    _feed?.dispose();
    _steers.dispose();
    _subagentDockExpiry?.cancel();
    _unsent.dispose();
    terminal.dispose();
    _statusGitRunner.feed = null;
    _statusGitRunner.dispose();
    _git?.dispose();
    _unwatchMachine?.call();
    _unwatchUsage?.call();
    _unbindSpaceListeners(widget.space, widget.localSpace);
    cpaQuotaPlugin.removeListener(_cpaPluginChanged);
    _cpa?.removeListener(_rebuild);
    _plugins?.removeListener(_rebuild);
    SessionRequests.instance.removeListener(_requested);
    for (final addon in _addons) {
      addon.dispose();
    }
    _focus.removeListener(_typingChanged);
    _uiCardDraft.dispose();
    _draft.removeListener(_typingChanged);
    _draft.removeListener(_saveDraft);
    _draft.dispose();
    _poolPushMessage.dispose();
    _petStage.dispose();
    _focus.dispose();
    _termFocus.dispose();
    _switchTimer?.cancel();
    _graceTimer?.cancel();
    _arrivedTimer?.cancel();
    _answeredTimer?.cancel();
    _failureTimer?.cancel();
    _waitGraceTimer?.cancel();
    _leadTimer?.cancel();
    _gapTimer?.cancel();
    _flashTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _streamChanged() {
    if (!mounted) return;
    // PTY 的大小：接上時串流先通知這個、再交回放，回放照 PTY 的寬度解析（api/stream.dart）。
    if (_stream.size case final size?) terminal.resize(size.cols, size.rows);
    // 串流收到 gap（終端較早的輸出沒有保留）：8 秒後收起提示。
    _armGap();
    // 斷線了：後端不記得這頁在看終端，連上時再告訴它一次。
    if (!_online) {
      _viewSent = null;
      _viewCols = null;
      _viewRows = null;
      _cancelViewSettle();
    }
    // 拿不到輸入權（被別台接過去、斷線、CLI 結束）：回到輸入卡。為了完整回放自己重新接上時不算。
    if (_direct && !_canInput && !_stream.reclaiming) {
      _direct = false;
      if (_termFocus.hasFocus) _termFocus.unfocus();
    }
    // 連上時告訴後端在不在看（會話的「设备」照它寫）。要跟上一次通知時比：這裡讀 _online 已經是連上之後的值。
    final online = _online;
    if (online && !_wasOnline) _presence();
    _wasOnline = online;
    _syncLinkGrace();
    setState(() {});
    if (_offlineStash != null && !_flushingStash && _canInput) {
      unawaited(_flushOfflineStash());
    }
    if (_away) {
      // 樂觀解鎖期間或焦點中編輯 @成员 草稿時，不無聲收起鍵盤。
      if (!_switching && (_team?.toLeader() ?? true) && !_teamEditingMember && _focus.hasFocus) _focus.unfocus();
      return;
    }
    _switching = false;
    _switchTimer?.cancel();
    // 從另一台切過來：輸入卡亮一下，告訴你現在在這台輸入。
    final glow = arrivedFromOther(_fromOther, _stream.mine);
    _fromOther = false;
    if (glow) {
      _arrived = true;
      _arrivedTimer?.cancel();
      _arrivedTimer = Timer(const Duration(milliseconds: 900), () {
        if (mounted) setState(() => _arrived = false);
      });
    }
  }

  /// 對話紀錄寫的 CLI 狀態（沒有程序登記時判斷在不在工作）與輸入卡上的設定：變了才重畫整個畫面，
  /// 對話視圖自己聽新內容。
  String? _cliStatus;
  _Options? _options;
  void _feedChanged() {
    final status = _feed?.cliStatus;
    final feed = _feed;
    // 效能指標：看著對話時，新內容交給對話視圖了（帶著它的那一格畫好、點陣化完成時記下，見 state/render_timing.dart）。
    if (widget.visible && _view == StageView.chat) RenderTiming.instance.noteCommitted(widget.session.id);
    _closeAnswered();
    _tryJump();
    _tryMemoryGuardJump();
    // ⚡ 送進 CLI 的、CLI 空閒時直接送出的、送出後可能留在 CLI 輸入框裡的：出現在紀錄裡就不再追。
    if (feed != null) {
      _steers.items(feed.timeline.items, typed: _team?.isUserTyped);
      _unsent.items(feed.timeline.items);
      if (feed.loaded) {
        SessionDigests.instance.observeItems(
          widget.session.id,
          feed.timeline.items,
          lastOutputAt: widget.session.lastOutputAt,
        );
      }
    }
    // 卡片上寫的 CLI 正在做的那一步換了（等你的卡片在這裡建，對話視圖自己聽紀錄）。
    final open = feed?.timeline.open;
    final openKey = open == null ? null : '${open.key}\n${open.summary}\n${open.detail}';
    if (openKey != _openKey) setState(() => _openKey = openKey);
    if (feed != null && feed.loaded) _settings.observe(feed.available ? feed.timeline.status : feed.defaults);
    _syncMemberTyped();
    if (widget.session.agent == 'agy' && feed != null && feed.loaded) {
      final line = feed.statusLine;
      final at = line?['at'];
      final fresh = at is num && clock.now().millisecondsSinceEpoch - at < 3600000 ? line : null;
      final cycle = fresh != null && fresh['product'] == 'antigravity' ? fresh['cycle_mode'] : null;
      final perm = fresh?['permission_mode'] ?? (feed.available ? feed.timeline.status : feed.defaults)?.permissionMode;
      _maybeCheckAgyAuto(reportedAuto: cycle == 'auto' || perm == 'auto');
      _maybeVerifyAgyModelSwitch(fresh);
    }
    final options = _readOptions();
    // 在跑的子代理變了：像素寵物的小幫手跟著來、說拜拜；輸入卡上方子代理小卡的顯隱同步更新。
    final crew = feed?.crew ?? const <String>[];
    final now = clock.now().millisecondsSinceEpoch;
    final subagentList = feed == null ? const <Subagent>[] : _dockSubagents.sync(feed.subagents, now);
    final hasSubagentDock = subagentList.isNotEmpty;
    final subagentCounts = (
      subagentList.length,
      subagentList.where((agent) => agent.state == SubagentState.running).length,
    );
    _scheduleSubagentDockExpiry(now);
    // 輸入卡上方的工作小卡出現、收起了（新的命令、任務清單）：輸入區的留白、輸入卡的圓角、像素寵物蹲在哪裡跟著換。
    final docked = _dockShownFor(feed);
    if (docked != _dockShown || hasSubagentDock != _subagentDockShown || subagentCounts != _subagentDockCounts) {
      setState(() {
        _subagentDockShown = hasSubagentDock;
        _subagentDockCounts = subagentCounts;
      });
    }
    if (status != _cliStatus || options != _options || !identical(crew, _crew)) {
      setState(() {
        _cliStatus = status;
        _options = options;
        _crew = crew;
      });
    }
  }

  /// 上一次畫的時候，對話視圖算工作小卡用的狀態（看的是不是對話、會話在跑、CLI 在工作、先停下來等子代理、在等你）與小卡
  /// 在不在。
  ({bool chat, bool running, bool working, bool waiting, bool pending})? _dockInputs;
  var _dockShown = false;

  /// 團隊模式：CLI 正在做的那一輪不在現在看的分頁（本分頁對話清單不把這輪算作進行中，共用工作膠囊與目前命令小卡則照常顯示）。
  /// 統籌的每一輪都在「对话」：看「团队动态」（只有卡片）時一定是。
  bool _elsewhere(TeamLead? team, TranscriptFeed? feed) =>
      team != null && feed != null && team.conversationTab == LeaderTab.team;

  /// 照這一刻的紀錄，工作小卡在不在（跟對話視圖用同一組狀態、同一份紀錄算，兩邊同一格換）；看的是終端畫面時沒有。
  /// 團隊模式下「对话」與「团队动态」兩個分頁共用同一張目前命令小卡，不因這一輪歸屬另一分頁而隱藏。
  bool _dockShownFor(TranscriptFeed? feed) {
    final inputs = _dockInputs;
    if (feed == null || inputs == null || !inputs.chat) return false;
    if (_conversationDockShown case final shown?) return shown;
    final timeline = feed.timeline;
    final live = chatLive(
      running: inputs.running,
      working: inputs.working,
      waiting: inputs.waiting,
      open: timeline.open != null,
      pending: inputs.pending,
    );
    final turnTasks = cliOf(widget.session.agent)?.turnTasks ?? false;
    return workDockOf(timeline, live: live, turnTasks: turnTasks) != null;
  }

  var _agyAutoInitialChecked = false;
  var _agyAutoConflictChecked = false;
  var _agyAutoCapReady = false;

  /// `_settings`（含 `agyAutoStatus` 與 `overrides`）變動時重算 `_options`，使模式膠囊在會話閒置時也能立即反映後端判定。
  void _settingsChanged() {
    if (!mounted) return;
    final options = _readOptions();
    if (options != _options) {
      setState(() => _options = options);
    } else {
      setState(() {});
    }
  }

  /// Antigravity 支援 `agentAutoMode` 時主動查詢可用性：
  /// - 每個會話畫面首次必強制查詢一次，避免重開會話沿用舊狀態；
  /// - 收到 `auto` 回報時強制複查一次；
  /// - 後續若上次查詢失敗則由 `SessionOptions.ensureAgyAutoMode` 依退避間隔節流。
  void _maybeCheckAgyAuto({bool reportedAuto = false}) {
    if (widget.session.agent != 'agy' || !_running) return;
    if (widget.space.capabilities['agentAutoMode'] != true) return;
    _agyAutoCapReady = true;
    if (!_agyAutoInitialChecked) {
      _agyAutoInitialChecked = true;
      unawaited(_settings.ensureAgyAutoMode(force: true));
      return;
    }
    if (reportedAuto &&
        !_agyAutoConflictChecked &&
        _settings.agyAutoStatus != null &&
        _settings.agyAutoStatus!.mode != 'auto') {
      _agyAutoConflictChecked = true;
      unawaited(_settings.ensureAgyAutoMode(force: true));
      return;
    }
    if (_settings.agyAutoStatus == null) {
      unawaited(_settings.ensureAgyAutoMode());
    }
  }

  void _maybeVerifyAgyModelSwitch(Map<String, dynamic>? fresh) {
    if (fresh == null) return;
    final target = peekAgyModelSwitch(widget.space, sessionId: widget.session.id, replacesId: widget.session.replaces);
    if (target == null) return;
    final verdict = verifyAgyModelSwitch(target, fresh);
    if (!verdict.settled) return;
    clearAgyModelSwitch(widget.space, oldSessionId: widget.session.replaces, newSessionId: widget.session.id);
    if (verdict.notice case final text?) {
      _notice(text);
    } else if (verdict.success case final text?) {
      flash(text);
    }
  }

  String? _agyPendingSwitchTarget(Session session) {
    final local = peekPendingAgyModelSwitch(widget.space, sessionId: session.id);
    if (local != null) {
      return agyModelSwitchTargetLabel(model: local.requestedModel, effort: local.requestedEffort);
    }
    return agyModelSwitchTargetLabel(model: session.reconnect?.model, effort: session.reconnect?.effort);
  }

  /// 審批模式、模型、思考強度與快速模式（web/src/SessionOptions.tsx）：statusLine 比紀錄即時，一小時內的優先；
  /// 還沒有紀錄時（新的 Codex 會話第一輪之前）照 CLI 的設定檔。
  _Options? _readOptions() {
    final feed = _feed;
    if (feed == null || !feed.loaded) return null;
    final status = feed.available ? feed.timeline.status : feed.defaults;
    final line = feed.statusLine;
    final at = line?['at'];
    final fresh = at is num && clock.now().millisecondsSinceEpoch - at < 3600000 ? line : null;
    final isAgy = widget.session.agent == 'agy';
    final authenticating = isAgy && isAgyAuthenticatingStatusLine(fresh);
    final freshModelMap = !authenticating && fresh?['model'] is Map ? fresh!['model'] as Map : null;
    final display = freshModelMap?['display_name'];
    final rawMode = fresh?['permission_mode'] as String? ?? status?.permissionMode;
    final mode = isAgy
        ? agyDisplayMode(
            reportedMode: rawMode,
            autoStatus: _settings.agyAutoStatus,
            statusLine: fresh,
            awaitBackendCheck: widget.space.capabilities['agentAutoMode'] == true && _running,
          )
        : rawMode;
    String? nonEmpty(Object? value) => value is String && value.trim().isNotEmpty ? value.trim() : null;
    if (isAgy) {
      // Antigravity 的非 authenticating statusLine 即是本會話最後一次實際回報的模型，不受一小時門檻限制；
      // 只有尚未收到非 authenticating 狀態列（剛重連或仍在 authenticating）時才退回啟動參數。
      final validLine = !isAgyAuthenticatingStatusLine(line) ? line : null;
      final validModelMap = validLine?['model'] is Map ? validLine!['model'] as Map : null;
      final rawModel =
          nonEmpty(validModelMap?['display_name']) ??
          nonEmpty(validModelMap?['id']) ??
          agyModelOfArgs(widget.session.args);
      final resolvedModel = (rawModel ?? modelLabel(status)).replaceFirst(
        RegExp(r'\s*\(1M context\)', caseSensitive: false),
        ' · 1M',
      );
      final lineEffort = validLine == null
          ? null
          : (nonEmpty((validLine['effort'] as Map?)?['level']) ?? nonEmpty(validModelMap?['effort']));
      final resolvedEffort =
          lineEffort ??
          agyLabelEffort(resolvedModel) ??
          agySlugEffort(resolvedModel) ??
          agyEffortOfArgs(widget.session.args) ??
          nonEmpty(status?.effort);
      return (
        mode: mode,
        model: resolvedModel,
        effort: resolvedEffort?.toLowerCase(),
        fast: (fresh?['fast_mode'] as bool?) ?? status?.speed == 'fast',
      );
    }
    return (
      mode: mode,
      model: display is String && display.isNotEmpty
          ? display.replaceFirst(RegExp(r'\s*\(1M context\)', caseSensitive: false), ' · 1M')
          : modelLabel(status),
      effort: ((fresh?['effort'] as Map?)?['level'] as String?) ?? status?.effort,
      fast: (fresh?['fast_mode'] as bool?) ?? status?.speed == 'fast',
    );
  }

  _Options _withPendingModelSwitch(_Options applied) {
    final pending = _reconnectingModel;
    if (pending == null) return applied;
    final nextModel = pending.model != null && pending.model!.trim().isNotEmpty ? pending.model!.trim() : applied.model;
    final nextEffort =
        (pending.effort != null && pending.effort!.trim().isNotEmpty ? pending.effort!.trim().toLowerCase() : null) ??
        (pending.model != null ? (agyLabelEffort(nextModel) ?? agySlugEffort(nextModel)) : null) ??
        applied.effort;
    return (mode: applied.mode, model: nextModel, effort: nextEffort, fast: applied.fast);
  }

  bool get _online => _stream.link == StreamLink.online;

  /// 工作區事件 WebSocket 已啟動但處於非在線狀態時，頂欄與 LinkPill 同步顯示斷線，消除雙連線「假在線」。
  bool get _eventsOffline => widget.space.events != null && widget.space.link != Link.online;

  bool get _allOnline => _online && !_eventsOffline;

  /// 斷線超過 4 秒才浮出「连接已断开，正在重试」；雙連線任一條斷線皆啟動計時，雙連線恢復後收起。
  void _syncLinkGrace() {
    if (_allOnline) {
      _graceTimer?.cancel();
      _graceTimer = null;
      _grace = false;
    } else if (_graceTimer == null && !_grace) {
      _graceTimer = Timer(const Duration(seconds: 4), () {
        _graceTimer = null;
        if (mounted && !_allOnline) setState(() => _grace = true);
      });
    }
  }

  void _stashOffline(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    setState(() {
      _offlineStash = _offlineStash == null ? trimmed : '${_offlineStash!}\n$trimmed';
    });
  }

  void _cancelOfflineStash() {
    final stashed = _offlineStash;
    if (stashed == null) return;
    setState(() => _offlineStash = null);
    if (_draft.text.trim().isEmpty) {
      _draft.value = TextEditingValue(
        text: stashed,
        selection: TextSelection.collapsed(offset: stashed.length),
      );
    }
  }

  Future<void> _flushOfflineStash() async {
    final text = _offlineStash;
    if (text == null || _flushingStash || !_canInput) return;
    _flushingStash = true;
    setState(() => _offlineStash = null);
    final sent = _team == null ? await _send(text, true) : await _sendTeam(text, true);
    _flushingStash = false;
    if (!mounted) return;
    if (!sent) {
      setState(() => _offlineStash = _offlineStash == null ? text : '$text\n${_offlineStash!}');
    } else {
      showToast(context, '已自动发送暂存消息', success: true, duration: const Duration(seconds: 2));
    }
  }

  void _submitDraftFromSheet() {
    final text = _draft.text.trim();
    if (text.isEmpty) return;
    if (_canInput) {
      _draft.clear();
      unawaited(
        (_team == null ? _send(text, true) : _sendTeam(text, true)).then((sent) {
          if (!sent && mounted) _draft.value = prependDraftValue(_draft.value, text);
        }),
      );
    } else if (_running && !_online && !_stream.kicked) {
      _draft.clear();
      _stashOffline(text);
    }
  }

  Future<void> _renameSession(String? name) async {
    await widget.space.api.patch<Object?>('/sessions/${Uri.encodeComponent(widget.session.id)}', {'name': name});
  }

  void _jumpNextWaiting() {
    final onSelect = widget.onSelect;
    if (onSelect == null) return;
    final next = widget.space.sessions
        .where(
          (item) =>
              item.id != widget.session.id &&
              (sessionState(item, widget.now) == SessionState.attention ||
                  item.approval != null ||
                  item.pendingApprovalCount > 0),
        )
        .firstOrNull;
    if (next != null) onSelect(next.id);
  }

  /// 剛處理完一張等你的卡片：對話最後寫一行「下一个待处理」。送出下一句話、離開這個會話就收起。
  var _handled = false;

  void _toggleStageView() {
    if (_feed == null) return;
    final next = _view == StageView.chat ? StageView.terminal : StageView.chat;
    setState(() {
      _view = next;
      if (next == StageView.terminal) _terminalNotice = null;
    });
    if (next == StageView.terminal) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _termKey.currentState?.bottom());
    }
  }

  /// 為審批模式膠囊補齊手機緊湊短標籤與高危模式視覺標示。
  Widget? _withModeBadge(Widget? chip, String? mode) {
    if (chip == null || mode == null || mode.isEmpty) return chip;
    final normalized = mode.trim();
    final compact = switch (normalized) {
      'default' || 'on-request' || 'untrusted' || 'manual' || 'ask' => '手动',
      'acceptEdits' || 'workspace-write' || 'autoEdit' => '自动编辑',
      'plan' => '计划',
      'auto' || 'on-failure' => '自动',
      'dontAsk' => '免询问',
      'bypassPermissions' || 'yolo' || 'never' => '跳过权限',
      'danger-full-access' => '完全访问',
      _ => null,
    };
    final danger =
        normalized == 'bypassPermissions' ||
        normalized == 'yolo' ||
        normalized == 'danger-full-access' ||
        normalized == 'never';
    if (compact == null && !danger) return chip;
    if (chip is OptionMenu) {
      return OptionMenu(
        key: chip.key,
        label: chip.label,
        text: chip.text,
        icon: chip.icon,
        glyph: chip.glyph,
        after: chip.after,
        look: chip.look,
        compactLabel: chip.compactLabel ?? compact,
        danger: chip.danger || danger,
        value: chip.value,
        options: chip.options,
        sections: chip.sections,
        compact: chip.compact,
        toggles: chip.toggles,
        footer: chip.footer,
        actions: chip.actions,
        note: chip.note,
        disabled: chip.disabled,
        onSelect: chip.onSelect,
        onOpen: chip.onOpen,
        slider: chip.slider,
        controller: chip.controller,
        heading: chip.heading,
        waiting: chip.waiting,
        busy: chip.busy,
        error: chip.error,
        onDismiss: chip.onDismiss,
        holdOpen: chip.holdOpen,
        protect: chip.protect,
      );
    }
    if (chip is OptionChip) {
      return OptionChip(
        key: chip.key,
        text: chip.text,
        label: chip.label,
        look: chip.look,
        compactLabel: chip.compactLabel ?? compact,
        danger: chip.danger || danger,
        leading: chip.leading,
        after: chip.after,
        open: chip.open,
        expanded: chip.expanded,
        focused: chip.focused,
        onTap: chip.onTap,
      );
    }
    return chip;
  }

  void _openBranchSheet(GitStatus initial, {required bool readOnly}) {
    final menus = _statusGitMenus(GitItemLook.sheet);
    unawaited(
      showPageSheet<void>(
        context,
        title: '分支',
        builder: (page) {
          final git = _git;
          Widget body(BuildContext context) {
            final json = git?.status;
            return LevelsPage(
              title: '分支',
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
              onClose: () => Navigator.of(page).maybePop(),
              builder: (context, levels) => BranchMenu(
                menus: menus,
                levels: levels,
                status: json == null ? initial : GitStatus.fromJson(json),
                sheet: true,
                readOnly: readOnly,
              ),
            );
          }

          if (git == null) return body(page);
          return ListenableBuilder(listenable: git, builder: (context, _) => body(context));
        },
      ),
    );
  }

  String get _status => _online ? (_stream.processStatus ?? widget.session.status) : widget.session.status;

  bool get _running => _status == 'running';

  /// 輸入權不在這台（別台在用，或空著、這台只在看）：輸入區變灰、浮出「切换到这台」。剛送出申請、在等後端回覆時不算
  /// （打開會話、原持有者重新接上，見 logic/control_reclaim.dart 的 controlAway）。
  bool get _away => controlAway(_running, _online, _stream.mine, _stream.acquiring);

  bool get _canInput => _stream.mine && _online && _running;

  /// 看得到終端（終端會話一直是；有對話視圖的，頂欄切到「终端」或「在终端里选」之後）。
  bool get _terminalShown => _feed == null || _view == StageView.terminal;

  /// 送出途中正在傳輸的原文（輸入框已先清空，本機草稿存檔需暫時保留原文，避免切走或 CLI 結束時遺失）。
  String? _pendingSend;

  /// 最近一次在輸入框看到的草稿（供頁面卸載後控制器已釋放時收尾存檔）。
  var _lastDraftText = '';

  /// 是否正在等待 WebSocket `submit` 回傳確認（供 dispose 區分 WebSocket 送出與 HTTP 排隊／團隊發送）。
  var _submittingStream = false;

  /// 草稿改了：記在這台（300 毫秒沒再改才寫進檔案）；送出期間存檔保留待送原文加目前草稿。
  void _saveDraft() {
    _lastDraftText = _draft.text;
    final pending = _pendingSend;
    final stored = pending == null ? _draft.text : prependDraft(pending, _draft.text);
    widget.prefs?.drafts.change(_draftKey, stored);
  }

  void _onSendStarted(String original) {
    _pendingSend = original;
    widget.prefs?.drafts.change(_draftKey, original);
  }

  void _onSendSettled(String original, bool sent) {
    final pending = _pendingSend;
    _pendingSend = null;
    final drafts = widget.prefs?.drafts;
    if (mounted) {
      if (!sent) {
        // 即使 Composer 因 CLI 結束被換成 EndedCard，SessionScreen 仍掛載，放回控制器後恢復會話即可看到原文。
        _draft.value = prependDraftValue(_draft.value, original);
      } else {
        drafts?.change(_draftKey, _draft.text);
      }
      return;
    }
    // 頁面已卸載（控制器已釋放）：直接維護本機草稿存檔，避免團隊發送或 HTTP 請求失敗時原文遺失。
    if (drafts == null) return;
    final expected = pending == null ? '' : prependDraft(pending, _lastDraftText);
    final saved = drafts.text(_draftKey);
    if (!sent) {
      if (saved == expected) {
        drafts.change(_draftKey, prependDraft(original, _lastDraftText));
      } else if (!saved.contains(original)) {
        drafts.change(_draftKey, prependDraft(original, saved));
      }
    } else if (pending != null && saved == expected) {
      drafts.change(_draftKey, _lastDraftText);
    }
  }

  /// 正在打字時收起鍵帽；焦點變更也要重排安全區，空草稿不能依賴後續鍵盤尺寸通知。
  void _typingChanged() {
    final focused = _focus.hasFocus;
    final typing = focused && _draft.text.isNotEmpty;
    final teamEditing =
        _team != null &&
        _away &&
        !_switching &&
        focused &&
        _draft.text.isNotEmpty &&
        (!_team!.toLeader() || _teamEditingMember);
    if ((typing != _typing || focused != _composerFocused || teamEditing != _teamEditingMember) && mounted) {
      setState(() {
        _typing = typing;
        _composerFocused = focused;
        _teamEditingMember = teamEditing;
      });
    }
  }

  // ── 按需分級補齊終端（L0: 32 KB / 120 行 -> L1: 256 KB / 1,500 行 -> L2: 5,000 行完整回放） ──

  late final TerminalPreload _preload = TerminalPreload(
    terminal: terminal,
    fetchWindow:
        ({
          required onSize,
          required onFrame,
          required onGap,
          required onReplayed,
          required onFailed,
          tailBytes,
          tailLines,
          onModes,
          onMeta,
        }) => _stream.fetchFull(
          tailBytes: tailBytes,
          tailLines: tailLines,
          onModes: onModes,
          onMeta: onMeta,
          onSize: onSize,
          onFrame: onFrame,
          onGap: onGap,
          onReplayed: onReplayed,
          onFailed: () {
            onFailed();
            if (mounted && _loadingOlderTerminal && !_preload.busy) {
              setState(() => _loadingOlderTerminal = false);
            }
          },
        ),
    cursor: () => _stream.cursor,
    adopt: _stream.adoptFull,
    adoptWindow: _stream.adoptFull,
    // 補不成又有人在等（載入更早記錄、複製輸出）：照以前的做法從頭重新接上。
    fallback: (done) => _stream.loadAll(
      done: () {
        if (mounted && _loadingOlderTerminal) {
          setState(() => _loadingOlderTerminal = false);
        } else {
          _loadingOlderTerminal = false;
        }
        done();
      },
    ),
    onCommitted: (gap) {
      _loadingOlderTerminal = false;
      _terminalTier = 2;
      if (!mounted) return;
      // 補齊的那一份前面的輸出沒有保留：看著終端就提示，不然等切到終端時再提示。
      if (gap) {
        if (_terminalInView) {
          _showGap();
        } else {
          _gapLater = true;
        }
      }
      setState(() {});
    },
  );

  /// 對話模式下不在背景無條件拉取 8 MB 完整回放；離開畫面或切回對話時取消未等待的補齊任務。
  void _schedulePreload() {
    if (!widget.visible || !_terminalShown) {
      _cancelTier1Fetch();
    }
    _preload.schedule(wanted: false, visible: widget.visible && _terminalShown);
  }

  /// 切到「终端」時將 L0（120 行）無縫升級至 L1（256 KB / 1,500 行）影子終端。
  void _startTier1Fetch() {
    if (_tier1Fetch != null || _preload.busy || !_online) return;
    if (terminal.maxLines < interactiveTerminalLines) {
      terminal.setMaxLines(interactiveTerminalLines);
    }
    terminal.beginShadow(maxLines: interactiveTerminalLines);
    var replayed = false;
    var gap = false;
    var fetchedHasOlder = false;
    var last = 0;
    late final FullReplay replay;
    bool isCurrent() => identical(_tier1Fetch, replay);
    void commit() {
      if (!isCurrent() || !replayed || last < _stream.cursor) return;
      if (!terminal.shadowSettled) {
        terminal.onShadowSettled = commit;
        return;
      }
      _tier1Fetch = null;
      replay.close();
      terminal.commitShadow();
      _terminalTier = 1;
      _stream.adoptFull(last, stillPartial: fetchedHasOlder);
      if (!mounted) return;
      if (gap) {
        if (_terminalInView) {
          _showGap();
        } else {
          _gapLater = true;
        }
      }
      setState(() {});
    }

    replay = _stream.fetchFull(
      tailBytes: interactiveReplayTail.bytes,
      tailLines: interactiveReplayTail.lines,
      onModes: (modes) {
        if (isCurrent()) terminal.applyShadowModes(modes);
      },
      onMeta: (hasOlder) {
        if (isCurrent()) fetchedHasOlder = hasOlder;
      },
      onSize: (cols, rows) {
        if (isCurrent()) terminal.resizeShadow(cols, rows);
      },
      onFrame: (sequence, data) {
        if (!isCurrent() || sequence <= last) return;
        last = sequence;
        terminal.writeShadow(data);
        commit();
      },
      onGap: () {
        if (isCurrent()) gap = true;
      },
      onReplayed: () {
        if (!isCurrent()) return;
        replayed = true;
        commit();
      },
      onFailed: () {
        if (!isCurrent()) return;
        _tier1Fetch = null;
        terminal.cancelShadow();
      },
    );
    _tier1Fetch = replay;
  }

  void _cancelTier1Fetch() {
    final fetch = _tier1Fetch;
    if (fetch == null) return;
    _tier1Fetch = null;
    fetch.close();
    terminal.cancelShadow();
  }

  /// 使用者點擊「加载更早终端记录」或「复制输出」時升級至 L2（5,000 行）並拉取完整回放。
  void _loadFullTerminal([VoidCallback? done]) {
    _cancelTier1Fetch();
    _terminalTier = 2;
    if (terminal.maxLines < defaultTerminalLines) {
      terminal.setMaxLines(defaultTerminalLines);
    }
    if (!_loadingOlderTerminal && mounted) {
      setState(() => _loadingOlderTerminal = true);
    } else {
      _loadingOlderTerminal = true;
    }
    _preload.start(() {
      if (mounted) {
        setState(() => _loadingOlderTerminal = false);
      } else {
        _loadingOlderTerminal = false;
      }
      done?.call();
    });
  }

  void _cancelFetch() {
    _cancelTier1Fetch();
    _preload.cancel();
    _loadingOlderTerminal = false;
  }

  /// 會話退入背景 Offstage 時：對話模式降回 L0（120 行）並釋放終端排版段落與已送出附件快取。
  void _demoteBackgroundTab() {
    if (_current) return;
    if (!_terminalShown) {
      _cancelFetch();
      if (hasTranscript(widget.session.agent)) {
        final beforeLines = terminal.bufferedLines;
        terminal.setMaxLines(chatTerminalLines);
        if (_terminalTier > 0) {
          _terminalTier = 0;
          if (terminal.bufferedLines < beforeLines) {
            _stream.partial = true;
          }
        }
      }
    }
    _termKey.currentState?.clearCachedParagraphs();
    _pruneUploadedForDraft();
  }

  void _trimBackgroundResources() {
    if (_current) return;
    _demoteBackgroundTab();
  }

  // ── 終端較早的輸出沒有保留的提示（網頁端 SessionView 的 gap）：串流送來的那一刻起 8 秒後自己收起，只在看終端時顯示。 ──

  /// 上一次照它排了收起的那一刻（[SessionStream.gap]）。
  var _gapArmed = 0;
  Timer? _gapTimer;

  /// 背景補齊的那一份前面有缺口、換上時終端不在眼前：切到終端時再提示一次。
  var _gapLater = false;

  /// 終端在眼前（網頁端的 termShown：會話看得到、看的是終端）。
  bool get _terminalInView => widget.visible && _terminalShown;

  /// 串流記下的缺口換了：8 秒後收起。
  void _armGap() {
    final at = _stream.gap;
    if (at == 0 || at == _gapArmed) return;
    _gapArmed = at;
    _gapTimer?.cancel();
    _gapTimer = Timer(const Duration(seconds: 8), () {
      if (mounted && _stream.gap == at) setState(() => _stream.gap = 0);
    });
  }

  /// 現在提示一次（背景補齊的那一份有缺口）。
  void _showGap() {
    _stream.gap = DateTime.now().millisecondsSinceEpoch;
    _armGap();
  }

  /// 終端畫面跟後端的約定（每次畫完檢查一次）：
  /// - 終端尺寸由「正在看終端畫面」的頁面一起決定：看得到時回報塞得下的欄列數，看對話或在背景時不參與（`view`）。
  /// - 只拿了最近一段、現在要看終端：在背景補完整的回放（先照舊畫著最近那一段），補不成時從頭重新接上（照著畫的終端先清掉）。
  /// - CLI 開了焦點回報（DECSET 1004）：照這頁在不在眼前回報 `ESC[I`、`ESC[O`，讓「只在沒看時通知」的 CLI 照常提醒。
  void _syncTerminal() {
    if (!mounted) return;
    final looking = widget.visible && _running && _terminalShown;
    final fit = _fit;
    if (_online) {
      final key = looking && fit != null ? '${fit.cols}x${fit.rows}' : 'off';
      final media = MediaQuery.of(context);
      final cause =
          '${media.size.width}x${media.size.height}:${media.viewInsets.bottom}:'
          '${widget.prefs?.terminalFontSize(touch: UiScale.touchOf(context))}';
      if (key == _viewSent) {
        // 提示列出現又收起（大小回到已回報的）：不必回報；視窗等改了但大小沒變，也記下現在的。
        _cancelViewSettle();
        _viewCause = cause;
      } else if (key == 'off' ||
          _viewSent == null ||
          _viewSent == 'off' ||
          cause != _viewCause ||
          fit!.cols != _viewCols) {
        // 開始看、不看了、改了視窗大小、鍵盤開合、改了字級，或欄數變了（側欄、右側面板開合）：馬上回報。欄數不馬上跟上時，
        // 終端會先換成閱讀版、回報後再換回來，閃一下。
        _sendView(key, fit, cause);
      } else if (_viewRows != null && (fit.rows - _viewRows!).abs() <= 1) {
        // 頁面內單行狀態／排隊膠囊出現或收起、列數僅差 1 列時只調整本地視窗，避免觸發 PTY SIGWINCH 整屏重繪。
        _viewSettle?.cancel();
        _viewSettle = null;
        _viewPending = null;
      } else if (key != _viewPending) {
        // 只有列數變了（差 2 列以上）：每次變化重新計時，穩定了才回報。
        _viewPending = key;
        _viewSettle?.cancel();
        _viewSettle = Timer(terminalViewSettle, _flushView);
        _viewMaxWait ??= Timer(terminalViewMaxWait, _flushView);
      }
    }
    if (_terminalShown) {
      if (terminal.maxLines < interactiveTerminalLines) {
        terminal.setMaxLines(interactiveTerminalLines);
      }
      if (_terminalTier == 0) {
        if (_stream.partial) {
          _startTier1Fetch();
        } else {
          _terminalTier = 1;
        }
      }
    }
    _schedulePreload();
    // 背景補齊的那一份有缺口、換上時看的是對話：切到終端了，提示一次。
    if (_gapLater && _terminalInView) {
      _gapLater = false;
      setState(_showGap);
    }
    if (!_canInput || !terminal.focusReporting) {
      _focusReported = null;
    } else if (_focusReported != widget.visible) {
      _focusReported = widget.visible;
      _stream.send(utf8.encode(widget.visible ? '\x1b[I' : '\x1b[O')).catchError((Object _) {});
    }
  }

  void _cancelViewSettle() {
    _viewSettle?.cancel();
    _viewSettle = null;
    _viewMaxWait?.cancel();
    _viewMaxWait = null;
    _viewPending = null;
  }

  /// 列數穩定了（或等到上限）：照現在塞得下的大小回報。
  void _flushView() {
    _cancelViewSettle();
    if (!mounted || !_online) return;
    final now = _fit;
    final looking = widget.visible && _running && _terminalShown;
    final key = looking && now != null ? '${now.cols}x${now.rows}' : 'off';
    if (key == _viewSent) return;
    if (key != 'off' &&
        _viewSent != null &&
        _viewSent != 'off' &&
        now!.cols == _viewCols &&
        _viewRows != null &&
        (now.rows - _viewRows!).abs() <= 1) {
      return;
    }
    _sendView(key, now, _viewCause);
  }

  /// 告訴後端這頁看不看終端、塞得下的欄列數（`view`）。
  void _sendView(String key, ({int cols, int rows})? fit, String? cause) {
    _cancelViewSettle();
    _viewSent = key;
    _viewCause = cause;
    _viewCols = key == 'off' ? null : fit!.cols;
    _viewRows = key == 'off' ? null : fit!.rows;
    _stream.view(active: key != 'off', cols: key != 'off' ? fit!.cols : null, rows: key != 'off' ? fit!.rows : null);
  }

  /// 送進終端（鍵帽、直接鍵入、實體鍵盤）：有了輸入，CLI 先前的提醒算處理過了。
  void _raw(String data) {
    _settle();
    _stream.send(utf8.encode(data)).catchError((Object error) => _notice(error.toString()));
  }

  /// 直接鍵入打的字：黏滯的 Ctrl、Alt 套在打的那一個字上（網頁端 SessionView 的 terminalData）。
  void _terminalInput(String data, {bool typed = false}) {
    final armed = _modifiers.ctrl || _modifiers.alt;
    if (armed && typed && data.runes.length == 1) {
      _raw(applyModifiers(data, _modifiers));
      setState(() => _modifiers = noModifiers);
      return;
    }
    _raw(data);
  }

  /// 鍵帽：「/」在不是直接鍵入時打開斜杠命令面板（直接鍵入時照原樣送進終端，交給 CLI 自己的選單）；方向鍵、Tab 只是在
  /// CLI 的選單裡移動，還沒回應，提醒照樣留著。
  void _sendKey(KeyId id) {
    if (id == KeyId.slash && !_direct && hasTranscript(widget.session.agent)) {
      _openCommands();
      return;
    }
    final data = encodeKey(id, _modifiers, terminal.applicationCursor);
    if (moveKeys.contains(id)) {
      _stream.send(utf8.encode(data)).catchError((Object error) => _notice(error.toString()));
    } else {
      _raw(data);
    }
    if (_modifiers.ctrl || _modifiers.alt) setState(() => _modifiers = noModifiers);
  }

  /// 斜杠命令面板（鍵帽的「/」）。
  void _openCommands() {
    if (!hasTranscript(widget.session.agent)) return;
    showCommandSheet(context, commands: _commands, onPick: _pickCommand);
  }

  /// 直接鍵入（「+」裡的「直接键入」）：先切到終端畫面、換成直接鍵入，再把焦點放進終端（鍵盤出來）。
  void _enterDirect() {
    if (!_canInput) return;
    setState(() {
      _view = StageView.terminal;
      _terminalNotice = null;
      _composing = false;
      _direct = true;
    });
    _termFocus.requestFocus();
  }

  /// 返回輸入框（狀態列的「直接键入」）。電腦上記住你要用輸入卡，焦點放進輸入卡接著打字。
  void _leaveDirect() {
    setState(() => _direct = false);
    _termFocus.unfocus();
    if (!UiScale.touchOf(context)) {
      setState(() => _composing = true);
      _focus.requestFocus();
    }
  }

  /// 要在 CLI 自己的畫面裡操作（會打開選單的命令、讀不到選單）：切到終端；電腦上直接把鍵盤交給終端。
  void _openTerminalMenu() {
    if (!mounted) return;
    setState(() {
      _view = StageView.terminal;
      _terminalNotice = null;
    });
    // 讀選單是非同步的，讀完時可能已經換到別的會話：藏起來的不拿焦點（見 build 的直接鍵入）。
    if (!UiScale.touchOf(context) && _canInput && widget.visible) {
      setState(() {
        _composing = false;
        _direct = true;
      });
      _termFocus.requestFocus();
    }
  }

  /// 對話下半部露出的小終端失去焦點（點了輸入卡、會話欄…）：回到輸入卡（網頁端 Terminal 的 onFocusChange：對話畫面
  /// 露出的小終端，點到別處就回到輸入卡；終端畫面照舊是直接鍵入，按「返回输入框」才換回）。
  void _termFocusChanged() {
    if (!mounted || _termFocus.hasFocus || !_direct) return;
    if (_feed != null && _view == StageView.chat) setState(() => _direct = false);
  }

  // ── 提問卡的上文（web/src/SessionView.tsx 的 lead、sentLead、lacksDisplay、leadHook，見 logic/ask_lead.dart）：Claude Code
  // 回答後才把提問前面那段話寫進對話紀錄，對話裡還沒有這次提問時，用 CLI 顯示回覆時交來的原文（`approval.lead`）；沒有交
  // （舊版、舊的會話）才從終端讀。終端上提問表單可能還沒畫完：讀不到就隔一下再讀，最多四次。 ──

  /// 這張提問卡要放的提問前說明；沒有時是 null。在 build 裡呼叫：要讀終端時開始讀（讀完 setState）。
  AskLeadCard? _askLeadCard(Session session, Approval? approval) {
    // Codex 的提問不用：它在提問前就把那段話寫進紀錄，對話裡已經看得到。
    final id = approval != null && approval.questions.isNotEmpty && !approval.drive ? approval.id : null;
    final open = id != null && _feed?.timeline.open?.name != 'AskUserQuestion';
    final sent = id != null ? approval!.lead : null;
    if (!open || sent != null) _stopLead();
    if (!open) return null;
    // CLI 交來的：對話裡已經有、或這一輪提問前沒寫字時不放（見 freshLead）。
    if (sent != null) {
      final text = freshLead(sent, _feed?.timeline.items ?? const []);
      return text == null ? null : (text: text, markdown: true, hook: null);
    }
    _readLead(id, approval!.questions.first.question);
    final lead = _lead;
    if (lead == null || lead.id != id) return null;
    // 讀不到，而且這個會話啟動時沒有加上交出說明的 hook（更新前開的，或那時關著）：寫出原因，可以重新連接（這一輪做完
    // 再連，對話接著）。設定裡關掉、這一版 Claude Code 不支援的不提。
    final hooks = session.hooks;
    final lacks =
        lead.text == null &&
        (cliOf(session.agent)?.displayHook ?? false) &&
        hooks != null &&
        !hooks.contains('display');
    AskLeadHook? hook;
    if (lacks) {
      _watchDisplayHook(session.agent);
      final display = _displayHook;
      if (display != null && display.enabled && display.supported) {
        final phase = reconnectPhase(session);
        hook = (
          scheduled: phase == ReconnectPhase.pending || phase == ReconnectPhase.running || phase == ReconnectPhase.held,
          onReconnect: _reconnectForLead,
        );
      }
    }
    return (text: lead.text, markdown: false, hook: hook);
  }

  /// 從終端讀這個提問的說明（已經在讀、讀過了就不再讀）：先等 300 毫秒，讀不到再隔 700 毫秒，最多四次。
  void _readLead(String id, String question) {
    if (_leadReading == id) return;
    _leadTimer?.cancel();
    _leadReading = id;
    var tries = 0;
    void read() {
      if (!mounted || _leadReading != id) return;
      final text = askLead(terminal.text().split('\n'), question);
      if (text == null && ++tries < 4) {
        _leadTimer = Timer(const Duration(milliseconds: 700), read);
        return;
      }
      setState(() => _lead = (id: id, text: text));
    }

    _leadTimer = Timer(const Duration(milliseconds: 300), read);
  }

  /// 不必讀了（沒有提問、CLI 交來了說明、對話裡已經有這一步）：停下，讀到的不再算。
  void _stopLead() {
    _leadTimer?.cancel();
    _leadTimer = null;
    _leadReading = null;
    _lead = null;
  }

  /// 讀 Agent 設定裡的 hook（30 秒內讀過就不再讀）：交出說明的那個開著、這一版 CLI 加得上，才給「重新连接」。
  void _watchDisplayHook(String agent) {
    final at = _displayHookAt;
    if (at != null && DateTime.now().difference(at) < const Duration(seconds: 30)) return;
    _displayHookAt = DateTime.now();
    widget.space.api
        .get<Map<String, dynamic>>('/agents/${Uri.encodeComponent(agent)}/hooks')
        .then((json) {
          final hooks = (json['hooks'] as List? ?? const []).whereType<Map>();
          final display = hooks.where((hook) => hook['id'] == 'display').firstOrNull;
          final next = display == null
              ? null
              : (enabled: display['enabled'] == true, supported: display['supported'] != false);
          if (mounted && next != _displayHook) setState(() => _displayHook = next);
        })
        .catchError((Object _) {});
  }

  /// 提問卡上的「重新连接」：這一輪做完了就現在做（換到取代它的新會話），還在工作就排定（按鈕換成「已排定重新连接」）。
  /// 沒成功的原因寫在輸入卡上方。
  Future<void> _reconnectForLead() async {
    clearAgyModelSwitch(widget.space, oldSessionId: widget.session.id);
    try {
      final result = await widget.space.api.post<Map<String, dynamic>>(
        '/sessions/${Uri.encodeComponent(widget.session.id)}/reconnect',
        const {},
        reconnectWait,
      );
      final next = result['session'];
      if (next is Map) widget.onReplaced?.call(Session.fromJson(next.cast<String, dynamic>()));
    } catch (error) {
      if (mounted) _notice(error is ApiError ? error.message : '$error');
    }
  }

  /// 選項列換模型、強度（Antigravity）：帶著選的模型、強度重新連接，接著同一段對話。這一輪做完了就現在換（換到取代它
  /// 的新會話），還在工作就排定；只作用於這個會話，不改 CLI 的共用設定與其他會話。
  ///
  /// 請求送出期間暫時停用選單並顯示目標模型，防止重複點擊觸發 400；不寫入 `_settings.overrides`，後端回錯、逾時或之後在
  /// 提示條取消時，選項列自動回到 CLI 實際的模型，「恢复这段对话」也不會帶上沒生效的模型。
  Future<void> _reconnectWith({String? model, String? effort}) async {
    if (_reconnectingModel != null) return;
    setState(() => _reconnectingModel = (model: model, effort: effort));
    flash('正在切换模型…');
    try {
      final result = await widget.space.api.post<Map<String, dynamic>>(
        '/sessions/${Uri.encodeComponent(widget.session.id)}/reconnect',
        {'model': ?model, 'effort': ?effort},
        reconnectWait,
      );
      final next = result['session'];
      if (next is Map) {
        final replaced = Session.fromJson(next.cast<String, dynamic>());
        if (widget.session.agent == 'agy' && (model != null || effort != null)) {
          recordAgyModelSwitch(
            widget.space,
            oldSessionId: widget.session.id,
            newSessionId: replaced.id,
            requestedModel: model,
            requestedEffort: effort,
          );
        }
        widget.onReplaced?.call(replaced);
      } else {
        if (widget.session.agent == 'agy' && (model != null || effort != null)) {
          recordAgyModelSwitch(
            widget.space,
            oldSessionId: widget.session.id,
            requestedModel: model,
            requestedEffort: effort,
          );
        }
        if (mounted) {
          final targetLabel = agyModelSwitchTargetLabel(model: model, effort: effort);
          flash(targetLabel != null ? '当前回合结束后切换到 $targetLabel' : '当前回合结束后将重新连接并切换模型');
        }
      }
    } catch (error) {
      if (mounted) _notice(error is ApiError ? error.message : '$error');
    } finally {
      if (mounted && _reconnectingModel != null) {
        setState(() => _reconnectingModel = null);
      } else {
        _reconnectingModel = null;
      }
    }
  }

  /// 調整單一會話的上下文上限（`value == null` 恢復自動）：樂觀更新畫面，再寫回執行內核或本機偏好。
  Future<void> _setContextWindow(int? value) async {
    if (_updatingContextWindow) return;
    final previous = _contextWindowOverride;
    if (widget.space.capabilities['sessionContextWindow'] != true) {
      widget.prefs?.setSessionContextWindow(widget.session.id, value);
      setState(() => _contextWindowOverride = (set: true, value: value, pendingReconnect: false));
      flash(value == null ? '已恢复自动识别上下文上限（仅影响本机统计）' : '已设为 ${formatContextWindow(value)}（当前执行内核暂不支持持久化，仅影响本机统计）');
      return;
    }
    if (!_online) {
      _notice('当前未连接，暂无法更改上下文上限');
      return;
    }
    if (_running && !_stream.mine) {
      _notice('输入在另一台设备上，请先在设备列表中选择「切换到这台输入」后再更改上下文上限');
      return;
    }
    setState(() {
      _contextWindowOverride = (set: true, value: value, pendingReconnect: false);
      _updatingContextWindow = true;
    });
    try {
      final result = await widget.space.api.putWithin<Map<String, dynamic>>(
        '/sessions/${Uri.encodeComponent(widget.session.id)}/context-window',
        {'contextWindow': value, 'applyCli': true, 'page': _stream.page, 'ownerKey': ?_stream.ownerKey},
        reconnectWait,
      );
      if (!mounted) return;
      final next = result['session'];
      if (result['reconnected'] == true && next is Map) {
        _contextWindowOverride = null;
        widget.onReplaced?.call(Session.fromJson(next.cast<String, dynamic>()));
      } else if (result['pendingReconnect'] == true) {
        _contextWindowOverride = (set: true, value: value, pendingReconnect: true);
        flash('当前回合结束后将重新连接以应用上下文上限');
      } else {
        if (next is Map) {
          final updated = Session.fromJson(next.cast<String, dynamic>());
          _contextWindowOverride = (set: true, value: updated.contextWindow, pendingReconnect: false);
        }
        flash(value == null ? '已恢复自动识别上下文上限' : '当前会话上下文上限已设为 ${formatContextWindow(value)}');
      }
    } catch (error) {
      if (mounted) {
        setState(() => _contextWindowOverride = previous);
        if (error is ApiError && error.code == 'input_control_required') {
          _notice('输入在另一台设备上，请先在设备列表中选择「切换到这台输入」后再更改上下文上限');
        } else {
          _notice(error is ApiError ? error.message : '$error');
        }
      }
    } finally {
      if (mounted) setState(() => _updatingContextWindow = false);
    }
  }

  /// 長按終端的選單裡的「复制输出」：打開那一頁（若尚未拉取完整回放則先升至 L2 補齊再打開）。
  void _copySheet() {
    void open() {
      if (mounted) showCopySheet(context, terminal.text(), onLink: (url) => openUrl(context, url));
    }

    if (_stream.partial || _stream.hasOlder) {
      _loadFullTerminal(open);
    } else {
      open();
    }
  }

  void _presence() {
    _stream.presence(widget.visible);
  }

  /// 看到了 CLI 這一次的狀態：告訴後端（各裝置共用「有新回复」）。
  void _markSeen() {
    final session = widget.session;
    final since = session.cli?.since;
    if (!widget.visible || since == null || (session.seenAt ?? 0) >= since) return;
    widget.space.api.post<Object?>('/sessions/${Uri.encodeComponent(session.id)}/seen').catchError((Object _) => null);
  }

  void _notePending() {
    final next = reconcileAttention(widget.session, _pending, _answered);
    _pending = next.pending;
    _answered = next.after;
  }

  /// 有了輸入：提醒算處理過了。
  void _settle() {
    final pending = _pending;
    if (pending == null) return;
    _answered = pending.at;
    setState(() => _pending = null);
  }

  void _notice(String message) {
    if (!mounted) return;
    setState(() => _stream.notice = message);
  }

  /// 做完了的回報（「已切换：…」「已选择：…」「已开启快速模式」）：跟網頁端一樣寫在輸入卡上方的提示（右邊「×」），4 秒後
  /// 自己收起；這期間換成別的提示（例如錯誤）就不收（web/src/useSession.ts 的 flash、FLASH_MS）。以前是畫面上方的提醒小卡。
  /// 不加底線：元件測試照 `(state as dynamic).flash(…)` 叫（跟 `terminal` 一樣）。
  Timer? _flashTimer;
  void flash(String text) {
    if (!mounted) return;
    _flashTimer?.cancel();
    _notice(text);
    _flashTimer = Timer(flashDuration, () {
      if (mounted && _stream.notice == text) _notice('');
    });
  }

  /// 恢復時帶回去的設定：這段對話最後的模型、審批模式與思考強度（在會話裡改過的，恢復後不會變回開始時的）。剛在選項列
  /// 改的最新，其次是 CLI 的 statusLine，再來是對話紀錄（網頁端 SessionView 的 lastSettings）。
  LastSettings _lastSettings() {
    final feed = _feed;
    return cliOf(widget.session.agent)?.session?.lastSettings(
          override: _settings.overrides,
          line: feed?.statusLine,
          status: feed != null && feed.loaded ? feed.timeline.status : null,
        ) ??
        const LastSettings();
  }

  /// 輸入卡「+」的「派给新会话…」（網頁端 App.tsx 的 onDispatch）：帶著草稿打開，派出去了且草稿未改動時才清掉。
  void _openDispatch() {
    final snapshot = _draft.text;
    unawaited(
      showDispatchSheet(
        context,
        space: widget.space,
        session: widget.session,
        draft: snapshot,
        last: _lastSettings,
        onDispatched: (_) {
          if (mounted && _draft.text == snapshot) _draft.clear();
        },
        onUnqueued: _keepDraft,
      ),
    );
  }

  /// 派出去、分出去的那句話排不進新會話的佇列：存成它的草稿（打開時在輸入卡裡，網頁端的 saveDraft）。
  void _keepDraft(String session, String text) => widget.prefs?.drafts.change(session, text);

  /// 選字的「顺便问」（網頁端 App.tsx 的 onAside）：帶著這個會話最後的設定打開。
  void _openAside(String text, bool code) => unawaited(
    showAsideSheet(
      context,
      space: widget.space,
      session: widget.session,
      quote: text,
      code: code,
      last: _lastSettings,
      onUnqueued: _keepDraft,
    ),
  );

  // ── 別處要這個會話做的事（state/session_requests.dart）：在眼前時才做。 ──

  /// 搜尋結果往前讀了幾次（最多 40 次，網頁端 SessionView 的 jumpTries）。
  var _jumpTries = 0;

  void _requested() {
    if (!mounted || !widget.visible) return;
    // 「看改动」「看意见」：直接看這個會話的改動（對比分支，還沒提交時是未提交的改动，網頁端的 openPanel）；點推送「这一轮完成了」
    // 打開的：直接看最後一輪的交付卡。
    switch (SessionRequests.instance.takePanel(widget.session.id)) {
      case PanelRequest.changes:
        _showInspector((view) => view.patch(tab: InspectorTab.changes, scope: ChangeScope.branch, diff: null));
      case PanelRequest.result:
        _showInspector((view) => view.patch(tab: InspectorTab.result, result: null));
      case PanelRequest.terminal:
        _showTerminal();
      case PanelRequest.teamLeaderLeave:
        _openTeamLeaderSheet(isReturn: false);
      case PanelRequest.teamLeaderReturn:
        _openTeamLeaderSheet(isReturn: true);
      case PanelRequest.teamDashboard:
        _openTeamDashboard();
      case null:
        break;
    }
    _tryJump();
    _tryMemoryGuardJump();
  }

  /// 從側欄右鍵等處跳進統籌會話後，打開團隊分頁並由本頁的 [TeamLead.ops]（帶輸入權憑證）開啟統籌休假／銷假表單。
  void _openTeamLeaderSheet({required bool isReturn}) {
    final team = _team;
    if (team == null) return;
    final summary =
        team.controller.summary ?? widget.space.teams.where((item) => item.id == team.setup.teamId).firstOrNull;
    if (summary == null) return;
    _openTeam(TeamInspectorTab.members);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.visible || _team != team) return;
      final latest = team.controller.summary ?? summary;
      unawaited(isReturn ? team.ops.openLeaderReturnSheet(latest) : team.ops.openLeaderLeaveSheet(latest));
    });
  }

  /// 從側欄團隊列右鍵點「查看面板」切進統籌會話後，回到對話區並切換至「面板」分頁的概覽。
  void _openTeamDashboard() {
    final team = _team;
    if (team == null || !team.canDashboard) return;
    if (_view != StageView.chat) setState(() => _view = StageView.chat);
    team.openTeamWork();
  }

  /// 點選其他會話記憶體保護頁內提示後：切到對話視圖、確認卡片已載入後捲動至該事故卡片並閃一下。
  void _tryMemoryGuardJump() {
    final requests = SessionRequests.instance;
    final incidentId = requests.memoryGuardOf(widget.session.id);
    if (incidentId == null || !mounted || !widget.visible) return;
    final feed = _feed;
    if (feed == null) {
      requests.clearMemoryGuard(widget.session.id);
      return;
    }
    if (_view != StageView.chat) setState(() => _view = StageView.chat);
    if (!feed.loaded) return;
    final hasIncident = widget.space.memoryGuardIncidents.value.any(
      (item) => item.incidentId == incidentId && item.sessionId == widget.session.id,
    );
    if (!hasIncident) {
      if (_memoryGuardLoaded || _memoryGuardStopped) {
        requests.clearMemoryGuard(widget.session.id);
      } else {
        unawaited(_loadMemoryGuardIncidents());
      }
      return;
    }
    requests.clearMemoryGuard(widget.session.id);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _revealAt('insert:memory-guard:$incidentId');
    });
  }

  /// 搜尋結果跳到這裡的某一處（網頁端 SessionView 的 jump）：切到對話視圖、往前讀到那裡（最多讀 40 次），捲過去並閃一下。
  void _tryJump() {
    final requests = SessionRequests.instance;
    final target = requests.jumpOf(widget.session.id);
    if (target == null || !mounted || !widget.visible) return;
    final feed = _feed;
    // 沒有對話視圖（終端）：跳不過去。
    if (feed == null) return requests.clearJump(widget.session.id);
    if (_view != StageView.chat) setState(() => _view = StageView.chat);
    if (!feed.loaded) return;
    final found = searchJumpKey(feed.timeline.items, target);
    if (found == 'older' && feed.more && _jumpTries < 40) {
      if (!feed.older) {
        _jumpTries += 1;
        unawaited(feed.loadOlder());
      }
      return;
    }
    _jumpTries = 0;
    requests.clearJump(widget.session.id);
    if (found != null && found != 'older') _revealAt(found);
  }

  /// 跳到對話裡的一項（搜尋結果、右側欄「详情」「交付」）：看的是終端時先切回對話；團隊模式下那一項在另一個分頁、收在執行
  /// 紀錄裡或被篩選藏起時先切過去、展開它，等那一頁的對話畫好再跳（換分頁或換分組時對話整份換掉，舊的那份收不到）。
  void _revealAt(String item, {String step = ''}) {
    if (_view != StageView.chat) setState(() => _view = StageView.chat);
    void go([String? aimed]) => _stepTarget.value = (item: aimed ?? item, step: step, serial: ++_stepSerial);
    final team = _team;
    final feed = _feed;
    final tab = team == null || feed == null ? null : team.rounds(feed.timeline.items).tabOf(item);
    if (team == null || tab == null) return go();
    final aim = team.prepareReveal(item, tab: tab);
    if (!aim.wait) return go();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) go(aim.key);
    });
  }

  /// 輸入卡上方的「派出去的任务／顺便问／子代理」（網頁端 SessionView 的 DispatchDock）。
  Widget _dispatchDock({LayerLink? pet, bool? defaultTasksOpen, bool? defaultSubagentsOpen}) => DispatchDock(
    space: widget.space,
    origin: widget.session.id,
    prefs: widget.prefs,
    feed: _feed,
    subagentTracker: _dockSubagents,
    visible: widget.visible,
    pet: pet,
    defaultTasksOpen: defaultTasksOpen,
    defaultSubagentsOpen: defaultSubagentsOpen,
    onOpen: (id) => widget.onSelect?.call(id),
    // 「看改动」「看意见」：切到那個會話，直接看它的「改动」（網頁端 App 的 onTask.changes）。
    onChanges: (id) {
      SessionRequests.instance.requestPanel(id, PanelRequest.changes);
      if (id != widget.session.id) widget.onSelect?.call(id);
    },
    onReview: (id) {
      final task = widget.space.sessions.where((item) => item.id == id).firstOrNull;
      if (task != null) unawaited(showReviewSheet(context, space: widget.space, session: task));
    },
    onMerge: (id) => widget.onMissing('worktree:merge:$id'),
    onOpenSubagent: _feed == null
        ? null
        : (agent) => openSubagent(
            context,
            space: widget.space,
            session: widget.session.id,
            agent: agent,
            list: _feed!,
            onMissing: widget.onMissing,
          ),
  );

  /// 收尾列的「从这里分叉」（最新一則回覆，網頁端 SessionView 的 fork）：從這段對話現在的樣子另開一個會話（原本的不動），
  /// 帶著最後的設定，開好了換過去。CLI 只能從目前為止整段分叉，正在回覆、等你批准時分出去的會是半截，先等這一輪做完。
  Future<void> _fork() async {
    final session = widget.session;
    final plan = forkPlan(session, _lastSettings());
    if (plan == null) return;
    if (_lastWorking || _lastAsking) {
      _notice('正在回复，这一轮做完再分叉');
      return;
    }
    _notice('');
    try {
      final created = await widget.space.createSession(
        projectId: session.projectId,
        agent: session.agent,
        args: plan,
        extra: {'forkOf': session.id},
      );
      unawaited(
        widget.space.api
            .patch<Object?>('/sessions/${Uri.encodeComponent(created.id)}', {'name': forkName(session)})
            .catchError((Object _) => null),
      );
      widget.onLaunched?.call(created);
    } catch (error) {
      if (mounted) _notice(error is ApiError ? error.message : '$error');
    }
  }

  /// 回到某一輪之前（CLI 的訊息清單，Claude Code 的 /rewind；見適配器的 `rewind`）：記住是哪一則提問、當時最後一項是
  /// 什麼（恢復對話後拿來藏起被丟掉的那段）、從哪一列的「⋯」彈出，再讓 CLI 的選單控制器在清單裡找那一輪。
  ({String key, String text, String last, String turn})? _rewinding;

  /// 回到某一輪之前（[prompt] 是那一輪提問的 key，[turn] 是那一輪的收尾列；網頁端 SessionView 的 rewindTo）。
  void _rewindTo(String prompt, String turn) {
    final session = widget.session;
    if (!_running) {
      _notice('会话已结束，恢复会话后才能回退');
      return;
    }
    final cli = cliOf(session.agent);
    final spec = cli?.rewind;
    if (spec == null) return;
    if (_lastWorking || _lastAsking) {
      _notice('${cli?.short ?? agentName(session.agent)} 正在工作，等这一轮结束再回退');
      return;
    }
    if (_settings.cliMenu.state != null) return;
    final items = _feed?.timeline.items ?? const <Item>[];
    final at = items.indexWhere((item) => item.key == prompt);
    final item = at >= 0 ? items[at] : null;
    if (item is! UserItem) return;
    bool same(Item other) => other is UserItem && samePrompt(other.text, item.text);
    setState(() => _rewinding = (key: prompt, text: item.text, last: items.last.key, turn: turn));
    _engage();
    unawaited(
      _settings.cliMenu.rewind(
        (prompt: item.text, later: items.skip(at + 1).where(same).length, earlier: items.take(at).where(same).length),
        (command: spec.command, cursor: spec.cursor),
      ),
    );
  }

  /// 別台沒有在輸入、這台還沒拿到輸入權時接手（網頁端 SessionView 的 engage）：在背景替你按 CLI 的鍵之前先拿到。
  void _engage() {
    if (_running && _online && !_stream.mine && !_stream.occupied) _stream.acquire();
  }

  /// 回到某一輪之前（恢復了對話）先藏起來的那一段，照會話記著（換會話再回來、這個畫面重建時還在）：CLI 要等下一則提問才會
  /// 在紀錄裡接出新的分支，紀錄裡不再有那一段的開頭就不用再藏（網頁端存在 sessionStorage）。
  static final _rewound = <String, ({String from, String to})>{};

  ({String from, String to})? _rewoundRange() {
    final range = _rewound[widget.session.id];
    final feed = _feed;
    if (range == null || feed == null || !feed.loaded) return range;
    if (feed.timeline.items.any((item) => item.key == range.from)) return range;
    _rewound.remove(widget.session.id);
    return null;
  }

  /// 選好了回到某一輪之前的動作（哪一種結果照適配器的 `rewind.outcome`；網頁端 SessionView 的 finishRewind）：恢復對話時
  /// 先藏起被丟掉的那段；CLI 把原本的提問放回它自己的輸入框時，搬到這裡的輸入框、清空 CLI 那邊（輸入框有字時連按兩下 Esc
  /// 會清空），之後送出才不會接在後面。上方寫一句做了什麼。
  Future<void> _finishRewind(List<MenuStep> path) async {
    final target = _rewinding;
    if (mounted) setState(() => _rewinding = null);
    final session = widget.session;
    final cli = cliOf(session.agent);
    final spec = cli?.rewind;
    final picked = path.isEmpty ? '' : path.last.label;
    final outcome = spec?.outcome(picked);
    if (target == null || spec == null || path.length < 2 || outcome == RewindOutcome.cancel) return;
    final conversation = outcome == RewindOutcome.conversation || outcome == RewindOutcome.both;
    if (conversation) setState(() => _rewound[session.id] = (from: target.key, to: target.last));
    var restored = false;
    if (conversation || outcome == RewindOutcome.summarizeFrom) {
      String? input() => cli?.inputText(terminal.screen());
      final typed = await poll(() {
        final text = input();
        return text != null && text.isNotEmpty ? text : null;
      }, const Duration(milliseconds: 1500));
      if (!mounted) return;
      if (typed != null) {
        await _stream.send(utf8.encode('\x1b'));
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await _stream.send(utf8.encode('\x1b'));
        await poll(() => input() == '' ? true : null, const Duration(seconds: 1));
        // 萬一輸入框其實已經是空的，兩下 Esc 會打開回退清單：關掉它。
        if (spec.cursor(terminal.screen()) != null) await _stream.send(utf8.encode('\x1b'));
      }
      if (!mounted) return;
      if (_draft.text.trim().isEmpty) {
        // 直接鍵入時先換回輸入卡，才看得到（網頁端的 composerShown）。
        if (_direct) setState(() => _direct = false);
        _draft.value = TextEditingValue(
          text: target.text,
          selection: TextSelection.collapsed(offset: target.text.length),
        );
        restored = true;
      }
    }
    if (!mounted) return;
    final back = restored ? '，原来的提问放回了输入框' : '';
    _notice(switch (outcome) {
      RewindOutcome.code => '代码已恢复到这一轮之前',
      RewindOutcome.conversation ||
      RewindOutcome.both => '已回到这一轮之前（${outcome == RewindOutcome.conversation ? '对话' : '代码和对话'}）$back',
      RewindOutcome.summarizeFrom => '已把这一轮开始的对话总结成摘要$back',
      RewindOutcome.summarizeTo => '已把这一轮之前的对话总结成摘要',
      _ => '已执行：${menuLabel(picked, cli?.session?.menuText)}',
    });
  }

  /// 收尾列的「⋯」：回到這一輪之前時，CLI 的動作選單從正在回退的那一輪的「⋯」旁彈出（網頁端 SessionView 的
  /// rewindAnchor）。
  Widget _rewindMenu(String turn, Widget button) {
    final state = _settings.cliMenu.state;
    if (_rewinding?.turn != turn || !rewindShown(state)) return button;
    return RewindMenu(
      state: state,
      agent: widget.session.agent,
      onChoose: (item) => unawaited(_settings.cliMenu.choose(item, false)),
      onCancel: () {
        setState(() => _rewinding = null);
        unawaited(_settings.cliMenu.cancel());
      },
      // 在终端里操作：交回終端（清單或動作選單留著），切到終端畫面自己選。
      onTerminal: () {
        setState(() => _rewinding = null);
        _settings.cliMenu.release();
        _openTerminalMenu();
      },
      child: button,
    );
  }

  /// 新建或喚醒會話首輪尚未落入逐字稿前鎖定的首條訊息（跨越後端出佇列至 CLI 寫入紀錄之間的短暫空窗，避免閃回空狀態）。
  String? _latchedInitialPrompt;

  /// 會話結束的卡片上的「恢复这段对话」「继续最近的对话」（網頁端 SessionView 的 restore）：照 CLI 的恢復參數開新的
  /// 執行、取代這一個，開好了換過去。沒開成的原因寫在卡片上方。這個畫面開著時，會話欄選單的「恢复」也走這裡。
  Future<void> _restore() async {
    final session = widget.session;
    if (widget.space.isProjectUnavailable(session.projectId)) return;
    setState(() => _launching = true);
    _notice('');
    try {
      final created = await widget.space.createSession(
        projectId: session.projectId,
        agent: session.agent,
        args: recovery(session, _lastSettings()).args,
        replaces: session.id,
      );
      widget.onLaunched?.call(created);
    } catch (error) {
      if (mounted) _notice(error is ApiError ? error.message : '$error');
    } finally {
      if (mounted) setState(() => _launching = false);
    }
  }

  /// 休眠或置頂的已結束會話在輸入框直接送出訊息時：自動帶 `initialPrompt` 恢復會話（舊後端自動回落 `/queue`）並無縫切換至新會話。
  Future<bool> _wakeAndSend(String text, bool enter) async {
    final session = widget.session;
    final prompt = text.trim();
    if (prompt.isEmpty || _launching || widget.space.isProjectUnavailable(session.projectId)) return false;
    setState(() => _launching = true);
    _notice('');
    try {
      var created = await widget.space.createSession(
        projectId: session.projectId,
        agent: session.agent,
        args: recovery(session, _lastSettings()).args,
        replaces: session.id,
        initialPrompt: prompt,
      );
      if (created.queue.isEmpty) {
        try {
          await widget.space.api.post<Object?>('/sessions/${Uri.encodeComponent(created.id)}/queue', {'text': prompt});
          final at = clock.now().millisecondsSinceEpoch;
          created = Session.fromJson({
            ...created.raw,
            'id': created.id,
            'projectId': created.projectId,
            'title': created.title,
            'agent': created.agent,
            'createdAt': created.createdAt,
            'status': created.status,
            'queue': [
              {'id': 'wake-0', 'text': prompt, 'at': at, 'state': 'pending', 'source': 'user'},
            ],
          });
          final index = widget.space.sessions.indexWhere((item) => item.id == created.id);
          if (index != -1) {
            widget.space.sessions = [
              ...widget.space.sessions.sublist(0, index),
              created,
              ...widget.space.sessions.sublist(index + 1),
            ];
          }
        } catch (_) {
          widget.prefs?.drafts.change(created.id, prompt);
        }
      }
      _rememberSent(prompt);
      widget.onLaunched?.call(created);
      return true;
    } catch (error) {
      if (mounted) _notice(error is ApiError ? error.message : '$error');
      return false;
    } finally {
      if (mounted) setState(() => _launching = false);
    }
  }

  /// 這一次（這個設定、這個版本）的重新連接提示忽略過了。
  bool get _reconnectDismissed {
    final session = widget.session;
    final key = reconnectKey(session);
    if (key == null) return false;
    return _reconnectIgnored == key || reconnectDismissed(widget.prefs?.reconnectDismissed ?? const {}, session);
  }

  /// 忽略這一次的重新連接提示：記在這台的偏好裡（設定又改了、CLI 又更新了再提示）。
  void _dismissReconnect() {
    final session = widget.session;
    final prefs = widget.prefs;
    if (prefs != null) prefs.reconnectDismissed = dismissReconnect(prefs.reconnectDismissed, session);
    setState(() => _reconnectIgnored = reconnectKey(session));
  }

  /// 「复制终端输出」：整個終端的文字放進剪貼簿（若尚未拉取完整回放則先升至 L2 補齊再複製）。
  Future<void> _copyTerminal() async {
    if (_stream.partial || _stream.hasOlder) {
      _loadFullTerminal(() => unawaited(_copyTerminal()));
      return;
    }
    final text = terminal.text();
    // 這兩則提示為 App 直接複製終端輸出時使用，右邊加「×」。
    if (text.isEmpty) {
      showToast(context, '终端还没有输出', close: '关闭提示');
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) showToast(context, '已复制终端输出', close: '关闭提示');
  }

  /// 「强制重载终端」：清空本地終端緩衝與解析狀態，從頭重新拉取後端完整回放。
  void _reloadTerminal() {
    if (_stream.kicked) {
      showToast(context, '此页面已在另一台设备上断开，请先重新连接', close: '关闭提示');
      return;
    }
    _cancelFetch();
    _terminalTier = 2;
    if (terminal.maxLines < defaultTerminalLines) {
      terminal.setMaxLines(defaultTerminalLines);
    }
    _stream.loadAll(
      done: () {
        if (!mounted) return;
        WidgetsBinding.instance.addPostFrameCallback((_) => _termKey.currentState?.bottom());
        showToast(context, '已重载终端', close: '关闭提示');
      },
    );
  }

  /// 「结束会话…」確認之後：結束 CLI 程序（保留的輸出仍可查看）。失敗時丟出原因，寫在選單裡。
  Future<void> _terminate() async {
    try {
      await widget.space.api.post<Object?>('/sessions/${Uri.encodeComponent(widget.session.id)}/terminate');
    } on ApiError catch (error) {
      throw error.message;
    }
  }

  /// 讀執行機器上的自訂命令（有對話視圖的 CLI 才問）；讀不到時照樣用內建的。
  Future<void> _loadCommands() async {
    final agent = widget.session.agent;
    if (!hasTranscript(agent)) return;
    try {
      final json = await widget.space.api.get<Map<String, dynamic>>(
        '/projects/${Uri.encodeComponent(widget.session.projectId)}/commands?agent=${Uri.encodeQueryComponent(agent)}',
      );
      if (mounted) {
        setState(() {
          _commands = mergeCommands(agent, commandsFromJson(json));
          _commandsLoadedAt = DateTime.now();
        });
      }
    } catch (_) {}
  }

  /// git 狀態推來了：讀過專案的檔案清單、改動又變了，就重讀（網頁端 git.ts 的 useGitStatus 讓檔案清單失效；第一份
  /// 不算），舊的清單留到新的讀到。
  void _gitChanged() {
    final status = _git?.status;
    final seen = status == null ? null : jsonEncode(status);
    final before = _gitSeen;
    _gitSeen = seen;
    if (_wantFiles && before != null && seen != null && seen != before) {
      if (_filesLoading) {
        _filesAgain = true;
      } else {
        _loadFiles();
      }
    }
    _rebuild();
  }

  /// 輸入卡上打了 @：還沒有檔案清單就去讀（正在讀時不重複讀）。
  void _wantProjectFiles() {
    _wantFiles = true;
    if (_projectFiles == null && !_filesLoading) _loadFiles();
  }

  /// 讀專案的檔案清單（這個會話的工作目錄：在 worktree 裡工作的會話列那個 worktree）。讀不到時隔一秒再試一次（網頁端
  /// TanStack Query 的 retry: 1）；還是不行就留著「正在读取」，等改動變了再讀。
  Future<void> _loadFiles() async {
    if (_filesLoading) return;
    _filesLoading = true;
    final session = widget.session;
    final path =
        '/projects/${Uri.encodeComponent(session.projectId)}/files?session=${Uri.encodeQueryComponent(session.id)}';
    try {
      for (var attempt = 0; attempt < 2 && mounted; attempt++) {
        if (attempt > 0) {
          await Future<void>.delayed(const Duration(seconds: 1));
          if (!mounted) return;
        }
        try {
          final json = await widget.space.api.get<Map<String, dynamic>>(path);
          final files = json['files'];
          if (mounted) {
            setState(
              () => _projectFiles = [
                if (files is List)
                  for (final file in files)
                    if (file is String) file,
              ],
            );
          }
          return;
        } catch (_) {}
      }
    } finally {
      _filesLoading = false;
      if (_filesAgain && mounted) {
        _filesAgain = false;
        _loadFiles();
      }
    }
  }

  /// 這段時間改過的檔案（刪掉的不算）：輸入卡打 @ 還沒打字時先列它們。git 狀態沒變時是同一份清單。
  ({Object? git, List<String> files})? _changedCache;
  List<String> get _changedFiles {
    final git = _git?.status;
    final cache = _changedCache;
    if (cache != null && identical(cache.git, git)) return cache.files;
    final files = git == null
        ? const <String>[]
        : [
            for (final file in GitStatus.fromJson(git).files)
              if (file.kind != 'deleted') file.path,
          ];
    _changedCache = (git: git, files: files);
    return files;
  }

  /// 選字的「引用」：照引用格式接在草稿後面（有草稿時空一行），游標在最後，接著寫（網頁端 SessionView 的 quote）。
  void _quote(String text, bool code) {
    final next = withQuote(_draft.text, quoteBlock(text, code: code));
    _draft.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    _focus.requestFocus();
  }

  bool _memoryGuardLoaded = false;
  bool _memoryGuardLoading = false;
  bool _memoryGuardStopped = false;
  int _memoryGuardFailures = 0;
  DateTime? _memoryGuardRetryAfter;

  static const _memoryGuardMaxFailures = 3;
  static const _memoryGuardBackoff = [Duration(seconds: 5), Duration(seconds: 15)];

  ({bool removing, bool missing}) _projectAvailability = (removing: false, missing: false);
  late SessionSpaceSnapshot _spaceSnapshot;

  ({bool removing, bool missing}) _currentProjectAvailability() => (
    removing: widget.space.isProjectRemoving(widget.session.projectId),
    missing: widget.space.isProjectMissing(widget.session.projectId),
  );

  void _spaceInfoChanged() {
    final nextAvailability = _currentProjectAvailability();
    if (nextAvailability != _projectAvailability) {
      _projectAvailability = nextAvailability;
    }
    if (widget.space.link != _spaceLink) {
      _spaceLink = widget.space.link;
      _syncLinkGrace();
    }
    // 位於工作區背景分頁槽（明示 current: false）時子樹已由 _MountedTabSlot 凍結，切回前景時會由槽位重新建構並同步快照；
    // 背景期間僅維持共享池事件訂閱與輕量檢查，不在每次 20Hz 輸出通知上重算快照。
    if (widget.current == false) {
      _syncPoolWatch();
    } else {
      final nextSnapshot = SessionSpaceSnapshot.capture(widget.session, widget.space, widget.localSpace);
      if (nextSnapshot != _spaceSnapshot) {
        _spaceSnapshot = nextSnapshot;
        _syncPoolWatch();
        _rebuild();
      }
    }
    _syncMemberTyped();
    if (!_agyAutoCapReady && widget.space.capabilities['agentAutoMode'] == true) {
      _maybeCheckAgyAuto();
    }
    if (_memoryGuardLoaded || _memoryGuardLoading || _memoryGuardStopped) return;
    if (!(widget.space.info?.hasMemoryGuard ?? false)) return;
    final retryAfter = _memoryGuardRetryAfter;
    if (retryAfter != null && clock.now().isBefore(retryAfter)) return;
    unawaited(_loadMemoryGuardIncidents());
  }

  /// 讀取該會話既有的記憶體保護事故（僅在後端宣告支援 memoryGuard 時呼叫；只接受契約格式 `{"incidents": [...]}`）。
  /// 遇到 404 直接停止重試；500 或暫時錯誤依退避間隔與次數上限（最多 3 次）限制，避免重複觸發。
  Future<void> _loadMemoryGuardIncidents() async {
    if (_memoryGuardLoaded || _memoryGuardLoading || _memoryGuardStopped) return;
    if (!(widget.space.info?.hasMemoryGuard ?? false)) return;
    _memoryGuardLoading = true;
    try {
      final body = await widget.space.api.get<Map<String, dynamic>>(
        '/sessions/${Uri.encodeComponent(widget.session.id)}/memory-guard',
      );
      if (!mounted) return;
      _memoryGuardLoaded = true;
      _memoryGuardFailures = 0;
      _memoryGuardRetryAfter = null;
      final list = body['incidents'];
      if (list is! List || list.isEmpty) return;
      widget.space.mergeMemoryGuardIncidents([
        for (final item in list)
          if (item is Map)
            if (MemoryGuardIncident.tryFromJson(item.cast<String, dynamic>()) case final parsed?)
              parsed.withSession(widget.session.id),
      ]);
    } catch (error) {
      // 404 代表後端尚未提供此端點，立即停止重試；其餘錯誤採退避與次數上限，不因工作區通知持續重發。
      if (error is ApiError && error.status == 404) {
        _memoryGuardStopped = true;
      } else {
        _memoryGuardFailures++;
        if (_memoryGuardFailures >= _memoryGuardMaxFailures) {
          _memoryGuardStopped = true;
        } else {
          final delay = _memoryGuardBackoff[(_memoryGuardFailures - 1).clamp(0, _memoryGuardBackoff.length - 1)];
          _memoryGuardRetryAfter = clock.now().add(delay);
        }
      }
    } finally {
      _memoryGuardLoading = false;
    }
  }

  /// 記憶體保護卡片的「将说明加入草稿」：只在持有輸入權時追加至草稿，不自動送出。
  void _addMemoryGuardDraft(String text) {
    if (!_canInput) {
      _notice(_online ? '请先切换到这台获取输入权后再加入草稿' : '当前未连接，暂无法加入草稿');
      return;
    }
    final next = withQuote(_draft.text, text);
    _draft.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    _focus.requestFocus();
    _notice('已将说明加入草稿');
  }

  /// 本會話的記憶體保護系統卡片（同事故維持穩定 key，不重複插入；零事件時亦於空狀態引導下方呈現）。
  List<ChatInsert> _memoryGuardInserts({required bool running, required bool canInput}) {
    final list = widget.space.memoryGuardIncidents.value;
    if (list.isEmpty) return const [];
    final id = widget.session.id;
    return [
      for (final incident in list)
        if (incident.sessionId == id)
          ChatInsert(
            key: 'memory-guard:${incident.incidentId}',
            at: incident.at,
            showWhenEmpty: true,
            builder: (_) => MemoryGuardCard(
              incident: incident,
              running: running,
              canInput: canInput,
              online: _online,
              onAddToDraft: _addMemoryGuardDraft,
            ),
          ),
    ];
  }

  /// 把字放進輸入框游標的位置（前後補空白，不跟旁邊的字黏在一起）。
  void _insert(String text) {
    final value = _draft.value;
    final selection = value.selection.isValid ? value.selection : TextSelection.collapsed(offset: value.text.length);
    final before = value.text.substring(0, selection.start);
    final after = value.text.substring(selection.end);
    final lead = before.isEmpty || before.endsWith(' ') || before.endsWith('\n') ? '' : ' ';
    final tail = after.startsWith(' ') ? '' : ' ';
    final inserted = '$lead$text$tail';
    _draft.value = TextEditingValue(
      text: '$before$inserted$after',
      selection: TextSelection.collapsed(offset: before.length + inserted.length),
    );
  }

  /// 選了一個斜杠命令（「+」的命令清單、常用命令、輸入框的建議）：CLI 的選擇選單從對應的膠囊彈出；會打開 CLI
  /// 畫面、只印出結果的直接送出；其餘放進輸入框補參數（網頁端 SessionView 的 pickCommand）。
  void _pickCommand(SlashCommand item) {
    final agent = widget.session.agent;
    final canInput = _stream.mine && _online && _running;
    switch (pickCommand(item, canInput: canInput, menu: isMenuCommand(agent, item.command, panel: true))) {
      case CommandPick.menu:
        _settings.openMenu(item.command);
      case CommandPick.run:
        unawaited(_runCommand(item.command));
      case CommandPick.insert:
        _insert(insertedCommand(item).trimRight());
        _focus.requestFocus();
    }
  }

  /// 「+」清單裡直接執行的命令：送進 CLI；團隊模式送的是統籌的 CLI，送出後回到「对话」看它的回應。
  Future<void> _runCommand(String command) async {
    final sent = await _send(command, true);
    if (sent && mounted) _team?.asked();
  }

  /// 「+」的上傳：選好的檔案存進專案的 .tap-code/uploads/，參照放進輸入框（Claude Code 用 @路徑直接帶進對話）。
  Future<void> _upload(bool images) async {
    final List<PlatformFile> picked;
    try {
      picked = await pickUploads(images: images);
    } catch (error) {
      _notice('无法打开文件选择：$error');
      return;
    }
    if (picked.isEmpty || !mounted) return;
    await _enqueueUploads([
      for (final file in picked)
        (name: file.name, type: _mimeOf(file.name), isDirectory: false, read: file.readAsBytes),
    ]);
  }

  /// 在輸入框貼上的截圖或檔案：跟「+」的上傳一樣；上傳進行中再貼進來的排入佇列依序上傳。
  /// 超過上傳上限的（原生沒讀內容）回報「文件太大」；資料夾回報「不支持上传文件夹」。
  void _pasteFiles(List<PastedFile> files) {
    if (files.isEmpty) return;
    unawaited(_enqueueUploads([for (final file in files) dropUploadOfPasted(file)]));
  }

  /// 拖進會話畫面的檔案（網頁端 SessionView 的 onDrop 交給 `composerShown()?.attach`）：直接鍵入時先換回輸入卡，才看得到；
  /// 上傳進行中再拖進來的排入佇列依序上傳。
  void _dropFiles(List<DropUpload> files) {
    if (_direct) {
      setState(() {
        _direct = false;
        if (!UiScale.touchOf(context)) _composing = true;
      });
      _termFocus.unfocus();
    }
    if (files.isEmpty) return;
    unawaited(_enqueueUploads(files, focus: !UiScale.touchOf(context)));
  }

  Future<void> _enqueueUploads(List<DropUpload> files, {bool focus = true}) async {
    if (files.isEmpty) return;
    _uploadQueue.add((files: files, focus: focus));
    if (_uploading) return;
    setState(() => _uploading = true);
    try {
      while (_uploadQueue.isNotEmpty && mounted) {
        final batch = _uploadQueue.removeAt(0);
        await _uploadBatch(batch.files, focus: batch.focus);
      }
    } finally {
      _uploadQueue.clear();
      if (mounted) setState(() => _uploading = false);
    }
  }

  /// 一個一個上傳（存進專案的 .tap-code/uploads/），引用接在草稿後面；失敗的寫「檔名：原因」，資料夾以 4 秒自動收起的提示顯示。
  /// [focus]：放好之後焦點放進輸入卡（拖進來的在觸控裝置上不放：網頁端放好不動焦點，iPhone 上不跳出鍵盤）。
  Future<void> _uploadBatch(List<DropUpload> files, {bool focus = true}) async {
    final hasFolders = files.any((file) => file.isDirectory);
    final regular = [
      for (final file in files)
        if (!file.isDirectory) file,
    ];
    if (regular.isEmpty) {
      if (hasFolders) flash(folderUploadNotice(hasRegularFiles: false));
      return;
    }
    _flashTimer?.cancel();
    _notice('');
    String? lastError;
    final refs = <String>[];
    final adapter = cliOf(widget.session.agent);
    for (final file in regular) {
      try {
        final bytes = await file.read();
        final team = _team;
        if (team != null) {
          // 團隊模式：上傳到統籌的會話（專案根目錄），引用照收件人寫（工作樹成員用絕對路徑）。
          final saved = await widget.space.api.uploadPaths(widget.session.id, file.name, bytes, type: file.type);
          if (saved.path.isNotEmpty) {
            noteUploadPath(saved.path);
            _keepUpload(saved.path, bytes);
          }
          _keepUpload(saved.relative, bytes);
          refs.add(team.uploadRef((relative: saved.relative, absolute: saved.path)));
          continue;
        }
        final path = await widget.space.api.upload(widget.session.id, file.name, bytes, type: file.type);
        _keepUpload(path, bytes);
        refs.add(adapter?.fileRef(path) ?? path);
      } on ApiError catch (error) {
        lastError = '${file.name.isEmpty ? '文件' : file.name}：${error.message}';
        _notice(lastError);
      } catch (error) {
        lastError = '${file.name.isEmpty ? '文件' : file.name}：$error';
        _notice(lastError);
      }
    }
    if (!mounted) return;
    if (hasFolders) {
      flash(folderUploadNotice(hasRegularFiles: true, lastError: lastError));
    }
    if (refs.isNotEmpty) {
      // 接在草稿後面（上傳期間可能還在打字，以當下的草稿為準；網頁端 Composer 的 upload）。
      final current = _draft.text;
      final glue = current.isNotEmpty && !RegExp(r'\s$').hasMatch(current) ? ' ' : '';
      final next = '$current$glue${refs.join(' ')} ';
      _draft.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
      if (focus) _focus.requestFocus();
    }
  }

  static const _maxUploadCount = 8;
  static const _maxUploadBytes = 16 * 1024 * 1024;

  int get _uploadedBytes => _uploaded.values.fold<int>(0, (sum, data) => sum + data.length);

  /// 記下剛上傳的內容（同時限制最多 8 筆與總計 16 MiB，舊的先丟：照片一張就幾 MB）。
  void _keepUpload(String path, Uint8List bytes) {
    _uploaded.remove(path);
    if (bytes.length > _maxUploadBytes) return;
    _uploaded[path] = bytes;
    while (_uploaded.length > _maxUploadCount || (_uploaded.length > 1 && _uploadedBytes > _maxUploadBytes)) {
      _uploaded.remove(_uploaded.keys.first);
    }
    if (_uploadedBytes > _maxUploadBytes) {
      _uploaded.clear();
    }
  }

  /// 釋放已不在目前未送出草稿膠囊中的上傳暫存內容。
  void _pruneUploadedForDraft() {
    if (_uploaded.isEmpty) return;
    final pendingPaths = {
      for (final pill in pillsOf(_draft.text)) pill.path,
      if (_pendingSend case final sending?)
        for (final pill in pillsOf(sending)) pill.path,
    };
    _uploaded.removeWhere((path, _) => !pendingPaths.contains(path));
  }

  /// 上傳過的檔案的內容：這次上傳的直接用，其他的（重新打開後還在草稿裡的）向伺服器換一個預覽網址再讀（網頁端
  /// SessionView 的 previewUpload）。
  Future<Uint8List> _uploadBytes(String path) async {
    final kept = _uploaded[path];
    if (kept != null) return kept;
    final link = await widget.space.api.post<Map<String, dynamic>>(
      '/sessions/${Uri.encodeComponent(widget.session.id)}/preview',
      {'path': path},
    );
    final url = link['url'] as String;
    // 後端給的是 /api/v1/preview/…（同源的網址），bytes 自己接 /api/v1。
    return widget.space.api.bytes(url.startsWith('/api/v1/') ? url.substring('/api/v1'.length) : url);
  }

  /// 點了輸入框裡的小膠囊：從它下方彈出選單，圖片可以標注；都可以移除（移除的是點的那一個）。
  void _pillMenu(Pill pill, Rect anchor) {
    final overlay = Overlay.of(context).context.findRenderObject();
    if (overlay is! RenderBox) return;
    final rect = MatrixUtils.transformRect(overlay.getTransformTo(null)..invert(), anchor);
    showContextMenu(
      context,
      x: rect.left,
      y: rect.bottom + 4,
      flipY: rect.top - 4,
      dropdown: true,
      // 觸控時鍵盤不收起，電腦上收起後接著打字（網頁端的 keepFocus）。
      keepFocus: true,
      items: [
        if (pill.image) MenuEntry(id: 'markup', label: '标注…', icon: TapIcon.penLine, run: () => _markup(pill)),
        MenuEntry(
          id: 'remove',
          label: pill.image ? '移除${pill.label}' : '移除文件',
          icon: TapIcon.x,
          run: () => _removePill(pill),
        ),
      ],
    );
  }

  /// 移除點的那一個引用（連同後面的一個空白）；點了之後草稿可能又改過：那一段還是這個引用才拿掉，否則照引用找第一個。
  void _removePill(Pill pill) {
    final current = _draft.text;
    final at = pill.to <= current.length && current.substring(pill.from, pill.to) == pill.ref
        ? pill.from
        : current.indexOf(pill.ref);
    if (at < 0) return;
    final next = withoutRange(current, at, at + pill.ref.length);
    _draft.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: at),
    );
  }

  /// 標注一張附的圖（image_markup.dart）：標好的圖上傳成新檔，換掉草稿裡原圖的引用。
  void _markup(Pill pill) {
    final adapter = cliOf(widget.session.agent);
    unawaited(
      showImageMarkup(
        context,
        load: () => _uploadBytes(pill.path),
        name: pill.name,
        onDone: (bytes, name, type) async {
          final path = await widget.space.api.upload(widget.session.id, name, bytes, type: type);
          _keepUpload(path, bytes);
          final next = replaceRef(_draft.text, pill.ref, adapter?.fileRef(path) ?? path);
          _draft.value = TextEditingValue(
            text: next,
            selection: TextSelection.collapsed(offset: next.length),
          );
        },
      ),
    );
  }

  /// 標注好的回饋放進輸入卡（網頁端 SessionView 的 putFeedback）：「标注这个画面…」由工作區截圖、標注後交過來，開發伺服器
  /// 預覽與 HTML 檔的標注由標注面板交過來（preview_feedback.dart）。截圖上傳成一個檔，引用寫進那段話；草稿是空的換成這段話，
  /// 有字時接在後面另起一行。會話結束了就沒有輸入卡、截圖傳不上去：照實丟出原因（寫在標注的畫面或面板上，標注與草稿留著）。
  /// 直接鍵入時換回輸入卡。電腦上放好就聚焦（標注那一頁收起之後）；觸控不聚焦，免得鍵盤蓋住對話（網頁端在 iPhone 上這時
  /// 聚焦也叫不出鍵盤：上傳完已經不在點擊裡）。放好了傳回 true。
  Future<bool> _putFeedback(ComposerFeedback feedback) async {
    if (!_running) throw const MarkupRefused('会话已经结束，没有输入框可以放');
    String? ref;
    final image = feedback.image;
    if (image != null) {
      final path = await widget.space.api.upload(widget.session.id, feedback.name, image, type: feedback.type);
      _keepUpload(path, image);
      ref = cliOf(widget.session.agent)?.fileRef(path) ?? path;
    }
    if (!mounted) return false;
    final touch = UiScale.touchOf(context);
    if (_direct) {
      setState(() {
        _direct = false;
        if (!touch) _composing = true;
      });
      _termFocus.unfocus();
    }
    final next = withFeedback(_draft.text, feedback.compose(ref));
    _draft.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    if (!touch) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
    return true;
  }

  static String? _mimeOf(String name) => switch (name.split('.').last.toLowerCase()) {
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'pdf' => 'application/pdf',
    'txt' || 'md' || 'log' => 'text/plain',
    'json' => 'application/json',
    _ => null,
  };

  /// 送成了、排進佇列了的訊息記進輸入卡的送出歷史（↑ 取回，網頁端 SessionView 的 send、enqueue）。
  void _rememberSent(String text) {
    final history = widget.space.composerHistory(_draftKey);
    history.value = remember(history.value, text);
  }

  /// [onOrigin]：執行內核帶回送出記錄 ID 時交給呼叫的一方（⚡ 插入當前回合自己建暫存氣泡）。
  Future<bool> _send(String text, bool enter, {bool trackPending = true, ValueChanged<String>? onOrigin}) async {
    _notice('');
    if (_handled) setState(() => _handled = false);
    final cliSession = cliOf(widget.session.agent)?.session;
    if (enter && (cliSession?.monitorMenu ?? false) && cliSession!.readMenu(terminal.lines()) != null) {
      _notice('原生菜单正在等待选择，请先完成或取消当前操作');
      return false;
    }
    // 直接打完整命令與從建議選擇都走同一條路；選單控制器自己送到 PTY，不會再經這裡。
    if (enter &&
        isMenuCommand(widget.session.agent, text, panel: _view == StageView.chat || UiScale.touchOf(context))) {
      _rememberSent(text);
      _settings.openMenu(text.trim());
      return true;
    }
    final trimmed = text.trim();
    final shouldTrack =
        enter && trackPending && trimmed.isNotEmpty && !trimmed.startsWith('/') && hasTranscript(widget.session.agent);
    // _send 直接寫進終端（不進執行內核佇列），立即標記為「已发送」。
    final pendingId = shouldTrack ? _steers.addSent(text, _feed?.timeline.items ?? const []) : null;
    final wasMine = _stream.mine;
    _submittingStream = true;
    try {
      String? origin;
      try {
        origin = await _stream.submit(text, enter: enter);
      } on InputError catch (firstError) {
        // 後端明確回覆 not_controller（尚未寫入任何位元組至 PTY），而本機原本認為握有輸入權：先重連取回輸入權並自動重送一次。
        if (wasMine && firstError.isNotController) {
          final reclaimed = await _stream.reclaimAfterDenial();
          if (!reclaimed || !mounted) rethrow;
          origin = await _stream.submit(text, enter: enter);
        } else {
          rethrow;
        }
      }
      if (origin != null) {
        if (pendingId != null && mounted) _steers.bindOrigin(pendingId, origin);
        onOrigin?.call(origin);
      }
      if (enter) _watchUnsent(text, pendingId: pendingId);
      _settle();
      _rememberSent(text);
      _termKey.currentState?.bottom();
      if (opensTerminal(_commands, text, enter: enter)) _openTerminalMenu();
      return true;
    } on InputError catch (error) {
      if (pendingId != null && mounted) _steers.remove(pendingId);
      final shown = error.isNotController ? _formatControlDenial(error.message) : error.message;
      _notice(shown);
      return false;
    } finally {
      _submittingStream = false;
    }
  }

  /// 送出後追這一則有沒有出現在對話裡（網頁端 SessionView 的 watchUnsent）：斜杠命令不一定會變成對話裡的一則訊息，不追。
  void _watchUnsent(String text, {String? pendingId}) {
    final feed = _feed;
    if (!mounted || feed == null || text.trim().startsWith('/')) return;
    _unsentPendingId = pendingId;
    _unsent.watch(text, feed.timeline.items, agent: widget.session.agent);
  }

  /// ⚡ 插入當前回合：現在就送進 CLI（Claude Code 與 Codex 都會在下一次工具呼叫後插入），出現在紀錄裡之前畫成待插入。
  Future<bool> _steerNow(String text) async {
    String? origin;
    final sent = await _send(text, true, trackPending: false, onOrigin: (id) => origin = id);
    if (sent && mounted) {
      final id = _steers.add(text, _feed?.timeline.items ?? const []);
      if (origin case final origin?) _steers.bindOrigin(id, origin);
      if (_unsent.pending != null) _unsentPendingId = id;
    }
    return sent;
  }

  /// 團隊模式的 ⚡：送進統籌之後回到「对话」，看得到待插入的氣泡與統籌的回應（在「团队动态」按的也一樣）；送不出去時不換分頁。
  Future<bool> _steerLeader(String text) async {
    final wire = _team?.formatOutgoingText(text) ?? text;
    final sent = await _steerNow(wire);
    if (sent && mounted) _team?.asked();
    return sent;
  }

  /// 「按回车送出」：CLI 正在等你選擇時不送（回車會選掉選單），先請你到終端查看；不然先收起提示、替你按回車。
  void _pressEnter() {
    if (widget.session.cli?.state == 'waiting') {
      _unsent.clear();
      _notice('${agentName(widget.session.agent)} 正在等你选择，先到终端看一下');
      return;
    }
    _unsent.hide();
    _stream.send(utf8.encode('\r')).catchError((Object error) {
      if (mounted) _notice(error is InputError ? error.message : error.toString());
    });
  }

  Future<bool> _enqueue(String text) async {
    _notice('');
    final id = widget.session.id;
    final api = widget.space.api;
    // 送出前排隊清單裡同文字的項目，加上這一頁已知的排隊項目（推送可能還沒到）：結果未知時，出現不在其中的同文字項目
    // 才是這次排進去的。
    final before = {...queuedIdsWithText(widget.session.queue, text), ..._knownQueueIds};
    final wasMine = _stream.mine;
    try {
      Object? raw;
      try {
        raw = await api.post<Object?>('/sessions/${Uri.encodeComponent(id)}/queue', {'text': text});
      } on ApiError catch (firstError) {
        if (wasMine && isHttpInputControlDenied(firstError.status, firstError.code, firstError.message)) {
          // 409 代表尚未排入佇列，取回輸入權後自動重送一次不會重複。
          final reclaimed = await _stream.reclaimAfterDenial();
          if (!reclaimed || !mounted) rethrow;
          raw = await api.post<Object?>('/sessions/${Uri.encodeComponent(id)}/queue', {'text': text});
        } else {
          rethrow;
        }
      }
      // 後端回排進去的項目：記下它的 ID，下一則同文字的請求結果未知時不把它當成新排進去的。
      if (raw case {'id': final String queued}) _knownQueueIds.add(queued);
      _rememberSent(text);
      return true;
    } on ApiError catch (error) {
      if (isHttpInputControlDenied(error.status, error.code, error.message)) {
        _onHttpControlDenied(error);
        _notice(_formatControlDenial(error.message));
        return false;
      }
      if (error.status != 0 || !error.transient) {
        _notice(error.toString());
        return false;
      }
      // 逾時或連線中斷時請求可能已到後端：重讀會話清單，排隊清單出現這則就算已排進（不放回原文、不重送）。
      if (await _queuedAfterUnknown(api, id, before, text) != null) {
        _rememberSent(text);
        return true;
      }
      // 到期仍查不到：不確定請求有沒有到後端（也可能對照期間已送進 CLI、離開了排隊清單），原文放回輸入框，請使用者
      // 看過排隊清單與對話再送。不看對話來判斷：送出之後才載入或出現的同一句（舊紀錄、先前排著的同一句）分不出是不是
      // 這一則，誤判成已送出時訊息會無提示地消失。
      _notice(queueUnconfirmedNotice);
      return false;
    } catch (error) {
      _notice(error.toString());
      return false;
    }
  }

  /// 這一頁已知的排隊項目：送出成功時後端回的、結果未知時對照確認的。會話資料還沒推送過來時，下一次對照不把它們當成
  /// 新排進去的。
  final _knownQueueIds = <String>{};

  /// 結果未知時重讀會話清單（不經 ServerSpace，頁面關閉後也能確認），排隊清單出現這次排進去的項目就傳回它的 ID。
  Future<String?> _queuedAfterUnknown(Api api, String id, Set<String> before, String text) async {
    final found = await confirmUnknownSend<String>(() async {
      final list = await api.get<List<dynamic>>('/sessions');
      for (final item in list) {
        final json = (item as Map).cast<String, dynamic>();
        if (json['id'] != id) continue;
        return newlyQueued(Session.fromJson(json).queue, before, text)?.id;
      }
      return null;
    });
    if (found == null) return null;
    _knownQueueIds.add(found);
    return found;
  }

  String _queuePath(QueuedMessage item) =>
      '/sessions/${Uri.encodeComponent(widget.session.id)}/queue/${Uri.encodeComponent(item.id)}';

  /// 正在處理（插入、刪除、重送）的那一則；正在輸入卡裡編輯的那一則（含原本草稿與統籌前言前綴）。
  String? _queueBusy;
  ({String id, String previous, String preface})? _editingQueue;

  /// 排著的一則：現在插入當前回合、刪除、送失敗的重新排隊（照順序等 CLI 空下來再送）。
  /// 轉為「插入当前回合」在送出 HTTP 請求前先樂觀建立待插入氣泡並帶 `fromQueueId`（供終端小膠囊於 `sending` 期間去重），失敗時回滾。
  Future<void> _queueAction(QueuedMessage item, String action) async {
    setState(() => _queueBusy = item.id);
    _notice('');
    try {
      final api = widget.space.api;
      switch (action) {
        case 'send':
          _latchedInitialPrompt = null;
          final promoted = _steers.beginPromoteToSteer(
            item.id,
            item.text,
            _feed?.timeline.items ?? const [],
            leader: _team != null,
            typed: _team?.isUserTyped,
          );
          try {
            await api.post<Object?>('${_queuePath(item)}/send');
          } catch (_) {
            if (mounted) _steers.rollbackPromoteToSteer(promoted);
            rethrow;
          }
        case 'retry':
          await api.post<Object?>('${_queuePath(item)}/retry');
        default:
          _latchedInitialPrompt = null;
          await api.delete<Object?>(_queuePath(item));
      }
      if (_editingQueue?.id == item.id) _cancelEdit();
    } catch (error) {
      _notice(error.toString());
    } finally {
      if (mounted) setState(() => _queueBusy = null);
    }
  }

  static final _mentionSpaces = RegExp(r'\s+');
  static const _memberTypedBackoff = <Duration>[Duration(seconds: 5), Duration(seconds: 15), Duration(seconds: 60)];
  String? _memberTypedTeamId;
  int _memberTypedSeq = 0;
  int _memberTypedAttemptedSeq = -1;
  var _memberTypedLoaded = false;
  var _memberTypedLoading = false;
  var _memberTypedRetry = false;
  var _memberTypedStopped = false;
  var _memberTypedFailures = 0;
  DateTime? _memberTypedRetryAfter;
  List<Item>? _memberTypedItemsRef;
  var _memberTypedHasFeedCandidate = false;
  Set<String> _memberTypedRemote = const {};
  HistoryState? _typedSessionHistory;
  HistoryState? _typedTeamHistory;
  Set<String>? _typedRemoteRef;
  String? _typedTeamRef;
  Set<String> _typedMerged = const {};
  final _sessionRailCache = <String, String>{};

  static bool _looksLikeSystemHead(String text) => looksLikeTeamSystemHead(text);

  /// 對話紀錄或待發送清單中是否確實存在無後端來源標記（`origin == null`）且通過嚴格系統檢查、
  /// 需向團隊時間線核對是否為使用者自打的訊息；已有 `origin` 的事件直接依後端來源呈現，不必多拉 `/teams/{id}`。
  bool _needsMemberTypedLookup() {
    final items = _feed?.timeline.items;
    if (!identical(items, _memberTypedItemsRef)) {
      _memberTypedItemsRef = items;
      _memberTypedHasFeedCandidate = false;
      if (items != null) {
        for (final item in items) {
          if (item is! UserItem || item.origin != null || !_looksLikeSystemHead(item.text)) continue;
          final parsed = leaderPrompt(
            item.text,
            hasImages: (item.images ?? 0) > 0,
            allowMemberLine: true,
            strictSystem: true,
          );
          if (parsed.kind != LeaderPromptKind.plain) {
            _memberTypedHasFeedCandidate = true;
            break;
          }
        }
      }
    }
    if (_memberTypedHasFeedCandidate) return true;
    for (final queued in userQueue(widget.session.queue)) {
      if (!_looksLikeSystemHead(queued.text)) continue;
      if (leaderPrompt(queued.text, allowMemberLine: true, strictSystem: true).kind != LeaderPromptKind.plain) {
        return true;
      }
    }
    return false;
  }

  /// 非統籌的團隊成員會話於畫面可見且對話確有系統候選訊息時，向團隊時間線讀取 `user_msg`
  /// （與統籌頁同源、跨重新載入與跨裝置保存）；失敗時退避並避免同一序號重複重試。
  void _syncMemberTyped({bool reset = false}) {
    final teamId = _team == null ? widget.session.teamId : null;
    if (teamId == null || teamId.isEmpty) {
      if (_memberTypedTeamId != null || _memberTypedRemote.isNotEmpty) {
        _memberTypedTeamId = null;
        _memberTypedSeq = 0;
        _memberTypedAttemptedSeq = -1;
        _memberTypedLoaded = false;
        _memberTypedRetry = false;
        _memberTypedStopped = false;
        _memberTypedFailures = 0;
        _memberTypedRetryAfter = null;
        _memberTypedRemote = const {};
        _sessionRailCache.clear();
      }
      return;
    }
    final changed = reset || _memberTypedTeamId != teamId;
    if (changed) {
      _memberTypedTeamId = teamId;
      _memberTypedSeq = 0;
      _memberTypedAttemptedSeq = -1;
      _memberTypedLoaded = false;
      _memberTypedRetry = false;
      _memberTypedStopped = false;
      _memberTypedFailures = 0;
      _memberTypedRetryAfter = null;
      _memberTypedRemote = const {};
      _sessionRailCache.clear();
    }
    if (!widget.visible || _memberTypedStopped || !_needsMemberTypedLookup()) return;
    final retryAfter = _memberTypedRetryAfter;
    if (retryAfter != null && clock.now().isBefore(retryAfter)) return;
    final latestSeq = widget.space.teams.where((item) => item.id == teamId).firstOrNull?.lastSeq ?? 0;
    final coveredSeq = math.max(_memberTypedSeq, _memberTypedAttemptedSeq);
    if (!changed && _memberTypedLoaded && latestSeq <= coveredSeq) return;
    if (_memberTypedLoading) {
      _memberTypedRetry = true;
      return;
    }
    _memberTypedAttemptedSeq = math.max(_memberTypedAttemptedSeq, latestSeq);
    unawaited(_loadMemberTyped(teamId, widget.session.id, since: changed ? 0 : _memberTypedSeq));
  }

  Future<void> _loadMemberTyped(String teamId, String sessionId, {required int since}) async {
    _memberTypedLoading = true;
    try {
      var cursor = since;
      var maxSeq = _memberTypedSeq;
      Set<String>? next;
      for (var page = 0; page < 20; page++) {
        // 這一頁只看使用者發給團隊的消息：不必連任務與摘要一起讀（舊的執行內核不認得這兩個參數，照舊回整份）。
        final path = [
          '/teams/${Uri.encodeComponent(teamId)}?eventsOnly=1&kind=user_msg',
          if (cursor > 0) 'afterSeq=$cursor',
        ].join('&');
        final body = await widget.space.api.get<Map<String, dynamic>>(path);
        if (!mounted || _team != null || _memberTypedTeamId != teamId || widget.session.id != sessionId) return;
        _memberTypedLoaded = true;
        _memberTypedFailures = 0;
        _memberTypedRetryAfter = null;
        if (body['lastSeq'] is num) {
          final s = (body['lastSeq'] as num).toInt();
          if (s > maxSeq) maxSeq = s;
        }
        final events = body['events'];
        var pageCount = 0;
        var pageLastSeq = cursor;
        if (events is List) {
          pageCount = events.length;
          for (final raw in events) {
            if (raw is! Map) continue;
            if (raw['seq'] is num) {
              final seq = (raw['seq'] as num).toInt();
              if (seq > maxSeq) maxSeq = seq;
              if (seq > pageLastSeq) pageLastSeq = seq;
            }
            if (raw['kind'] != 'user_msg') continue;
            final payload = raw['payload'];
            if (payload is! Map) continue;
            if (payload['targetSessionId'] != sessionId) continue;
            final text = payload['text'];
            if (text is! String || text.isEmpty) continue;
            final squashed = squashTeamText(text);
            if (squashed.isNotEmpty && !(next ?? _memberTypedRemote).contains(squashed)) {
              (next ??= {..._memberTypedRemote}).add(squashed);
            }
            final stripped = _stripMentionLead(text);
            if (stripped != null && stripped.isNotEmpty && !(next ?? _memberTypedRemote).contains(stripped)) {
              (next ??= {..._memberTypedRemote}).add(stripped);
            }
          }
        }
        if (cursor <= 0 || body['hasMore'] != true || pageCount == 0 || pageLastSeq <= cursor) break;
        cursor = pageLastSeq;
      }
      _memberTypedSeq = maxSeq;
      if (next != null) {
        _memberTypedRemote = next;
        _sessionRailCache.clear();
        setState(() {});
      }
    } catch (error) {
      // 401／403／404 直接停止重試；離線、500 等暫時錯誤依退避間隔節流，避免每次空間通知重複發請求。
      if (_memberTypedTeamId == teamId) {
        if (error is ApiError && (error.status == 401 || error.status == 403 || error.status == 404)) {
          _memberTypedStopped = true;
        } else {
          final idx = math.min(_memberTypedFailures, _memberTypedBackoff.length - 1);
          _memberTypedFailures++;
          _memberTypedRetryAfter = clock.now().add(_memberTypedBackoff[idx]);
          if (_memberTypedFailures >= _memberTypedBackoff.length) _memberTypedStopped = true;
        }
      }
    } finally {
      _memberTypedLoading = false;
      if (_memberTypedRetry && mounted) {
        _memberTypedRetry = false;
        _syncMemberTyped();
      }
    }
  }

  static String? _stripMentionLead(String text) {
    final lead = text.trimLeft();
    if (!lead.startsWith('@')) return null;
    final sep = _mentionSpaces.firstMatch(lead);
    if (sep == null) return null;
    final rest = squashTeamText(lead.substring(sep.end));
    return rest.isEmpty ? null : rest;
  }

  /// 依物件身分快取本會話已知的使用者輸入集合（團隊時間線 `user_msg` ＋ 本會話與團隊頁輸入歷史），
  /// 輪次導覽與對話泡泡皆為 O(1) 查表，不再每次重建或對待發送清單自我比對。
  Set<String> _sessionTypedSet() {
    final sessionHistory = widget.space.composerHistory(_draftKey).value;
    final teamId = widget.session.teamId;
    final hasTeam = teamId != null && teamId.isNotEmpty;
    final teamHistory = hasTeam ? widget.space.composerHistory('team:$teamId').value : null;
    if (identical(sessionHistory, _typedSessionHistory) &&
        identical(teamHistory, _typedTeamHistory) &&
        identical(_memberTypedRemote, _typedRemoteRef) &&
        teamId == _typedTeamRef) {
      return _typedMerged;
    }
    _typedSessionHistory = sessionHistory;
    _typedTeamHistory = teamHistory;
    _typedRemoteRef = _memberTypedRemote;
    _typedTeamRef = teamId;
    _sessionRailCache.clear();
    if (_memberTypedRemote.isEmpty && sessionHistory.entries.isEmpty && (teamHistory?.entries.isEmpty ?? true)) {
      return _typedMerged = const {};
    }
    final merged = <String>{..._memberTypedRemote};
    for (final entry in sessionHistory.entries) {
      final s = squashTeamText(entry);
      if (s.isNotEmpty) merged.add(s);
    }
    if (teamHistory != null) {
      for (final entry in teamHistory.entries) {
        final s = squashTeamText(entry);
        if (s.isNotEmpty) merged.add(s);
        final stripped = _stripMentionLead(entry);
        if (stripped != null) merged.add(stripped);
      }
    }
    return _typedMerged = merged;
  }

  /// 非統籌會話辨識使用者自行送出的訊息（比對團隊時間線 `user_msg` 與送出歷史），
  /// 避免使用者自己輸入以「【Tap-Code 」開頭的訊息被誤判為系統說明卡。
  bool _isSessionTyped(String text) {
    if (!looksLikeTeamSystemHead(text)) {
      return false;
    }
    final set = _sessionTypedSet();
    if (set.isEmpty) return false;
    final target = squashTeamText(text);
    return target.isNotEmpty && set.contains(target);
  }

  /// 成員會話與一般會話共用的系統訊息呈現（沿用統籌頁同一套辨識與卡片／折疊前言樣式）。
  ChatUserView? _sessionUserItem(UserItem item) =>
      sessionSystemUserItem(item, typed: _isSessionTyped, onFile: (path) => unawaited(_openFile(path)));

  String _sessionRailText(String text, int? at, {MessageOrigin? origin}) {
    _sessionTypedSet();
    final cacheKey = origin == null ? text : '$text\u0000${origin.sig}';
    final cached = _sessionRailCache[cacheKey];
    if (cached != null) return cached;
    final out = sessionSystemRailText(text, origin: origin, typed: origin == null ? _isSessionTyped : null);
    if (_sessionRailCache.length >= 2000) _sessionRailCache.clear();
    return _sessionRailCache[cacheKey] = out;
  }

  String _formatSessionQueuedText(String text) {
    final parsed = leaderPrompt(text, typed: _isSessionTyped, allowMemberLine: true, strictSystem: true);
    return parsed.kind == LeaderPromptKind.withPreface ? parsed.body : text;
  }

  /// 在輸入卡裡改排著的一則：輸入卡換成它的內容，送出鍵變成保存；改完放回原本的草稿。
  /// 若排隊項目帶有團隊前言，只把使用者原文放進輸入卡，保存時原樣接回前言。
  void _editQueued(QueuedMessage item) {
    // Tap-Code 自動送的不能改（後端回 409）；送出途中亦暫停進入排隊編輯，避免失敗原文混入編輯內容。
    if (item.automatic || _pendingSend != null) return;
    final parsed = _team != null
        ? leaderPrompt(item.text, typed: _team!.isUserTyped)
        : leaderPrompt(item.text, typed: _isSessionTyped, allowMemberLine: true, strictSystem: true);
    final hasPreface = parsed.kind == LeaderPromptKind.withPreface;
    final body = hasPreface ? parsed.body : item.text;
    final preface = hasPreface ? item.text.substring(0, item.text.length - body.length) : '';
    setState(() {
      _editingQueue = (id: item.id, previous: _editingQueue?.previous ?? _draft.text, preface: preface);
      _draft.text = body;
    });
    _focus.requestFocus();
  }

  void _cancelEdit() {
    final editing = _editingQueue;
    if (editing == null) return;
    setState(() {
      _draft.text = editing.previous;
      _editingQueue = null;
    });
  }

  Future<bool> _saveEdit(String text) async {
    final editing = _editingQueue;
    if (editing == null) return false;
    _notice('');
    final wireText = editing.preface.isEmpty ? text : '${editing.preface}$text';
    try {
      await widget.space.api.put<Object?>(
        '/sessions/${Uri.encodeComponent(widget.session.id)}/queue/${Uri.encodeComponent(editing.id)}',
        {'text': wireText},
      );
      if (!mounted) return true;
      _rememberSent(text);
      // 輸入卡在按下保存時已清空；這裡結束編輯狀態，並在不打斷組字與不覆蓋中途新輸入的前提下放回編輯前草稿。
      setState(() => _editingQueue = null);
      if (editing.previous.isNotEmpty) {
        _draft.value = prependDraftValue(_draft.value, editing.previous);
      }
      return true;
    } on ApiError catch (error) {
      if (error.status == 404) {
        if (mounted) setState(() => _editingQueue = null);
        _notice('这条已经发出或删除，改好的内容还在输入框里');
      } else {
        _notice(error.message);
      }
      return false;
    } catch (error) {
      _notice(error.toString());
      return false;
    }
  }

  /// 卡片上正在送出的決定（按鈕轉圈、其他的先按不下）；信任資料夾送出中。
  String? _approving;
  var _trusting = false;

  /// 執行內核接管時頁面接手的審批、提問面板：接手之後後端說過在等你（見 build 的 `handedOffStale`）。
  var _adoptSawWait = false;

  /// 接手的那一個面板（`menuKey`）：換了面板就重算 [_adoptSawWait]。
  String? _adoptKey;

  /// CLI 這一次在等你的開始時間（還沒讀到在等你時沒有）。
  int? get _waitingSince {
    final cli = widget.session.cli;
    return _running && cli?.state == 'waiting' ? cli?.since : null;
  }

  /// 記下（或清掉）卡片上答過的那一次等你；5 秒後還寫著在等你，就當成決定沒交到，照常顯示。
  void _answer(AnsweredWait? value) {
    _answeredTimer?.cancel();
    _answeredTimer = value == null
        ? null
        : Timer(answeredGrace, () {
            if (mounted) setState(() => _answeredWait = null);
          });
    if (mounted) setState(() => _answeredWait = value);
  }

  /// 交回決定（POST /sessions/{id}/approvals/{請求}）。終端畫面審批（[screen]）另帶這一頁的輸入權（會話串流的 `page`、
  /// `ownerKey`），後端核對之後才替你按鍵。
  Future<void> _sendDecision(
    String id,
    Decision decision, {
    String? message,
    Map<String, Object>? answers,
    int? option,
    bool persist = false,
    bool screen = false,
  }) => widget.space.api.post<Object?>(
    '/sessions/${Uri.encodeComponent(widget.session.id)}/approvals/${Uri.encodeComponent(id)}',
    approvalBody(
      decision: decision,
      message: message,
      answers: answers,
      option: option,
      persist: persist,
      screen: screen,
      control: (page: _stream.page, ownerKey: _stream.ownerKey),
    ),
  );

  /// 卡片上按了一個選項（POST /sessions/{id}/screen/input 的 `choice`，[text] 是那個選項要先輸入的文字）：帶著卡片上那一份
  /// 畫面的指紋、代數與這一頁的輸入權，執行內核照當下畫面重算選項、核對沒變才送出整組按鍵。成功是 null；失敗是原因（照
  /// 回應的代碼，沒有原因時寫通用的說明）。
  ///
  /// 只有作答（選了一個會結束這次等你的選項、或送出說明）且送出成功後，才記下答的是哪一次等你（見 [_answeredWait]）：後端的
  /// CLI 狀態要到下一次推送才改，這段時間不再顯示在等你。外掛另外提供的操作（查看完整命令、返回选项、翻頁）不是作答，卡片照
  /// 後端換成新的畫面。送出期間與失敗時卡片留著（轉圈、寫原因）；記下作答的是哪一個請求（不含游標位置），同一次等你換成另一個請求、讀得出選項
  /// 的面板（多步面板的下一步）時寬限隨即結束。
  Future<String?> _screenChoose(ScreenWait screen, int choice, {String? text}) async {
    final options = screen.choices?.options;
    final answering = text != null || options == null || choice >= options.length || options[choice].action == null;
    final since = _waitingSince;
    try {
      await widget.space.api.post<Object?>('/sessions/${Uri.encodeComponent(widget.session.id)}/screen/input', {
        'fingerprint': screen.fingerprint,
        'generation': screen.generation,
        'choice': choice,
        'text': ?text,
        'page': _stream.page,
        'ownerKey': ?_stream.ownerKey,
      });
    } catch (error) {
      return screenInputFailure(error);
    }
    if (answering) {
      _answer(
        AnsweredWait(
          since: since,
          screen: switch (screen.choices) {
            final choices? => screenRequestKey(choices),
            null => null,
          },
        ),
      );
      _settle();
    }
    return null;
  }

  /// 卡片上答完、交出去：記下答的是哪一次等你（見 [_answeredWait]），CLI 先前送出的提醒也算回應過了。
  Future<void> _handOver(
    String id,
    Decision decision, {
    String? message,
    Map<String, Object>? answers,
    int? option,
    bool persist = false,
    bool screen = false,
  }) async {
    // 先記下：後端把決定交給 hook 後馬上推送，卡片可能在這裡收到回應之前就收起。
    _answer(AnsweredWait(since: _waitingSince));
    try {
      await _sendDecision(
        id,
        decision,
        message: message,
        answers: answers,
        option: option,
        persist: persist,
        screen: screen,
      );
    } catch (_) {
      _answer(null);
      rethrow;
    }
    if (mounted) setState(() => _handled = true);
    _settle();
  }

  /// 停下這一輪（跟送出鍵變成的中斷鍵一樣）：按一次 CLI 的中斷鍵；提問畫面還在（說明欄開著時第一下只是收起說明）
  /// 就再按一次。
  Future<void> _stopTurn() async {
    final key = interruptKey(widget.session.agent) == 'control' ? 0x03 : 0x1b;
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await _stream.send([key]);
    final gone = await poll(() => parseMenu(terminal.lines()) == null ? true : null, const Duration(seconds: 1));
    if (gone == null) await _stream.send([key]);
  }

  /// 改到終端裡選（卡片上的「在终端里选」「在终端里答」）：切到終端畫面，只換這個會話這一次（網頁端的
  /// viewOverride），頂欄的「对话」切回來。接手的 CLI 選單留著，回到對話照樣列在卡片上。
  void _showTerminal() => setState(() {
    _view = StageView.terminal;
    _terminalNotice = null;
  });

  /// Antigravity 命令審批卡片：將前綴規則寫入全域 settings.json 的 permissions.allow，成功後立即送出單次允許。
  Future<String?> _allowAgyPrefixRules(List<String> rules, int approveItemNumber) async {
    final doc = ConfigDoc(agentDoc(widget.space.api, 'agy', 'settings'));
    try {
      await doc.reload();
      if (doc.loadError != null) return doc.loadError;
      final ok = await doc.writeJson((current) {
        final denied = rules.where((rule) => agyHasDenyRule(current, rule)).toList();
        if (denied.isNotEmpty) {
          throw FormatException('规则「${denied.first}」位于拒绝列表中，请先在权限设置中移除。');
        }
        return agyWithRules(current, RuleKind.allow, rules, asCommandIfBare: true);
      });
      if (!ok) return doc.error ?? '保存权限规则失败';
      _settings.pickAdopted(approveItemNumber);
      if (mounted) {
        final summary = rules.length == 1 ? rules.first : '${rules.length} 条前缀规则';
        showToast(context, '已永久允许 $summary（新会话或重新连接后生效）', close: '关闭提示');
      }
      return null;
    } finally {
      doc.dispose();
    }
  }

  /// Codex 的提問答過了（在終端裡答的也算）：紀錄裡出現那一步的結果，就收起卡片。
  void _closeAnswered() {
    final approval = widget.session.approval;
    final id = approval?.toolUseId;
    final feed = _feed;
    if (approval == null || !approval.drive || id == null || feed == null || _closedAsk == approval.id) return;
    if (!toolAnswered(feed.timeline.items, id)) return;
    _closedAsk = approval.id;
    _sendDecision(approval.id, Decision.terminal).catchError((Object _) {});
  }

  Future<void> _decideHandle(String approvalId, Decision decision, {Map<String, Object>? answers, int? option}) async {
    if (widget.session.approval?.id != approvalId) return;
    await _decide(decision, answers: answers, option: option);
  }

  /// 在卡片上回應 CLI 的請求：後端把決定交給 hook，CLI 接著做。Codex 的提問（`drive`）由這裡在它的終端裡替你選。
  /// 走哪一條路照 logic/approval_flow.dart 的 [approvalPlan]（團隊頁的審批卡用同一份）。
  Future<void> _decide(
    Decision decision, {
    String? message,
    Map<String, Object>? answers,
    int? option,
    bool persist = false,
  }) async {
    final approval = widget.session.approval;
    if (approval == null || _approving != null) return;
    final busyKey = message != null
        ? 'explain'
        : option != null
        ? 'option:$option'
        : decision.name;
    final cli = cliOf(widget.session.agent);
    final plan = approvalPlan(
      drive: approval.drive,
      cli: cli,
      decision: decision,
      message: message,
      answered: answers != null,
      screen: approval.screen,
    );
    if (plan.route == ApprovalRoute.terminal) {
      _showTerminal();
      // 等 hook 回了才在終端問的 CLI（Codex）：先放掉，它才會在終端顯示這個請求。
      if (plan.release) _sendDecision(approval.id, Decision.terminal).catchError((Object _) {});
      return;
    }
    if (!SessionHandles.approvals.tryAcquire(approval.id, busyKey)) return;
    if (plan.route == ApprovalRoute.skipQuestion || plan.route == ApprovalRoute.driveAnswers) {
      // 在終端裡替你選的提問（Codex：卡片只是先把題目交來；怎麼選照適配器的 `questions`），選好再收起卡片。
      setState(() => _approving = decision.name);
      _notice('');
      var resolved = false;
      try {
        if (plan.route == ApprovalRoute.skipQuestion) {
          await _stopTurn();
          await _handOver(approval.id, Decision.terminal);
          resolved = true;
          SessionHandles.approvals.markResolved(approval.id, working: false);
          return;
        }
        final done = await _settings.cliMenu.answerQuestions(cli!.questions!(approval.questions, answers!));
        if (done) {
          await _handOver(approval.id, Decision.terminal);
          resolved = true;
          SessionHandles.approvals.markResolved(approval.id, working: true);
        }
      } catch (error) {
        _notice(error.toString());
      } finally {
        if (!resolved) SessionHandles.approvals.release(approval.id);
        if (mounted) setState(() => _approving = null);
      }
      return;
    }
    setState(() {
      _approving = busyKey;
      _failureTimer?.cancel();
      _failure = null;
      _terminalNotice = null;
    });
    _notice('');
    var keep = false;
    var resolved = false;
    try {
      await _handOver(
        approval.id,
        decision,
        message: message,
        answers: answers,
        option: option,
        persist: persist,
        screen: approval.screen,
      );
      resolved = true;
      SessionHandles.approvals.markResolved(approval.id, working: decision != Decision.deny);
      // 沒寫理由的拒絕停下這一輪：hook 停不下來的 CLI（Codex 收到拒絕會接著做）交回之後替你按中斷鍵。
      if (plan.stopAfter) await _stopTurn();
    } catch (error) {
      // Claude Code、Codex 經 hook 的請求照舊寫在輸入卡上方；終端畫面審批照回應的代碼寫在卡片上。
      if (approval.screen) {
        keep = _failed(approval.id, error);
        if (keep) SessionHandles.approvals.holdInProgress(approval.id);
      } else {
        _notice(error.toString());
      }
    } finally {
      if (!resolved && !keep) SessionHandles.approvals.release(approval.id);
      if (mounted && !keep) setState(() => _approving = null);
    }
  }

  /// 作答失敗：照回應的代碼寫在卡片上（見 logic/approval_flow.dart 的 [ApprovalFailureKind]）。回傳真時按鈕保持處理中
  /// （`approval_in_progress`：已經有一次在處理，不再送）。
  bool _failed(String id, Object error) {
    if (!mounted) return false;
    final failure = approvalFailure(error);
    // 回應到之前卡片已經收起（後端先以「结果未确认」收場再回 409）：原因寫在輸入卡上方，不跟著卡片一起不見。已處理、
    // 提示已變化、正在處理的不必再說。
    if (widget.session.approval?.id != id) {
      if (failure.kind == ApprovalFailureKind.terminal) {
        _terminalRequired(failure.message);
      } else if (failure.kind != ApprovalFailureKind.handled &&
          failure.kind != ApprovalFailureKind.changed &&
          failure.kind != ApprovalFailureKind.inProgress) {
        _notice(failure.message);
      }
      return false;
    }
    // 已處理、提示已變化、正在處理：先按不下，等後端換卡片或收起；最多等這麼久。
    final hold = switch (failure.kind) {
      ApprovalFailureKind.inProgress => const Duration(seconds: 15),
      ApprovalFailureKind.handled || ApprovalFailureKind.changed => const Duration(seconds: 5),
      _ => null,
    };
    setState(() => _failure = (id: id, kind: failure.kind, text: failure.message));
    _failureTimer?.cancel();
    if (hold != null) {
      _failureTimer = Timer(hold, () {
        final current = _failure;
        if (!mounted || current == null) return;
        setState(() {
          if (current.kind == ApprovalFailureKind.inProgress) {
            _failure = null;
            _approving = null;
          } else {
            // 提示已變化、已處理的原因留著，按鈕照舊能按。
            _failure = (id: current.id, kind: ApprovalFailureKind.other, text: current.text);
          }
        });
      });
    }
    return failure.kind == ApprovalFailureKind.inProgress;
  }

  /// 卡片換了請求或收起：上一個請求的失敗不再寫在卡片上。「无法确认」（已按了一部分、卡片隨後收起）的原因改寫在本會話輸入卡上方，
  /// 不讓它跟著卡片一起不見，也不跨會話浮出。
  void _settleFailure(String? previous) {
    final failure = _failure;
    if (failure == null || widget.session.approval?.id == failure.id) return;
    _failureTimer?.cancel();
    _failure = null;
    if (_approving != null && previous == failure.id) _approving = null;
    if (failure.kind == ApprovalFailureKind.terminal && widget.session.approval == null) {
      _terminalNotice = failure.text;
    }
  }

  /// 「要到终端处理」而卡片已收起：寫在這個會話自己的輸入卡上方（[DockNote]），
  /// 不走全域 Toast，確保只顯示在所屬會話頁面且按「进入终端」只切換本會話。
  void _terminalRequired(String text) {
    if (!mounted) return;
    setState(() => _terminalNotice = text);
  }

  /// 卡片上寫的作答失敗與可以接著做的事。
  ApprovalNotice? _failureNotice(Approval? approval) {
    final failure = _failure;
    if (failure == null || approval == null || failure.id != approval.id) return null;
    if (failure.kind == ApprovalFailureKind.inProgress) return null;
    return switch (failure.kind) {
      ApprovalFailureKind.terminal => (text: failure.text, action: '进入终端', onAction: _showTerminal),
      ApprovalFailureKind.inputControl when !_stream.mine && _online && _running => (
        text: failure.text,
        action: '切换到这台',
        onAction: () => _switchHere(focus: false),
      ),
      _ => (text: failure.text, action: null, onAction: null),
    };
  }

  /// 卡片上的按鈕要不要先按不下（作答失敗後等後端換卡片，或正在從標籤頁總覽提交同一筆請求）：回傳要給卡片的 [Approving]。
  Approving _cardApproving(Approval? approval) {
    final failure = _failure;
    if (approval != null && failure != null && failure.id == approval.id) {
      if (failure.kind == ApprovalFailureKind.handled || failure.kind == ApprovalFailureKind.changed) return 'locked';
    }
    return _approving ?? (approval == null ? null : SessionHandles.approvals.busyAction(approval.id));
  }

  /// 等你的寬限還沒過（見 [WaitGrace]）：到期時重畫一次。
  bool _holdWaitGrace(int? since) {
    final left = _waitGrace.hold(since, clock.now());
    if (left == null) {
      _waitGraceTimer?.cancel();
      _waitGraceTimer = null;
      return false;
    }
    if (!(_waitGraceTimer?.isActive ?? false)) {
      _waitGraceTimer = Timer(left, () {
        if (mounted) setState(() {});
      });
    }
    return true;
  }

  /// 在對話頁信任資料夾（或新的 hook）：後端在終端裡把游標移到「信任」那一項、確認了才按回車。
  Future<void> _trust(String startup) async {
    setState(() => _trusting = true);
    _notice('');
    try {
      final action = startup == 'hooks' ? 'trust-hooks' : 'trust';
      await widget.space.api.post<Object?>('/sessions/${Uri.encodeComponent(widget.session.id)}/$action');
    } catch (error) {
      _notice(error.toString());
    } finally {
      if (mounted) setState(() => _trusting = false);
    }
  }

  void _interrupt() {
    // 寵物跳起來把工作膠囊打碎（停下來之前先藏起膠囊，見 ui/pet.dart）。
    _petStage.smash();
    _settle();
    _stream.send([interruptKey(widget.session.agent) == 'control' ? 0x03 : 0x1b]).catchError((Object error) {
      _notice(error.toString());
    });
  }

  /// [focus]：切過來之後聚焦輸入卡（按了「切换到这台」要接著打字）；「查看明细」替這台取得輸入權時不聚焦，手機上不彈出
  /// 鍵盤。
  void _switchHere({bool focus = true}) {
    // 別台正握著才算從別台切過來（輸入權空著或確認場上只有本裝置時切換不亮）。
    _fromOther = _stream.occupied && !_stream.knownSingleDevice && !_stream.mine;
    setState(() => _switching = true);
    if (focus) _focus.requestFocus();
    _stream.takeoverWithReconnect();
    _switchTimer?.cancel();
    // 涵蓋舊連線 1.8 秒無回應後自動重連並再接管一次的完整時間。
    _switchTimer = Timer(const Duration(seconds: 6), () {
      if (!mounted) return;
      final failed = _switching && _away;
      setState(() => _switching = false);
      if (failed) {
        showToast(context, '未能取得输入权', note: '请检查网络连接或重试切换', close: '关闭提示');
      }
    });
  }

  /// 會話開起來的開發伺服器（程序樹裡正在聽的連接埠，後端看到變了才隨會話快照推來）；會話結束了就沒有。
  List<DevPort> get _devPorts => _running ? widget.session.ports : const [];

  /// 回覆的 Markdown（網頁端 Conversation.tsx 的 Markdown）：對話裡的回覆與計畫，以及提問卡上 CLI 交來的提問前說明
  /// （AskLead 的 `markdown`）用同一套畫法。點了檔案小膠囊打開它的預覽（電腦在右側欄「文件」，手機推入預覽那一頁），
  /// 相對路徑照那一則回覆（[ReplyOrigin]）的紀錄與工作目錄找；提問前的說明還沒寫進紀錄，照原本的路徑（網頁端也不帶
  /// uuid、cwd）。
  Widget _markdown(String text, MarkdownImageBuilder? image) => Builder(
    builder: (context) {
      final origin = ReplyOrigin.of(context);
      final view = MarkdownView(
        text,
        image: image,
        codeBlockTools: true,
        // 代碼那一塊往外多出它自己的內距，裡面的字跟正文同一條左緣；提問前的說明在卡片裡，不外伸。
        codeOutset: origin == null ? 0 : chatOutset(context),
        onFile: (path) => unawaited(_openFile(path, uuid: origin?.uuid, cwd: origin?.cwd)),
      );
      return origin == null ? UiCardDraftScope.none(child: view) : view;
    },
  );

  /// 提問前說明裡的圖（網頁端 AskLead 的 Markdown 沒有 uuid）：網址與 data: 的圖照樣是縮圖，本機路徑還沒寫進紀錄、向後端
  /// 要不到，畫成讀不到的樣子（說明文字或檔名）。
  MarkdownImageBuilder? _leadImage() {
    final feed = _feed;
    if (feed == null) return null;
    return (src, alt, missing) => MarkdownImage(
      scope: identityHashCode(feed),
      uuid: null,
      src: src,
      alt: alt,
      missing: missing,
      load: feed.image,
      onOpen: (full, label) {
        final fileName = src.startsWith('data:')
            ? (label ?? 'image.png')
            : (src.split('?').first.split('#').first.split(RegExp(r'[\\/]')).last);
        final resolvedFile = fileName.isNotEmpty ? fileName : (label ?? 'image.png');
        unawaited(
          showImageViewer(
            context,
            load: full,
            label: label ?? (fileName.isNotEmpty ? fileName : '图片'),
            fileName: resolvedFile,
            saveLabel: saveImageActionLabel,
            savedLabel: savedImageActionLabel,
            onCopyEntry: (bytes, entry) async {
              await copyPng(Future.value(bytes), entry.suggestedFileName);
            },
            onSaveEntry: (bytes, entry) => saveImageToAlbumOrDisk(bytes, fileName: entry.suggestedFileName),
            onShareEntry: canShareImage
                ? (bytes, entry) => shareImageBytes(bytes, fileName: entry.suggestedFileName)
                : null,
          ),
        );
      },
    );
  }

  /// 對話裡點到的檔案（網頁端 SessionView.tsx 的 openFile）：電腦上在右側欄「文件」裡預覽，手機上推入預覽那一頁
  /// （Preview.tsx 的 PreviewSheet）。相對路徑是 CLI 照它當時的工作目錄寫的（可能 cd 到子目錄或 worktree 裡），先問伺服器
  /// 實際在哪再打開；問不到照原本的路徑。
  Future<void> _openFile(
    String path, {
    String? uuid,
    String? cwd,
    String? sessionId,
    int? initialLine,
    int? endLine,
  }) async {
    var target = path;
    final locateSession = (sessionId ?? '').isNotEmpty ? sessionId! : widget.session.id;
    final known = (uuid ?? '').isNotEmpty || (cwd ?? '').isNotEmpty || (sessionId ?? '').isNotEmpty;
    if (known && !isAbsolutePath(path) && !isHomeRelativePath(path) && !path.startsWith('file://')) {
      try {
        final found = await widget.space.api.post<Map<String, dynamic>>(
          '/sessions/${Uri.encodeComponent(locateSession)}/locate',
          {'path': path, if ((uuid ?? '').isNotEmpty) 'uuid': uuid, if ((cwd ?? '').isNotEmpty) 'cwd': cwd},
        );
        target = found['path'] as String? ?? path;
      } catch (_) {}
      if (!mounted) return;
    }
    if (_mobileLayout) {
      unawaited(
        showFilePreviewSheet(
          context,
          space: widget.space,
          session: widget.session.id,
          path: target,
          initialLine: initialLine,
          endLine: endLine,
          // 先收起預覽那一頁，全屏的標注不疊在它上面（網頁端的 PreviewSheet 先關再開 FileAnnotator）。
          onAnnotate: _running
              ? (sheet, path) {
                  Navigator.of(sheet).maybePop();
                  unawaited(_annotateFile(path));
                }
              : null,
        ),
      );
      return;
    }
    final desktopTarget = initialLine != null && initialLine > 0
        ? (endLine != null && endLine >= initialLine ? '$target:$initialLine-$endLine' : '$target:$initialLine')
        : target;
    _showInspector((view) => view.patch(tab: InspectorTab.files, file: FileTarget.file(desktopTarget)));
  }

  /// 開發伺服器預覽的標注：全屏的預覽收起來、不關掉，送出、CLI 改完之後按「返回预览」回到同一頁對照；停靠在旁邊時對話本來
  /// 就看得到，預覽留著（網頁端的 sendFeedback）。
  Future<bool> _sendDevFeedback(ComposerFeedback feedback) async {
    final sent = await _putFeedback(feedback);
    if (sent && mounted && !_devDocked) setState(() => _devHidden = true);
    return sent;
  }

  /// HTML 產出檔的標注（右側欄「文件」、手機預覽那一頁、對話裡寫出網頁那一步的「标注」；網頁端的 annotateFile 與
  /// FileAnnotator）：相對路徑先問伺服器實際在哪（跟 [_openFile] 一樣），再全屏打開。
  Future<void> _annotateFile(String path, {String? uuid, String? cwd}) async {
    var target = path;
    final known = (uuid ?? '').isNotEmpty || (cwd ?? '').isNotEmpty;
    if (known && !isAbsolutePath(path) && !isHomeRelativePath(path)) {
      try {
        final found = await widget.space.api.post<Map<String, dynamic>>(
          '/sessions/${Uri.encodeComponent(widget.session.id)}/locate',
          {'path': path, if ((uuid ?? '').isNotEmpty) 'uuid': uuid, if ((cwd ?? '').isNotEmpty) 'cwd': cwd},
        );
        target = found['path'] as String? ?? path;
      } catch (_) {}
    }
    if (!mounted) return;
    await showFileAnnotator(
      context,
      space: widget.space,
      session: widget.session.id,
      path: target,
      mobile: _mobileLayout,
      onFeedback: _putFeedback,
    );
  }

  // ── 開發伺服器的預覽（web/src/SessionView.tsx 的 devPort、devHidden、devDocked 與 DevPreview.tsx 的 DevViewer） ──

  /// 預覽著哪個連接埠；沒在預覽是 null。
  int? _devPort;

  /// 預覽收起來了（回到對話，頁面還在）：狀態列的「返回预览」再打開。
  var _devHidden = false;

  /// 上一次排版時會話區（扣掉並排的右側欄）的寬，CSS 像素（網頁端 DevViewer 的 room，ResizeObserver 量的）：停靠的預覽
  /// 放不放得下照它。預覽開著、這一格量到的跟上一格的判斷不同時，下一格才換（停靠與全屏在同一格裡只有一個地方畫預覽）。
  double? _devRoom;

  /// 正在拖停靠的寬度（CSS 像素）；放手才存進偏好。拖的時候只重排停靠的那一塊與旁邊的對話（不重建整個會話畫面）。
  final _devDrag = ValueNotifier<double?>(null);

  /// 沒有偏好時（元件測試）記在這裡：想停靠（網頁端 prefs.previewDock 沒設過是停靠）、停靠的寬度。
  var _devPreferHere = true;
  double? _devWidthHere;

  /// 預覽（同一個元件在停靠與全屏之間搬：框不重新載入，頁面、捲動、表單都留著）。
  final _devKey = GlobalKey<DevViewerState>(debugLabel: 'dev-viewer');

  /// 全屏的預覽畫在整個畫面上（網頁端 `dialog.dev-viewer` 是 position: fixed），停靠時這一層是空的。
  final _devPortal = FloatPortalController(debugLabel: 'dev-viewer');

  bool get _devPrefer => widget.prefs?.previewDock ?? _devPreferHere;

  /// 停靠的寬度（CSS 像素）：拖動中照拖的，不然照偏好（沒存過 560）。
  double get _devWidth => _devDrag.value ?? previewWidthOf(widget.prefs?.previewWidth ?? _devWidthHere);

  /// 電腦上會話區放得下停靠的預覽（手機上一直是全屏）。
  bool get _devCanDock => !_mobileLayout && _devRoom != null && previewDockable(_devRoom!);

  /// 預覽現在停靠在對話右邊（照偏好、放得下）。
  bool get _devDocked => _devPort != null && _devCanDock && _devPrefer;

  /// 打開開發伺服器的預覽（狀態列、頂欄「⋯」的「预览开发服务器…」那一層、交付卡的「打开预览」）：網頁端的預覽只畫在 Tap-Code
  /// 頁面裡的框，後端擋掉直接在分頁打開（devproxy.rs 的 `embedded`），App 也畫在自己的框裡（dev_preview.dart）。
  void _openPreview(int port) {
    setState(() {
      _devPort = port;
      _devHidden = false;
    });
    if (!_devPortal.isShowing) _devPortal.show();
  }

  /// 關掉預覽（頁面不保留）。
  void _closePreview() {
    if (_devPortal.isShowing) _devPortal.hide();
    _devDrag.value = null;
    setState(() {
      _devPort = null;
      _devHidden = false;
    });
  }

  /// 收起預覽、回到對話（頁面還在）；「返回预览」再打開。
  void _hidePreview() => setState(() => _devHidden = true);
  void _returnPreview() => setState(() => _devHidden = false);

  /// 停靠或全屏（記在這台裝置的偏好，網頁端 onPrefer）。
  void _preferDock(bool dock) {
    final prefs = widget.prefs;
    setState(() {
      if (prefs != null) {
        prefs.previewDock = dock;
      } else {
        _devPreferHere = dock;
      }
    });
  }

  void _commitDevWidth(double width) {
    final prefs = widget.prefs;
    setState(() {
      if (prefs != null) {
        prefs.previewWidth = width;
      } else {
        _devWidthHere = width;
      }
    });
  }

  /// 會話區排版時量到的寬（CSS 像素）：記下來，預覽開著而停靠的判斷變了時下一格重排（這一格照上一格的判斷）。
  void _measureDevRoom(double room) {
    final before = _devRoom;
    final flips = before == null || previewDockable(room) != previewDockable(before);
    if (!flips || _devPort == null) {
      _devRoom = room;
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _devRoom != room) setState(() => _devRoom = room);
    });
  }

  /// 預覽本身（停靠與全屏是同一個，靠 [_devKey] 搬過去）。
  Widget _devViewer(int port, {required bool docked}) => DevViewer(
    key: _devKey,
    api: widget.space.api,
    port: port,
    mobile: _mobileLayout,
    hidden: _devHidden || !_current,
    dock: _mobileLayout ? null : (docked: docked, canDock: _devCanDock, onPrefer: _preferDock),
    onClose: _closePreview,
    onHide: _hidePreview,
    // 標注（會話在跑時才有）：草稿照會話與連接埠存在這台裝置，記住的專案照這台裝置的偏好。
    onFeedback: _running ? _sendDevFeedback : null,
    draftKey: devDraftKey(widget.session.id, port),
    project: widget.session.projectId,
    prefs: widget.prefs,
  );

  /// 全屏的預覽（畫在整個畫面上，連會話欄一起蓋住）；停靠著、沒在預覽或背景分頁已收起預覽時卸載。
  Widget _devOverlay(BuildContext context) {
    final port = _devPort;
    if (port == null || _devDocked || (_devHidden && !_current)) return const SizedBox.shrink();
    return Positioned.fill(child: _devViewer(port, docked: false));
  }

  /// 對話（會話這一塊）右邊停靠的預覽：會話這一塊讓出同樣的寬度（網頁端 `.session.has-dock`），對話至少留 420；收起來時寬度是
  /// 0，預覽照樣照原本的大小排好（框裡的頁面不跟著變窄）；切換至背景分頁且預覽已收起時直接卸載 WebView。
  /// [session] 取得對話區實際可用的寬度：已扣除並排右側欄，預覽停靠時再扣除預覽；對應網頁端 `.session` 的內容寬度，供 `--column` 的容器單位計算。
  Widget _withDevDock(Widget Function(double width) session) => LayoutBuilder(
    builder: (context, box) {
      final px = cssPx(context);
      final room = box.maxWidth / px;
      _measureDevRoom(room);
      final port = _devPort;
      if (port == null || !_devDocked || (_devHidden && !_current)) return session(box.maxWidth);
      final range = previewDockRange(room);
      final viewer = _devViewer(port, docked: true);
      return ValueListenableBuilder<double?>(
        valueListenable: _devDrag,
        builder: (context, dragging, _) {
          final width = previewDockWidth(_devWidth, room);
          final dock = SizedBox(
            width: width * px,
            child: Stack(
              fit: StackFit.expand,
              children: [
                viewer,
                // 左緣拖寬窄（`.resize-handle.is-right`：7 寬、線在左邊；往左拖變寬，方向鍵每次 16，雙擊回到 560）。
                if (!_devHidden)
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    width: 7 * px,
                    child: ResizeHandle(
                      label: '调整预览宽度',
                      bar: ResizeBar.left,
                      px: px,
                      value: width,
                      onStart: () => _devDrag.value = width,
                      onDrag: (dx) =>
                          _devDrag.value = ((_devDrag.value ?? width) - dx / px).clamp(range.min, range.max),
                      // 放手才存。
                      onEnd: () {
                        final next = _devDrag.value;
                        _devDrag.value = null;
                        if (next != null) _commitDevWidth(next.roundToDouble());
                      },
                      onReset: () => _commitDevWidth(previewWidthInitial),
                      onStep: (step) =>
                          _commitDevWidth((width - step * 16).clamp(range.min, range.max).roundToDouble()),
                    ),
                  ),
              ],
            ),
          );
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: session(_devHidden ? box.maxWidth : box.maxWidth - width * px)),
              if (_devHidden) Offstage(child: dock) else dock,
            ],
          );
        },
      );
    },
  );

  // ── 目標（web/src/SessionView.tsx 的 review 那一段、Goal.tsx）：各裝置共用，改了從會話快照推回來。 ──

  /// 正在送目標的請求（設定、清除、勾選）：送出中條件先按不下。
  var _goalBusy = false;

  /// 送一個目標的請求；失敗時 [fail] 有給就交給它（勾選失敗寫在上方的提示），沒給就丟出去（設定目標的面板寫在裡面）。
  Future<void> _goalDo(Future<void> Function() action, {void Function(String message)? fail}) async {
    if (mounted) setState(() => _goalBusy = true);
    try {
      await action();
    } catch (error) {
      if (fail == null) rethrow;
      if (mounted) fail('$error');
    } finally {
      if (mounted) setState(() => _goalBusy = false);
    }
  }

  /// 勾一條完成條件（你打勾才算完成）。
  void _checkCondition(String condition, bool done) => _goalDo(
    () => widget.space.api.put<Object?>(conditionPath(widget.session.id, condition), {'done': done}),
    fail: _notice,
  );

  /// 設定、修改目標；[draft] 是還沒有目標時先填好的（自動目標的「设为我的目标」）。
  void _editGoal([Goal? draft]) {
    final api = widget.space.api;
    final id = widget.session.id;
    showGoalSheet(
      context,
      goal: widget.session.goal,
      draft: draft,
      onSave: (goal) => _goalDo(() => api.put<Object?>(goalPath(id), goalBody(goal))),
      onClear: () => _goalDo(() => api.delete<Object?>(goalPath(id))),
    );
  }

  /// 「放进输入框」：把目標寫成一段話放進輸入卡（有草稿時接在後面），你看過再送。
  void _sendGoal() {
    final goal = widget.session.goal;
    if (goal == null) return;
    final text = withGoal(_draft.text, goal);
    _draft.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _focus.requestFocus();
  }

  /// 上一次算的目標與輔助證據（時間軸、git 狀態、設定的目標都沒變時沿用）。
  ({Object timeline, Object? git, Goal? manual, ({Goal goal, bool auto, GoalEvidence evidence})? view})? _goalCache;

  /// 對話上方的目標：設定的目標，沒有時是 CLI 任務清單的自動目標（logic/review.dart 的 planGoal），與旁邊的輔助證據；
  /// 都沒有時是 null。
  ({Goal goal, bool auto, GoalEvidence evidence})? _goalView(TranscriptSource feed) {
    final timeline = feed.timeline;
    final git = _git?.status;
    final manual = widget.session.goal;
    final cache = _goalCache;
    if (cache != null &&
        identical(cache.timeline, timeline) &&
        identical(cache.git, git) &&
        identical(cache.manual, manual)) {
      return cache.view;
    }
    final auto = manual == null
        ? activePlanGoal(timeline, turnTasks: cliOf(widget.session.agent)?.turnTasks ?? false)
        : null;
    final goal = manual ?? auto;
    ({Goal goal, bool auto, GoalEvidence evidence})? view;
    if (goal != null) {
      final latest = latestFinished(timeline.items);
      final result = latest == null ? null : turnResult(timeline.items, latest);
      final tasks = planTasks(timeline);
      final status = git == null ? null : GitStatus.fromJson(git);
      view = (
        goal: goal,
        auto: auto != null,
        evidence: (
          files: status != null && status.repo ? status.files.length : null,
          tests: result == null ? null : testStatus(result.tests),
          counts: result?.tests.lastOrNull?.counts,
          // 自動目標的條件就是任務，不重複。
          tasks: tasks.isNotEmpty && auto == null
              ? (done: tasks.where((task) => task.status == 'completed').length, total: tasks.length)
              : null,
        ),
      );
    }
    _goalCache = (timeline: timeline, git: git, manual: manual, view: view);
    return view;
  }

  /// 「复制为图片」寫在最上面的說明（網頁端 SessionView.tsx 的 shareMeta）：對話標題、CLI 與模型、專案、匯出的時刻。
  ExportMeta _shareMeta() {
    final session = widget.session;
    final project = widget.space.projects.where((item) => item.id == session.projectId).firstOrNull;
    final status = _feed?.timeline.status;
    final model = (status?.model ?? '').isNotEmpty || (status?.modelName ?? '').isNotEmpty ? modelLabel(status) : null;
    return ExportMeta(
      title: displayTitle(session),
      agent: agentName(session.agent),
      project: project?.name,
      model: model,
      exportedAt: clock.now().millisecondsSinceEpoch,
    );
  }

  // ── 右側欄（web/src/SessionView.tsx 的 showInspector、App.tsx 的右側欄版面） ──

  /// 右側欄這一刻要的資料。
  InspectorData _inspectorNow({required bool working}) => InspectorData(
    // 團隊模式：「团队」分頁（任务、成员、验证、分支改动），跟著團隊的資料重畫。
    team: switch (_team) {
      final team? => (context, onClose) => ListenableBuilder(
        listenable: team,
        builder: (context, _) => team.inspector(
          tab: _teamSection,
          onTab: (next) => _teamSection = next,
          onClose: onClose,
          focusVerifyJob: _teamVerifyJob,
        ),
      ),
      null => null,
    },
    space: widget.space,
    session: widget.session,
    project: widget.space.projects.where((item) => item.id == widget.session.projectId).firstOrNull,
    // 右側欄「Git」頂端同一個「來源有新版本」的提示（狀態跟輸入卡上方那一份共用）。
    gitNotice: _poolNoteShown ? _poolNote(inGit: true) : null,
    feed: _feed,
    available: _feed?.available ?? false,
    git: _git,
    working: working,
    prefs: widget.prefs,
    onMissing: widget.onMissing,
    onReference: _appendDraft,
    // 「详情」的長條圖與「定位」：跳到對話裡的那一輪（看的是終端時先切回對話）。
    onJump: _revealAt,
    onManage: widget.onManagePage,
    // 「文件」裡網頁的「标注」：會話結束了沒有輸入卡，不給。
    onAnnotateFile: _running ? (path) => unawaited(_annotateFile(path)) : null,
    shellDocked: _shellDocked,
    // 「详情」的模型、思考强度、审批模式：輸入卡上剛改、CLI 還沒回報的先照它寫（網頁端 SessionView 的 inspectorProps.override）。
    overrides: _settings.overrides,
    agyAutoStatus: _settings.agyAutoStatus,
    sessionContextWindow: _effectiveSessionContextWindow,
    models: _settings.models,
    // 「改动」裡逐行的評論整理成的一段話：放進輸入卡（有草稿時接在後面），你看過再送。會話結束了沒有輸入卡，評論留著。
    onComments: _running
        ? (text) {
            if (_draft.text.trim().isNotEmpty) {
              _appendDraft('\n$text');
            } else {
              _draft.value = TextEditingValue(
                text: text,
                selection: TextSelection.collapsed(offset: text.length),
              );
              if (!_mobileLayout) _focus.requestFocus();
            }
            return true;
          }
        : null,
    onFillComposer: (_running || _isAutoWakeable) ? _fillComposerSnippet : null,
    readOnly: _away && !_switching && _team == null,
    result: ResultActions(
      goal: widget.session.goal,
      busy: _goalBusy,
      ports: _devPorts,
      onPreview: _openPreview,
      onCheck: _checkCondition,
      onGoal: _editGoal,
      onRevise: _putInComposer,
      // 跳到對話裡那一步並展開它（網頁端的 revealStep）：看的是終端時先切回對話。
      onStep: (item, step) => _revealAt(item, step: step),
    ),
  );

  /// 接在草稿後面（前面沒有空白時補一個、後面留一個空白，網頁端 Composer 的 append）。手機上右側欄蓋著輸入卡，不搶焦點
  /// （鍵盤會從那一頁後面升起來）。
  void _appendDraft(String text) {
    final current = _draft.text;
    final glue = current.isNotEmpty && !RegExp(r'\s$').hasMatch(current) ? ' ' : '';
    final next = '$current$glue$text ';
    _draft.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    if (!_mobileLayout) _focus.requestFocus();
  }

  /// 交付卡的測試記錄要跳過去看的那一步（對話視圖聽著它）。
  final _stepTarget = ValueNotifier<StepTarget?>(null);
  var _stepSerial = 0;

  bool get _isAutoWakeable {
    final session = widget.session;
    return !_running &&
        _team == null &&
        !widget.space.isProjectUnavailable(session.projectId) &&
        !(session.reconnect != null &&
            (session.reconnect!.running ||
                session.reconnect!.done ||
                (session.reconnect!.error?.isNotEmpty ?? false))) &&
        resumes(session.agent) &&
        (session.agentSessionId ?? '').isNotEmpty &&
        (session.hibernated || (session.pinnedAt ?? 0) != 0);
  }

  /// 帶上失敗的測試繼續：放進輸入卡（有草稿時接在後面），你看過再送；手機端先關閉全屏右側欄再回填聚焦。
  void _putInComposer(String text) {
    final closingSheet = _mobileLayout && _inspectorRoute != null;
    if (closingSheet) _closeInspectorSheet();
    final current = _draft.text;
    final next = current.trim().isNotEmpty ? '$current\n$text' : text;
    _draft.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    if (closingSheet) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    } else {
      _focus.requestFocus();
    }
  }

  /// 將 CI 失敗日誌或初始化失敗片段填入輸入框（若前一次自動填入尚未改動則直接替換，否則換行附加，絕不自動送出）。
  void _fillComposerSnippet(String snippet) {
    final closingSheet = _mobileLayout && _inspectorRoute != null;
    if (closingSheet) _closeInspectorSheet();
    final next = applyAutoFilledSnippet(_draft.text, snippet, previousSnippet: _lastAutoFilledSnippet);
    _lastAutoFilledSnippet = snippet;
    _draft.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    if (closingSheet) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    } else {
      _focus.requestFocus();
    }
  }

  /// 網頁端的固定 CSS 像素：滑鼠操作時整個畫面放大 14/13，這裡乘 desktopPx；觸控照原數。
  double get _px => UiScale.touchOf(context) ? 1.0 : desktopPx;

  /// 電腦上輸入區離會話區兩邊多遠：對話視圖跟對話清單留一樣多，會話區擠窄時外緣才對得齊。
  double _dockSide(bool chat) => (chat ? 32 : 16) * _px;

  /// 電腦上右側欄開著沒有（記在這台裝置）。
  bool get _inspectorShown => widget.prefs?.inspector ?? _inspectorOpen;

  /// 團隊模式的資料：照 [SessionScreen.teamLead] 建，換了團隊或不再是統籌時收掉舊的。
  void _startTeam() {
    _team
      ?..removeListener(_teamChanged)
      ..dispose();
    _team = null;
    final setup = widget.teamLead;
    if (setup == null) return;
    _team = TeamLead(
      space: widget.space,
      setup: setup,
      draft: _draft,
      focus: _focus,
      contextOf: () => context,
      onMissing: widget.onMissing,
      // 跳到對話裡的卡片（看的是終端時先切回對話）。
      reveal: (key) {
        if (_view != StageView.chat) setState(() => _view = StageView.chat);
        _stepTarget.value = (item: key, step: '', serial: ++_stepSerial);
      },
      openInspector: _openTeam,
      onOpenFile: (path, {sessionId}) => unawaited(_openFile(path, sessionId: sessionId)),
      controlContext: () => (page: _stream.page, ownerKey: _stream.ownerKey),
      prefs: widget.prefs,
      screenSessionId: widget.session.id,
      visible: widget.visible,
    )..addListener(_teamChanged);
    // 右側欄預設打開「团队」分頁（還沒換過分頁時）。
    if (identical(_inspectorView.value, defaultView)) {
      _inspectorView.value = _inspectorView.value.patch(tab: InspectorTab.team);
    }
    if (widget.visible) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _requested());
    }
  }

  /// 輸入卡左下角：團隊模式的收件人標記接在審批模式前面；窄屏被右側按鈕壓縮時優先截短收件人標記。
  Widget? _composerLead(Widget? badge, Widget? chip) => switch ((badge, chip)) {
    (null, null) => null,
    (final one?, null) || (null, final one?) => one,
    (final a?, final b?) => Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        Flexible(child: a),
        b,
      ],
    ),
  };

  /// 團隊模式：對話上方接著「对话」「团队动态」兩個分頁，「团队动态」旁寫未讀數；伺服器有面板時另有「面板」，
  /// 原地取代對話捲動區（對話藏起來而不拆掉，切回時捲動位置照舊；輸入卡在外面，照舊留著）。不是團隊模式時照原樣。
  /// 先讓 [TeamLeadTabs] 與實際的統籌橫幅（不論 1 條或休假＋看守 2 條換行多高）依自然高度佈局，再由內層 `Expanded` 的
  /// [LayoutBuilder] 量出真實剩餘高度計算置頂待處理提醒上限，避免寫死常數在多條橫幅＋鍵盤下溢出；
  /// 外層橫幅、主體區與置頂提醒各自掛上 [ValueKey]，橫幅切換時不重建置頂提醒狀態或清掉展開卡內已輸入的文字。
  Widget _withLeaderTabs(TeamLead? team, LeaderRounds? rounds, Widget chat, {bool keyboardOpen = false}) {
    if (team == null || rounds == null) return chat;
    final dashboard = team.tab == LeaderTab.dashboard;
    final flow = team.tab == LeaderTab.flow;
    final hideChat = dashboard || flow;
    final banner = team.leaderBanner(context, activeTab: team.conversationTab);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TeamLeadTabs(
          tab: team.tab,
          unread: team.unread(rounds, loaded: _feed?.loaded ?? false),
          onSelect: team.showTab,
          dashboard: team.canDashboard,
        ),
        if (banner != null)
          Padding(
            key: const ValueKey('leader-banner-slot'),
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            child: Center(
              child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 720), child: banner),
            ),
          ),
        Expanded(
          key: const ValueKey('leader-body-slot'),
          child: LayoutBuilder(
            builder: (context, constraints) {
              // constraints.maxHeight 已精準扣除分頁列與真實統籌橫幅高度。
              final avail = constraints.maxHeight.isFinite ? constraints.maxHeight : 540.0;
              // 預留外邊距（8px）與對話區最低安全餘量；極矮時仍嚴格不超過 avail - 8，數學上杜絕 Column 溢出。
              final room = math.max(0.0, avail - 8.0);
              final pinnedMaxHeight = room <= 52.0
                  ? room
                  : math.min(room - 12.0, math.max(44.0, room * (keyboardOpen ? 0.80 : 0.65)));
              final pinnedPending = room >= 44.0
                  ? team.pinnedPendingBanner(
                      context,
                      activeTab: team.tab,
                      maxHeight: pinnedMaxHeight,
                      keyboardOpen: keyboardOpen,
                    )
                  : null;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (pinnedPending != null)
                    Padding(
                      key: const ValueKey('leader-pinned-pending-slot'),
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                      child: Center(
                        child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 720), child: pinnedPending),
                      ),
                    ),
                  Expanded(
                    // 兩邊都留在樹裡、只藏起看不到的那一邊（結構不變，切換時不拆掉對話；面板打開過之後也留著，捲動位置照舊）。
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        // Offstage 不拿掉焦點：藏起的一邊另外排除焦點，Tab 與方向鍵不會跑進看不到的對話、流程或面板。
                        // 三個分頁皆配固定 ValueKey，避免首次插入「流程」時照位置錯配而重建「面板」丟失展開與篩選狀態。
                        Offstage(
                          key: const ValueKey('leader-pane-chat'),
                          offstage: hideChat,
                          child: ExcludeFocus(
                            excluding: hideChat,
                            child: TickerMode(enabled: !hideChat, child: chat),
                          ),
                        ),
                        if (flow || (_current && team.flowOpened))
                          Offstage(
                            key: const ValueKey('leader-pane-flow'),
                            offstage: !flow,
                            child: ExcludeFocus(
                              excluding: !flow,
                              child: TickerMode(
                                enabled: flow,
                                child: team.canFlowDiagram
                                    ? TeamFlowDiagramView(
                                        controller: team.flowDiagram,
                                        mode: team.flowMode,
                                        timeline: team.timeline,
                                        teamSummary: team.summary,
                                        prefs: widget.prefs,
                                        serverId: widget.space.server.id,
                                        visible: flow && team.onScreen,
                                        scroll: team.flowScroll,
                                        leaderControlAvailable: !_away,
                                        onTakeLeaderControl: () => _switchHere(focus: false),
                                        onControlDenied: _onTeamControlDenied,
                                        onOpenSession: team.setup.onOpenSession,
                                        onOpenMember: team.openMemberById,
                                        onOpenProcess: team.openProcessBySession,
                                        onOpenTask: team.showTask,
                                        onOpenTimelineWait: team.locateWaitFromTimeline,
                                        onOpenVerify: (jobId) => _openTeam(TeamInspectorTab.verify, verifyJob: jobId),
                                        onPrefillNewRequirement: team.prefillNewRequirement,
                                        unassignedActiveTaskCount: team.unassignedActiveTaskCount,
                                        onOpenActivity: () => team.showTab(LeaderTab.team),
                                        onOpenTasksInspector: () => _openTeam(TeamInspectorTab.tasks),
                                      )
                                    : TeamFlowView(
                                        controller: team.flow,
                                        timeline: team.timeline,
                                        serverId: widget.space.server.id,
                                        visible: flow && team.onScreen,
                                        scroll: team.flowScroll,
                                        prefs: widget.prefs,
                                        teamPendingCount: team.pendingCount,
                                        teamPendingItems: team.pendingItems(),
                                        leaderControlAvailable: !_away,
                                        onTakeLeaderControl: () => _switchHere(focus: false),
                                        onControlDenied: _onTeamControlDenied,
                                        onOpenTeamPending: team.showPending,
                                        onAskLeader: team.askLeaderFromFlow,
                                        onLocateWait: team.locateWaitFromFlow,
                                        onLocate: team.locateFromFlow,
                                        onOpenMember: team.openMemberById,
                                        onOpenTask: team.showTask,
                                        onOpenProcess: team.openProcessBySession,
                                        onOpenTimelineWait: team.locateWaitFromTimeline,
                                        onOpenTimelineVerify: (jobId) =>
                                            _openTeam(TeamInspectorTab.verify, verifyJob: jobId),
                                        onOpenUpdate: widget.onSettings == null
                                            ? null
                                            : () => widget.onSettings!(SectionId.update),
                                      ),
                              ),
                            ),
                          ),
                        if (dashboard || (_current && team.dashboardOpened))
                          Offstage(
                            key: const ValueKey('leader-pane-dashboard'),
                            offstage: !dashboard,
                            child: ExcludeFocus(
                              excluding: !dashboard,
                              child: TickerMode(
                                enabled: dashboard,
                                child: TeamDashboardView(
                                  controller: team.dashboard,
                                  // 切到別的會話（Offstage 留著）或 App 進背景時也算不在畫面上，不讀不輪詢（文件 2.2，A4）。
                                  visible: dashboard && team.onScreen,
                                  pending: team.pendingCount,
                                  pendingParts: team.pendingParts,
                                  team: team.summary,
                                  verify: team.controller.verify,
                                  onOpenTask: team.showTask,
                                  onRetryTask: (id) => unawaited(team.ops.retryTask(id)),
                                  onOpenPending: team.showPending,
                                  onOpenMember: team.showMember,
                                  memberCli: (id) =>
                                      widget.space.sessions.where((item) => item.id == id).firstOrNull?.cli,
                                  scroll: team.dashboardScroll,
                                  memberName: team.memberName,
                                  statsOnly: team.canFlowDiagram,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  /// 對話最下面：統籌自己的「在等你」卡片；團隊模式時上面接著還沒處理的成員審批與暫停任務。
  Widget? _footerWith(Widget? card, TeamLead? team) {
    final pending = team?.pending(context) ?? const <Widget>[];
    // 卡片往外多出它自己的內距：命令與說明跟對話的正文同一條左緣。
    final own = card == null
        ? null
        : Padding(
            padding: EdgeInsets.only(top: 4 * cssPx(context)),
            child: Outset.sides(chatOutset(context), child: card),
          );
    if (pending.isEmpty) return own == null ? null : KeyboardLift(child: own);
    return KeyboardLift(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 14, children: [...pending, ?own]),
    );
  }

  /// 團隊模式：右側欄「团队」分頁現在看哪一段、要展開的驗證。
  var _teamSection = TeamInspectorTab.tasks;
  String? _teamVerifyJob;

  /// 團隊模式：打開右側欄的「团队」分頁到那一段（手機推入右側欄那一頁）；`verifyJob` 是要展開的驗證。
  void _openTeam(TeamInspectorTab tab, {String? verifyJob}) {
    final team = _team;
    if (team == null) return;
    final controller = team.controller;
    if (tab == TeamInspectorTab.changes && controller.changes == null && !controller.loadingChanges) {
      unawaited(controller.loadChanges());
    }
    if (tab == TeamInspectorTab.verify && controller.verify == null && !controller.loadingVerify) {
      unawaited(controller.loadVerify());
    }
    setState(() {
      _teamSection = tab;
      _teamVerifyJob = verifyJob;
    });
    _showInspector((view) => view.patch(tab: InspectorTab.team));
  }

  /// 團隊模式的送出：給統籌的 `/` 命令與 CLI 的選單命令照舊直接送進統籌的 CLI，其他經團隊的發送接口（收件人、喚醒、排隊）。
  /// 僅在 CLI 空閒、佇列未被失敗項目擋住且直接送給統籌（`queued == false`）時於對話末尾立即顯示「已发送」暫時氣泡；
  /// 排隊中的訊息留在輸入卡上方的待發送清單。
  Future<bool> _sendTeam(String text, bool enter, {bool queued = false}) async {
    final team = _team!;
    if (team.toLeader(text) && text.trimLeft().startsWith('/')) {
      // 給統籌的命令：送出後回到「对话」看它的回應；送不出去時不換分頁。
      final sent = await _send(text, enter);
      if (sent && mounted) team.asked();
      return sent;
    }
    _notice('');
    if (queued) _leaderSentCheck = null;
    final trimmed = text.trim();
    final shouldTrack =
        enter &&
        !queued &&
        !_lastWorking &&
        !_lastAsking &&
        !_queueBlocked &&
        team.toLeader(text) &&
        trimmed.isNotEmpty &&
        !trimmed.startsWith('/');
    final wireText = team.formatOutgoingText(text);
    final beforeIds = shouldTrack ? {for (final item in widget.session.queue) item.id} : const <String>{};
    final pendingId = shouldTrack ? _steers.addSent(wireText, _feed?.timeline.items ?? const []) : null;
    if (pendingId != null) {
      _leaderSentCheck = (id: pendingId, beforeIds: beforeIds);
    }
    final sent = await team.send(
      wireText,
      page: _stream.page,
      ownerKey: _stream.ownerKey,
      wasMine: _stream.mine,
      onReclaimControl: _stream.reclaimAfterDenial,
      formatControlDeniedMessage: _formatControlDenial,
      onControlDenied: _onTeamControlDenied,
    );
    if (!sent && pendingId != null && mounted) {
      _steers.remove(pendingId);
      if (_leaderSentCheck?.id == pendingId) _leaderSentCheck = null;
    }
    if (sent) {
      _rememberSent(trimmed);
      if (mounted) _dropQueuedSentIfBusy();
    }
    return sent;
  }

  String _formatControlDenial(String raw) =>
      sanitizeControlDenialMessage(raw, knownSingleDevice: _stream.knownSingleDevice);

  void _onHttpControlDenied(ApiError error) => _onTeamControlDenied(error);

  /// 送給統籌或佇列時後端回報輸入權不在這台：同步本機交接狀態並保留草稿；已確認場上只有這一台裝置時不顯示「另一台设备」，
  /// 並在串流已斷線或久未收到訊框時發起探測以同步最新輸入權與裝置清單。
  void _onTeamControlDenied(ApiError error) {
    if (!mounted) return;
    final singleDevice = _stream.knownSingleDevice;
    final reserved = !singleDevice && error.message.contains('保留');
    final unclaimed = singleDevice || error.message.contains('尚未取得');
    setState(() {
      _switching = false;
      _stream
        ..acquiring = false
        ..mine = false
        ..reserved = reserved
        ..occupied = !unclaimed;
    });
    _stream.probeIfStale(streamProbeTimeout);
  }

  set _inspectorShown(bool open) {
    if (widget.prefs case final prefs?) {
      prefs.inspector = open;
    } else {
      _inspectorOpen = open;
    }
    if (mounted) setState(() {});
  }

  /// 打開右側欄並換到某個分頁、範圍（對話裡的「改动」「交付」、狀態列的改動、頂欄的按鈕）：手機推入那一頁，電腦打開右邊
  /// 那一欄。
  void _showInspector([InspectorView Function(InspectorView view)? patch]) {
    if (patch != null) _inspectorView.value = patch(_inspectorView.value);
    if (!_mobileLayout) {
      _inspectorShown = true;
      return;
    }
    if (_inspectorRoute != null) return;
    _openInspectorSheet();
  }

  InspectorRoute _openInspectorSheet({double? start, double gestureVelocity = 0, double? gestureExtent}) {
    final data = _inspectorData ??= ValueNotifier(_inspectorNow(working: _lastWorking));
    final route = showInspectorSheet(
      context,
      data: data,
      view: _inspectorView,
      start: start,
      gestureVelocity: gestureVelocity,
      gestureExtent: gestureExtent,
    );
    _inspectorRoute = route;
    route.popped.whenComplete(() {
      if (identical(_inspectorRoute, route)) _inspectorRoute = null;
    });
    return route;
  }

  void _closeInspectorSheet() {
    final route = _inspectorRoute;
    if (route == null) return;
    _inspectorRoute = null;
    if (route.isActive) route.navigator?.removeRoute(route);
  }

  /// 上一次畫的時候 CLI 在不在工作（推入右側欄那一刻先用它）。
  var _lastWorking = false;

  /// 上一次畫的時候 CLI 在等你回應（分叉、回到某一輪之前照它判斷）。
  var _lastAsking = false;

  /// 會話底下開的終端放在對話下面嗎（電腦版、設定的「开的终端」選了「对话下面」；沒有對話視圖的 CLI 本身就是終端，不放）。
  bool get _shellDocked =>
      shellDocked(ViewPrefs.of(context).shellDock, mobile: _mobileLayout) && hasTranscript(widget.session.agent);

  /// 對話下面的終端面板開著沒有（記在這台裝置，沒有偏好時記在這裡）。
  var _dockOpenHere = true;
  bool get _shellDockOpen => _shellDocked && (widget.prefs?.shellDockOpen ?? _dockOpenHere);
  set _shellDockOpen(bool open) {
    if (widget.prefs case final prefs?) {
      prefs.shellDockOpen = open;
    } else {
      _dockOpenHere = open;
    }
    if (mounted) setState(() {});
  }

  /// 拖動上緣時的高（CSS 像素）；放手才存。
  double? _dockDragging;

  /// 打開會話旁的終端（狀態列「更多」的项目动作開了或找到它的終端）：電腦上放在對話下面時打開那個面板，不然是右側欄
  /// （手機的一頁）的「终端」。
  void _showShells() {
    if (_shellDocked) {
      _shellDockOpen = true;
    } else {
      _showInspector((view) => view.patch(tab: InspectorTab.terminal));
    }
  }

  /// 對話與輸入區下面接著終端面板（[ShellDock]），上緣的把手一半伸到接縫上面，畫在兩者上層。
  Widget _withShellDock(Widget content) {
    if (!_shellDockOpen) return content;
    return LayoutBuilder(
      builder: (context, box) {
        final px = _px;
        final space = box.maxHeight / px;
        final saved = shellDockHeight(widget.prefs?.shellDockHeight, space);
        final height = _dockDragging ?? saved;
        final prefs = widget.prefs;
        return Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: content),
                ShellDock(
                  space: widget.space,
                  session: widget.session,
                  height: height,
                  onClose: () => _shellDockOpen = false,
                  fontSize: prefs?.terminalFontSize(touch: UiScale.touchOf(context)) ?? 13,
                  onFontSize: prefs == null ? null : (size) => setState(() => prefs.terminalFontSizeValue = size),
                ),
              ],
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: (height - 4) * px,
              height: 8 * px,
              child: ShellDockHandle(
                height: height,
                space: space,
                onStart: () => setState(() => _dockDragging = height),
                onDrag: (next) => setState(() => _dockDragging = next),
                onEnd: () {
                  final next = _dockDragging;
                  setState(() => _dockDragging = null);
                  if (next != null && next != saved) prefs?.shellDockHeight = next;
                },
                onHeight: (next) => setState(() => prefs?.shellDockHeight = next),
              ),
            ),
          ],
        );
      },
    );
  }

  /// 電腦上右側欄現在是並排、浮層還是收著；剛收起、卡片正在滑出去的是哪一種（滑完才拆掉內容，見 inspector_layout.dart）。
  PanelMode? _panelMode;
  PanelMode? _panelLeaving;
  Timer? _panelTimer;

  /// 织线開著時，對話裡每輪工作那條帶子的染色：邊是這個 CLI 的顏色。
  WeaveDyes? _weave(BuildContext context) {
    if (!ViewPrefs.weaveOf(context)) return null;
    final theme = TapTheme.of(context), brand = cliOf(widget.session.agent)?.pixelAccent?.$1 ?? theme.colors.brand;
    return WeaveDyes(dark: theme.dark, brand: brand.toARGB32() & 0xFFFFFF, small: true);
  }

  /// 會話區（頂欄以下）加上電腦的右側欄：對話區還留得下 560 時並排，不夠寬時浮在對話上面（點外面收起）。收起時這一欄當場
  /// 收回、對話一次變寬，卡片照原來的大小浮在對話右邊滑出去（150 毫秒）。[pet] 畫在對話上面、浮層底下（網頁端浮層的
  /// 遮罩與卡片蓋住輸入卡上的寵物）。
  Widget _withInspector(Widget content, InspectorData data, {Widget? pet}) => LayoutBuilder(
    builder: (context, box) {
      final room = box.maxWidth / desktopPx;
      final viewport = MediaQuery.sizeOf(context).width / desktopPx;
      // 網頁端照視窗寬減掉開著的會話欄判斷（會話欄收起時不扣那一排）。
      final docked = inspectorDocked(
        room: widget.prefs?.sidebar == false ? viewport : room,
        width: widget.prefs?.inspectorWidth ?? 320,
      );
      final mode = !_mobileLayout && _inspectorShown ? (docked ? PanelMode.docked : PanelMode.floating) : null;
      if (mode != _panelMode) {
        final leaving = leavingAfter(mode, _panelMode, reduced: MediaQuery.disableAnimationsOf(context));
        _panelMode = mode;
        _panelLeaving = leaving;
        _panelTimer?.cancel();
        if (leaving != null) {
          _panelTimer = Timer(const Duration(milliseconds: 150), () {
            if (mounted) setState(() => _panelLeaving = null);
          });
        }
      }
      final leaving = mode == null ? _panelLeaving : null;
      // 右側欄自己一組（Tab 走完對話這一組才進來）；收起中的那一份（滑出去的 150 毫秒）不在 Tab 的順序裡。
      final panel = mode != null || leaving != null
          ? FocusTraversalGroup(
              key: const ValueKey('inspector'),
              child: ExcludeFocus(
                excluding: leaving != null,
                child: InspectorPanel(
                  data: data,
                  view: _inspectorView,
                  room: room,
                  viewport: viewport,
                  floating: (mode ?? leaving) == PanelMode.floating,
                  leaving: leaving != null,
                  onClose: () => _inspectorShown = false,
                ),
              ),
            )
          : null;
      final c = TapTheme.colorsOf(context);
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                // `--column` 的 78cqi 取扣除右側欄與預覽後的內容寬，避免對話變窄時仍沿用整個會話區的欄寬。對話這一塊自己一組：
                // Tab 走完對話與輸入卡才進右側欄（照畫面上的位置排會跟右側欄的列交錯）。
                FocusTraversalGroup(
                  child: _withDevDock(
                    (width) => ChatColumn(
                      width: chatColumn(
                        width,
                        ViewPrefs.of(context).chatWidth,
                        px: UiScale.touchOf(context) ? 1 : desktopPx,
                      ),
                      child: _withShellDock(content),
                    ),
                  ),
                ),
                if (pet != null) Positioned(left: 0, top: 0, child: pet),
                if (mode == PanelMode.floating)
                  // 遮罩：淺色暖黑 0.16、深色黑色 0.4（`.inspector-scrim`）。
                  Positioned.fill(
                    child: ExcludeSemantics(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _inspectorShown = false,
                        child: ColoredBox(
                          color: TapTheme.of(context).dark ? const Color(0x66000000) : const Color(0x29141413),
                        ),
                      ),
                    ),
                  ),
                if (panel != null && mode != PanelMode.docked)
                  Positioned(
                    top: 0,
                    right: 0,
                    bottom: 0,
                    child: mode == PanelMode.floating
                        ? RouteBackScope(
                            active: true,
                            onPop: () => _inspectorShown = false,
                            child: CallbackShortcuts(
                              bindings: {
                                const SingleActivator(LogicalKeyboardKey.escape): () => _inspectorShown = false,
                              },
                              // 自己不在 Tab 的順序裡（只是讓 Esc 收得起）。
                              child: Focus(autofocus: true, skipTraversal: true, child: panel),
                            ),
                          )
                        : panel,
                  ),
              ],
            ),
          ),
          if (panel != null && mode == PanelMode.docked)
            // 提醒小卡讓出並排的右側欄（網頁端 `.main > .toasts` 的 right 加上 --insp-col）。
            ToastAvoid(
              active: _current,
              child: ColoredBox(color: c.bg, child: panel),
            ),
        ],
      );
    },
  );

  /// 手機：從螢幕右緣（24 以內）往左拉出右側欄，跟著手指走；拉過三分之一或快速一甩就打開，不然收回。一開始上下移動較多
  /// 就當成捲動；判定為往左拉之後底下的對話、終端不再上下捲（[SwipeLock]）。拉的途中那一頁畫在會話畫面裡（[_edgeReveal]），
  /// 放手才推入：推入一頁時 Navigator 會取消按著的手指。
  Widget _edgeSwipe(Widget child) => NotificationListener<Notification>(
    onNotification: _scrollYield.note,
    child: Listener(
      onPointerDown: (event) {
        _edgeTouches.add(event.pointer);
        if (_edgeTouches.length > 1) {
          _edgeEnd(cancel: true);
          return;
        }
        final width = context.size?.width ?? MediaQuery.sizeOf(context).width;
        // 避開未排除的 Android 系統右緣返回手勢區；在已註冊 200dp 手勢排除帶內允許直接從最右緣（dx=width）起滑，
        // 並於 Android 工作區啟用正文橫滑時允許從正文任意非捲動／非輸入處水平左滑拉出右側欄。
        final scale = UiScale.scaleOf(context);
        final gestureInsets = MediaQuery.systemGestureInsetsOf(context);
        final gestureRight = gestureInsets.right / scale;
        final gestureLeft = gestureInsets.left / scale;
        final rightOuter = width - gestureRight;
        final rightInner = rightOuter - 28;
        final dxPos = event.localPosition.dx;
        final bezelAllowed = AndroidGestureExclusionScope.allowsRightBezelAt(context, event.position.dy);
        final inRightEdge = bezelAllowed
            ? (dxPos >= rightInner && dxPos <= width)
            : (dxPos >= rightInner && dxPos <= rightOuter);
        final bodyAllowed =
            AndroidGestureExclusionScope.bodySwipeEnabledOf(context) &&
            (event.kind == PointerDeviceKind.touch || event.kind == PointerDeviceKind.stylus);
        final inBody = !inRightEdge && bodyAllowed && dxPos > gestureLeft + 24 && dxPos < rightInner;
        if (!_mobileLayout || _inspectorRoute != null || (_edgeReveal.value == null && !inRightEdge && !inBody)) {
          return;
        }
        // 寬表格、程式碼塊、橫向圖片列等可左滑區塊、文字輸入框或已宣告 SwipeYield 的區塊優先取得橫滑手勢。
        final box = context.findRenderObject();
        if (_edgeReveal.value == null &&
            (SwipeYield.claimed(event.pointer) ||
                _scrollYield.under(event.position, event.viewId, box) ||
                (inBody && (contextMenuOpen || hitsTextInput(event.position, event.viewId, box))))) {
          return;
        }
        _edgeMotion++;
        _edgeBack?.stop();
        _edge = (
          start: event.localPosition,
          initial: _edgeReveal.value ?? 0,
          pointer: event.pointer,
          velocity: VelocityTracker.withKind(event.kind)..addPosition(event.timeStamp, event.localPosition),
          fromBody: inBody && _edgeReveal.value == null,
        );
        _edgeDx = 0;
        _edgeMoveAt = event.timeStamp;
        _edgeLock.down(event);
      },
      onPointerMove: (event) {
        final edge = _edge;
        if (edge == null || event.pointer != edge.pointer) return;
        if (_edgeReveal.value == null && SwipeYield.claimed(edge.pointer)) {
          _edge = null;
          _edgeLock.release();
          return;
        }
        final width = math.min(context.size?.width ?? MediaQuery.sizeOf(context).width, 460.0);
        final dx = edge.start.dx - event.localPosition.dx;
        final dy = event.localPosition.dy - edge.start.dy;
        edge.velocity.addPosition(event.timeStamp, event.localPosition);
        _edgeMoveAt = event.timeStamp;
        if (_edgeReveal.value == null) {
          // 縱向拖動優先交給輪次軌（TurnTicks）與捲動，明確水平左滑才優先開右側欄。
          if ((dy.abs() >= 8 && dy.abs() >= dx.abs()) || dx < -6) {
            _edge = null;
            _edgeLock.release();
            return;
          }
          final minDx = edge.fromBody ? 14.0 : 10.0;
          final slope = edge.fromBody ? 1.8 : 1.5;
          if (dx < minDx || dx <= dy.abs() * slope) return;
          // 別的手勢先接手了（長按跳轉點之後拖動）：這一劃不拉出。
          if (!_edgeLock.claim()) {
            _edge = null;
            _edgeLock.release();
            return;
          }
          FocusManager.instance.primaryFocus?.unfocus();
        } else {
          // 回彈的途中又按住：已經跟著手指，第一次移動就鎖住方向。
          _edgeLock.claim();
        }
        _edgeDx = (edge.initial * width + dx).clamp(0, width);
        _edgeReveal.value = _edgeDx / width;
      },
      onPointerUp: (event) {
        _edgeTouches.remove(event.pointer);
        final edge = _edge;
        if (edge == null || event.pointer != edge.pointer) return;
        _edgeEnd(releasedAt: event.timeStamp);
      },
      onPointerCancel: (event) {
        _edgeTouches.remove(event.pointer);
        if (event.pointer == _edge?.pointer) _edgeEnd(cancel: true);
      },
      child: child,
    ),
  );

  /// 從右緣拉出、還沒放手時拉出的比例（0 到 1）；沒在拉是 null。
  final _edgeReveal = ValueNotifier<double?>(null);
  AnimationController? _edgeBack;

  void _edgeEnd({bool cancel = false, Duration? releasedAt}) {
    _edgeLock.release();
    final edge = _edge;
    _edge = null;
    final fraction = _edgeReveal.value;
    if (edge == null || fraction == null) return;
    final width = math.min(context.size?.width ?? MediaQuery.sizeOf(context).width, 460.0);
    final speed = -panelReleaseVelocity(edge.velocity, releasedAt: releasedAt ?? _edgeMoveAt, lastMoveAt: _edgeMoveAt);
    if (!cancel && (speed.abs() >= 400 ? speed > 0 : _edgeDx > width / 3)) {
      // 打開：推入那一頁，從手指放開的位置接著滑到定位。
      _openInspectorSheet(start: fraction, gestureVelocity: speed / width, gestureExtent: width);
      WidgetsBinding.instance.addPostFrameCallback((_) => _edgeReveal.value = null);
      return;
    }
    // 回彈延續放手位置與速度；不重跑一條從靜止加速到末端硬停的曲線。
    final back = _edgeBack ??= AnimationController(vsync: this);
    final motion = ++_edgeMotion;
    back.value = fraction;
    void step() => _edgeReveal.value = back.value;
    back.addListener(step);
    back
        .animateWith(panelSimulation(start: fraction, end: 0, velocity: cancel ? 0 : speed / width, extent: width))
        .whenCompleteOrCancel(() {
          back.removeListener(step);
          if (mounted && motion == _edgeMotion) _edgeReveal.value = null;
        });
  }

  GitMenus _statusGitMenus(GitItemLook look) => GitMenus(
    space: widget.space,
    session: widget.session.id,
    runner: _statusGitRunner,
    working: _lastWorking,
    agent: widget.session.agent,
    onChanges: ({bool compose = false}) => _showInspector(
      (view) => view.patch(
        tab: InspectorTab.changes,
        scope: ChangeScope.git,
        diff: null,
        compose: compose ? view.compose + 1 : null,
      ),
    ),
    onCommit: (hash) => _showInspector((view) => view.patch(tab: InspectorTab.git, commit: hash, commitFile: null)),
    onOpenPullRequest: () =>
        _showInspector((view) => view.patch(tab: InspectorTab.git, commit: null, commitFile: null)),
    prefs: widget.prefs,
    context: () => context,
    look: look,
  );

  /// 輸入卡下面的狀態列：分支直接開 Git，工作目錄和檔案放進「更多」。
  Widget _statusRow(Session session, Project? project, bool away, {({int cols, int rows})? size}) {
    // 團隊模式不蓋「切换到这台」（一般訊息經團隊的發送接口），狀態列也不照輸入權鎖住：分支、改動、動作、插件經後端的接口，
    // 不寫進 CLI；會送命令進 CLI 的（上下文的「查看明细」）點了說明原因。
    final locked = away && _team == null;
    final space = widget.space;
    final feed = _feed;
    // 重新讀取、切回會話時這一份還沒回來：沿用上一次確定的，分支不閃成資料夾。
    final rawGit = _git?.known;
    final git = rawGit == null ? null : GitStatus.fromJson(rawGit);
    final workPath = sessionWorkPath(session.worktree, project?.path, session.directory);
    final machine = space.machine.value;
    final today = (space.usageToday.value?['totals'] as Map?)?['today'];
    final cost = today is Map && today['costUsd'] is num ? (today['costUsd'] as num).toDouble() : null;
    final windows = pacesOf(space.quota.value);
    final status = feed == null ? null : (feed.available ? feed.timeline.status : feed.defaults);
    final devices = _stream.devices.map((device) => device.device).toSet().length;
    final fresh = feed == null ? null : freshStatusLine(feed.statusLine);
    final effectiveContextWindow = _effectiveSessionContextWindow;
    final detail = feed == null
        ? null
        : contextDetailFor(
            line: fresh,
            status: status,
            staleLine: feed.statusLine,
            sessionContextWindow: effectiveContextWindow,
            models: _settings.models,
          );
    final nativeWindow = feed == null
        ? null
        : nativeContextWindow(
            line: fresh,
            status: status,
            staleLine: feed.statusLine,
            sessionContextWindow: effectiveContextWindow,
            models: _settings.models,
          );
    void toggle(StatusPart part) {
      final opening = _statusOpen != part;
      setState(() => _statusOpen = opening ? part : null);
      if (opening && part == StatusPart.pool) {
        _ensurePoolLocalGitLoaded(refresh: true);
      }
    }

    // 輸入換到另一台：開著的插件小框收起（網頁端 PluginsMenu 的 locked）。
    if (locked && _statusOpen == StatusPart.plugins) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _statusOpen == StatusPart.plugins) setState(() => _statusOpen = null);
      });
    }
    // 看終端時排隊中的訊息、⚡ 待插入與待送團隊通知／任務：狀態列一顆小膠囊（有個人項目時寫「排队 N 条」並計入待插入、排除已轉為
    // 待插入的同一則；僅有自動來源時依種類寫「团队通知／团队任务／团队消息 N 条」），直接鍵入時照樣看得到。全部清空或切回對話後收起。
    final queueInfo = () {
      if (!_terminalShown || !_running || !tracksState(session.agent)) return null;
      final inserts = _steers.inserts;
      final userItems = terminalUserQueue(session.queue, inserts);
      final teamItems = teamQueue(session.queue);
      final mineCount = userItems.length + inserts.length;
      if (mineCount == 0 && teamItems.isEmpty) return null;
      final failed = userItems.any((item) => item.state == 'failed') || teamItems.any((item) => item.state == 'failed');
      return (
        label: mineCount > 0 ? '排队 $mineCount 条' : teamQueueChipLabel(teamItems),
        failed: failed,
        steerOnly: userItems.isEmpty && inserts.isNotEmpty,
      );
    }();
    if (queueInfo == null && _statusOpen == StatusPart.queue) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _statusOpen == StatusPart.queue) setState(() => _statusOpen = null);
      });
    }
    // 跟輸入卡之間隔 2 是狀態列自己的上外距（`.session-status` 的 margin-top；以前這裡另外又隔了 2）。
    // 擠的時候收進「更多」的（電腦上的設備、插件與本机；手機本來就在「更多」裡）。
    final folded = _statusFolded;
    final foldDevices = _mobileLayout || folded.contains(StatusPart.devices);
    final foldPlugins = _mobileLayout || folded.contains(StatusPart.plugins);
    TeamStatusItems teamItems(TeamLead team, TeamStatusSection section) => TeamStatusItems(
      section: section,
      lead: team,
      open: _statusOpen == StatusPart.team,
      onToggle: () => toggle(StatusPart.team),
      onClose: () => setState(() => _statusOpen = null),
      // 成員的審批與暫停的任務在「团队动态」最下面。
      onPending: team.showPending,
    );
    final poolSync = _currentPoolSync;
    return StatusRow(
      pool: poolSync == null
          ? null
          : PoolSyncChip(sync: poolSync, open: _statusOpen == StatusPart.pool, onTap: () => toggle(StatusPart.pool)),
      team: switch (_team) {
        final team? => (
          live: teamItems(team, TeamStatusSection.live),
          extra: teamItems(team, TeamStatusSection.extra),
          pending: teamItems(team, TeamStatusSection.pending),
        ),
        null => null,
      },
      onFold: (parts) {
        // 收起的那一顆開著小框時一起收起（不留一個找不到按鈕的小框）。
        setState(() {
          _statusFolded = parts;
          if (parts.contains(_statusOpen) && _statusOpen != StatusPart.team) _statusOpen = null;
        });
      },
      git: git,
      projectName: session.directory == null ? project?.name : basename(session.directory!),
      projectPath: workPath,
      // 手機上專案動作、設備、開發伺服器收進「更多」；電腦上各自一顆（改動後面的「▷ 动作」與 `:5173`、右邊的設備鈕）。
      more: StatusMoreInfo(
        files: true,
        directory: widget.onManagePage != null,
        ports: _mobileLayout ? [for (final item in _devPorts) item.port] : const [],
        hidden: _mobileLayout && _devPort != null && _devHidden ? _devPort : null,
        devices: _mobileLayout ? devices : 0,
        actions: _mobileLayout && !isShell(session.agent),
        // 本機的插件清單（網頁端的 usePluginSummary）：手機在「更多」裡，電腦是右邊的插件按鈕。
        plugins: _mobileLayout ? pluginSummary(PluginHost.shared.store) : null,
      ),
      plugins: _mobileLayout ? null : pluginSummary(PluginHost.shared.store),
      onPlugins: () => toggle(StatusPart.plugins),
      actions: !_mobileLayout && !isShell(session.agent),
      onActions: () => toggle(StatusPart.actions),
      // 電腦版的開發伺服器（網頁端 SessionView 狀態列的 `.status-dev`）：收起的預覽寫「返回预览」。
      dev: _mobileLayout || (_devPorts.isEmpty && !(_devPort != null && _devHidden))
          ? null
          : DevPortChip(
              ports: _devPorts,
              hidden: _devPort != null && _devHidden ? _devPort : null,
              onOpen: _openPreview,
              onReturn: _returnPreview,
            ),
      devices: _mobileLayout || devices == 0
          ? null
          : switch (deviceSummary(_stream.devices, _stream.selfId)) {
              final summary => (
                machines: summary.machines,
                summary: '${summary.machines} 台设备连接此会话${summary.typing.isNotEmpty ? '，${summary.typing}' : ''}',
              ),
            },
      onDevices: () => toggle(StatusPart.devices),
      overview: feed != null
          ? OverviewInfo.session(
              agent: session.agent,
              windows: windows,
              line: feed.statusLine,
              status: status,
              model: _options?.model,
              sessions: space.sessions,
              costUsd: cost,
              extraLimits: cpaQuotaPlugin.value ? cpaPoolLimits(_cpa?.snapshot) : const [],
            )
          : OverviewInfo.shared(windows: windows, sessions: space.sessions, costUsd: cost),
      machine: machine == null ? null : MachineSummary.fromJson(machine),
      machineLabel: _machineLabel,
      contextDetail: detail,
      away: locked,
      open: _statusOpen,
      size: size,
      direct: _direct,
      modifiers: _modifiers,
      onLeaveDirect: _leaveDirect,
      onFolder: () => toggle(StatusPart.folder),
      onBranch: _mobileLayout && git != null ? () => _openBranchSheet(git, readOnly: locked) : null,
      queue: queueInfo,
      onQueue: () => toggle(StatusPart.queue),
      branchMenu: !_mobileLayout && git != null
          ? (anchor) => DropMenu(
              up: true,
              back: '分支',
              maxWidth: 300,
              maxHeight: 520,
              anchor: anchor,
              builder: (context, levels) => SizedBox(
                width: 290 * _px,
                child: BranchMenu(
                  menus: _statusGitMenus(GitItemLook.menu),
                  levels: levels,
                  status: git,
                  sheet: false,
                  readOnly: locked,
                ),
              ),
            )
          : null,
      // 入口寫的是改了幾行：直接進「改动」（其他入口照記住的分頁，第一次是详情）。
      onChanges: () => _showInspector((view) => view.patch(tab: InspectorTab.changes)),
      // 同時做的幾個方案之一：「方案 A」打開比较方案（工作區給，它有會話清單與切換）。
      compare: widget.session.compare,
      onCompare: switch (widget.session.compare) {
        final compare? when widget.onCompare != null => () => widget.onCompare!(compare.id),
        _ => null,
      },
      onMore: () => toggle(StatusPart.more),
      onOverview: () => toggle(StatusPart.overview),
      onMachine: () => toggle(StatusPart.machine),
      onContext: () => toggle(StatusPart.context),
      // 點得開的小框從那顆按鈕上方冒出（狀態列的 StatusPopover）。
      wrap: (part, button) => switch (part) {
        StatusPart.pool when _poolReplica != null && poolSync != null => StatusPopover(
          name: '共享同步',
          width: 320,
          flush: true,
          open: _statusOpen == part,
          onClose: () => setState(() => _statusOpen = null),
          builder: (context, close) {
            final ownerProjectId = widget.session.ownerProjectId;
            final ownerSpace = _isLocalOwnerView ? widget.localSpace : null;
            final ownerProject = ownerSpace == null || ownerProjectId == null
                ? null
                : ownerSpace.projects.where((p) => p.id == ownerProjectId).firstOrNull;
            final localSession = ownerSpace == null || ownerProjectId == null
                ? null
                : poolLocalProjectSession(ownerProjectId, ownerSpace.sessions);
            final localGitSummary = PoolLocalGitSummary.tryParse(_poolLocalGitFeed?.status);
            final shareId = _poolLocalShare?.id ?? widget.session.poolShareId;
            final shareName = _poolLocalShare?.name ?? ownerProject?.name ?? '';
            final canCheckoutLocal =
                ownerSpace != null &&
                shareId != null &&
                shareId.isNotEmpty &&
                poolCanShowSourceCheckout(
                  localOwner: _isLocalOwnerView,
                  capabilityEnabled: ownerSpace.capabilities['kernelPoolSourceCheckout'] == true,
                  localDirectWritable: (ownerSpace.relay == null || ownerSpace.relay!.isEmpty) && _poolLocalWritable,
                  localShare: _poolLocalShare,
                  localGit: localGitSummary,
                  replica: _poolReplica!,
                );
            final runningLocalTitles = ownerSpace == null || ownerProjectId == null
                ? const <String>[]
                : poolRunningLocalProjectSessionTitles(ownerProjectId, ownerSpace.sessions);
            return PoolSyncPopoverPanel(
              replica: _poolReplica!,
              sync: poolSync,
              localOwner: _isLocalOwnerView,
              localShare: _poolLocalShare,
              localGit: localGitSummary,
              localProjectPath: ownerProject?.path,
              replicaServerName: widget.space.remote?.name,
              hasLocalSession: localSession != null,
              runningLocalSessionTitles: runningLocalTitles,
              onLoadLocalBranches: canCheckoutLocal ? () => PoolApi(ownerSpace.api).listShareBranches(shareId) : null,
              onCheckoutLocalBranch: canCheckoutLocal
                  ? (branch, {required confirm}) async {
                      final result = await PoolApi(ownerSpace.api)
                          .checkoutShareBranch(shareId, branch: branch, confirm: confirm);
                      if (mounted) {
                        showToast(
                          this.context,
                          result.message.isNotEmpty ? result.message : '本机已切换到 ${result.branch} 分支',
                          success: true,
                        );
                        _ensurePoolLocalGitLoaded(refresh: true);
                        unawaited(_loadPoolSync(_currentSessionWorkPath, force: true));
                      }
                      return result;
                    }
                  : null,
              onCheckoutErrorWhenClosed: canCheckoutLocal
                  ? (err) {
                      if (!mounted) return;
                      final msg = (err is ApiError ? err.message : '$err').trim();
                      showToast(this.context, msg.isNotEmpty ? msg : '切换本机分支失败', close: '关闭提示');
                      _ensurePoolLocalGitLoaded(refresh: true);
                      unawaited(_loadPoolSync(_currentSessionWorkPath, force: true));
                    }
                  : null,
              onOpenLocalSession:
                  _isLocalOwnerView &&
                      ((localSession != null && widget.onSelect != null) ||
                          (localSession == null && widget.onNewLocalProjectSession != null))
                  ? () {
                      close();
                      if (localSession != null) {
                        widget.onSelect?.call(localSession.id);
                      } else {
                        widget.onNewLocalProjectSession?.call();
                      }
                    }
                  : null,
              onOpenLocalShareDetail:
                  _isLocalOwnerView && widget.onOpenPoolShare != null && shareId != null && shareId.isNotEmpty
                  ? () {
                      close();
                      widget.onOpenPoolShare!(shareId, shareName);
                    }
                  : null,
              rechecking: _poolRechecking,
              refreshing: _poolRefreshing,
              feedback: _poolFeedback,
              error: _poolError,
              onRecheckPush: () => unawaited(_recheckPoolPushes()),
              onRefreshStatus: () {
                unawaited(_loadPoolSync(_currentSessionWorkPath, force: true, showFeedback: true));
                _ensurePoolLocalGitLoaded(refresh: true);
              },
              onUpdate: _poolCanUpdate ? () => unawaited(_updatePoolReplica()) : null,
              updating: _poolUpdating,
              onPush: _poolCanPush ? () => unawaited(_pushPoolReplica()) : null,
              pushing: _poolPushing,
              pushOffline: _poolPushOffline,
              onCancelQueued: _proxyServerId == null && _poolWritable && _poolReplica?.queuedPush != null
                  ? () => unawaited(_cancelQueuedPush())
                  : null,
              onSwitchBranch: _poolCanSwitch
                  ? () => unawaited(_switchPoolReplicaBranch(poolSync.switchTargetBranch!))
                  : null,
              switching: _poolSwitching,
              onResolveLocalConflict:
                  _poolLocalShare != null && _poolLocalShare!.isBlocked && _poolLocalShare!.blockedTx != null
                  ? () {
                      close();
                      _openLocalConflictResolution();
                    }
                  : null,
              onOpenDetail: widget.onOpenPoolReplica == null || _isRelayedPoolSession
                  ? null
                  : () {
                      close();
                      widget.onOpenPoolReplica!(_poolReplica!.id);
                    },
            );
          },
          child: button,
        ),
        StatusPart.queue => StatusPopover(
          name: '排队',
          width: 320,
          open: _statusOpen == part,
          onClose: () => setState(() => _statusOpen = null),
          builder: (context, close) => TerminalQueueList(
            queue: session.queue,
            inserts: _steers.inserts,
            working: session.cli?.state == 'busy',
            waiting: session.cli?.state == 'waiting',
            busy: _queueBusy,
            onSteer: (item) => _queueAction(item, 'send'),
            onOpenChat: hasTranscript(session.agent)
                ? () {
                    close();
                    setState(() => _view = StageView.chat);
                  }
                : null,
          ),
          child: button,
        ),
        StatusPart.folder => StatusPopover(
          name: '工作目录',
          open: _statusOpen == part,
          onClose: () => setState(() => _statusOpen = null),
          builder: (context, close) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const PopHead('当前工作目录'),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 2, 8, 8),
                child: Text(
                  workPath ?? '',
                  style: TapText.mono(11.1429, height: 16.7143, color: TapTheme.colorsOf(context).fg),
                ),
              ),
              if (workPath != null)
                PopAction(
                  icon: TapIcon.copy,
                  label: '复制路径',
                  first: true,
                  onTap: () {
                    close();
                    unawaited(Clipboard.setData(ClipboardData(text: workPath)));
                  },
                ),
            ],
          ),
          child: button,
        ),
        StatusPart.context when detail != null => StatusPopover(
          name: '上下文',
          width: 304,
          flush: true,
          open: _statusOpen == part,
          onClose: () => setState(() => _statusOpen = null),
          builder: (context, close) => ContextPanel(
            detail: detail,
            agent: session.agent,
            sessionContextWindow: effectiveContextWindow,
            nativeWindow: nativeWindow,
            updatingLimit: _updatingContextWindow,
            limitDisabled: _contextWindowLimitDisabled,
            onSetContextWindow: (value) => unawaited(_setContextWindow(value)),
            // 團隊模式不鎖狀態列：輸入在另一台時「查看明细」照樣點得到，點了說明要先切換到這台（它會送命令進 CLI）。
            canAct: (_stream.mine || _team != null) && _online && _running,
            readOnly: locked,
            onCompact: () {
              close();
              final current = _draft.text.trim();
              if (current.isEmpty) {
                // 把 /compact 放進輸入卡，讓你補上要保留的重點再送出。
                _draft.value = const TextEditingValue(text: '/compact ', selection: TextSelection.collapsed(offset: 9));
                _focus.requestFocus();
                return;
              }
              if (current.startsWith('/compact')) {
                _focus.requestFocus();
                return;
              }
              // 輸入框已有草稿時絕不覆蓋；可輸入時提供一鍵直接壓縮。
              showToast(
                context,
                '已保留当前草稿',
                note: _canInput ? '未覆盖草稿，可直接触发压缩上下文' : '输入框中已有未发送草稿，未覆盖',
                action: _canInput ? (label: '直接压缩', run: () => unawaited(_send('/compact', true))) : null,
                close: '关闭提示',
              );
            },
            onDetails: () {
              close();
              if (!_stream.mine) {
                // 別台握著或保留著輸入權時，設備列表裡才有「切换到这台输入」；輸入權空著時那顆按鈕不在，直接替這台
                // 取得輸入權。
                if (_stream.occupied || _stream.reserved) {
                  _notice('输入在另一台设备上。查看明细会向 ${agentName(session.agent)} 发送命令，请先在设备列表中选择「切换到这台输入」。');
                } else {
                  _switchHere(focus: false);
                  _notice('查看明细会向 ${agentName(session.agent)} 发送命令。正在为本机取得输入，取得后请再次点击「查看明细」。');
                }
                return;
              }
              final command = cliOf(session.agent)?.context?.command;
              if (command != null) unawaited(_send(command, true));
            },
          ),
          child: button,
        ),
        StatusPart.overview => StatusPopover(
          name: '整体状况',
          width: cpaQuotaPlugin.value && (_cpa?.snapshot?.active ?? false) ? 420 : 308,
          flush: true,
          open: _statusOpen == part,
          onClose: () => setState(() => _statusOpen = null),
          builder: (context, close) => OverviewPanel(
            space: space,
            agent: feed != null ? session.agent : null,
            limits: feed == null
                ? const []
                : currentLimits(
                    mergeLimits(
                      limitsOf(freshStatusLine(feed.statusLine), status),
                      agentLimits(windows, session.agent),
                    ),
                  ),
            windows: windows,
            sessions: space.sessions,
            costUsd: cost,
            onSelect: (id) {
              close();
              widget.onSelect?.call(id);
            },
            onUsage: () {
              close();
              final open = widget.onUsage;
              open == null ? widget.onMissing('用量统计') : open();
            },
          ),
          child: button,
        ),
        StatusPart.machine when machine != null => StatusPopover(
          name: _machineLabel,
          width: 280,
          flush: true,
          open: _statusOpen == part,
          onClose: () => setState(() => _statusOpen = null),
          builder: (context, close) => MachinePanel(
            label: _machineLabel,
            machine: MachineSummary.fromJson(machine),
            onDetail: () {
              close();
              widget.onMissing('各会话的占用');
            },
            onClientDetail: () {
              close();
              unawaited(showClientMemorySheet(context));
            },
          ),
          child: button,
        ),
        StatusPart.more => StatusPopover(
          name: '更多状态',
          width: 320,
          open: _statusOpen == part,
          onClose: () => setState(() => _statusOpen = null),
          builder: (context, close) => MorePanel(
            directory: workPath,
            onDirectory: widget.onManagePage == null ? null : () => widget.onManagePage!('directory'),
            onFiles: () => _showInspector((view) => view.patch(tab: InspectorTab.files, file: null)),
            devices: foldDevices ? _stream.devices : const [],
            self: _stream.selfId,
            mine: _stream.mine,
            reserved: _stream.reserved,
            // 輸入在另一台（還沒按「切换到这台」）：預覽與插件點不到。
            locked: locked,
            ports: _mobileLayout ? [for (final item in _devPorts) item.port] : const [],
            onPort: _openPreview,
            // 預覽收起來了：只有一列「返回预览」。
            hidden: _mobileLayout && _devPort != null && _devHidden ? _devPort : null,
            onReturn: _returnPreview,
            // 項目動作（tap-code.json）：點了在會話旁的終端跑。終端會話本身就是 shell，不另開終端，沒有這一列。會話旁的
            // 終端（右側欄、手機的面板）還沒做，先提示；「编辑动作…」打開「项目动作」（actions_sheet.dart）。
            actions: !_mobileLayout || isShell(session.agent)
                ? null
                : (
                    space: space,
                    session: session.id,
                    onTerminal: () {
                      close();
                      _showShells();
                    },
                    onEdit: () {
                      close();
                      unawaited(
                        showActionsSheet(
                          context,
                          api: space.api,
                          sessionId: session.id,
                          projectId: session.projectId,
                          worktreeSetup: space.capabilities['worktreeSetup'] == true,
                          hasWorktree: liveWorktree(session) != null,
                        ),
                      );
                    },
                  ),
            onSwitch: () {
              close();
              _switchHere();
            },
            onKick: (id) => _stream.action({'type': 'kick', 'id': id}),
            plugins: foldPlugins ? PluginHost.shared.store : null,
            addons: _addons,
            onPlugins: widget.onSettings == null ? null : () => widget.onSettings!(SectionId.plugins),
            machine: folded.contains(StatusPart.machine) && machine != null
                ? (
                    label: _machineLabel,
                    machine: MachineSummary.fromJson(machine),
                    onDetail: () => widget.onMissing('各会话的占用'),
                  )
                : null,
            onClose: close,
            onMissing: (name) {
              close();
              widget.onMissing(name);
            },
          ),
          child: button,
        ),
        // 電腦版的「▷ 动作」：在旁邊列出這個專案的動作（22rem 寬）。
        StatusPart.actions => StatusPopover(
          name: '项目动作',
          // 22rem（電腦上根字號 14：308）。
          width: 308,
          menu: true,
          open: _statusOpen == part,
          onClose: () => setState(() => _statusOpen = null),
          // `.git-menu-body` 四周留 4。
          builder: (context, close) => Padding(
            padding: EdgeInsets.all(4 * _px),
            child: ActionsPanel(
              actions: (
                space: space,
                session: session.id,
                onTerminal: () {
                  close();
                  _showShells();
                },
                onEdit: () {
                  close();
                  unawaited(
                    showActionsSheet(
                      context,
                      api: space.api,
                      sessionId: session.id,
                      projectId: session.projectId,
                      worktreeSetup: space.capabilities['worktreeSetup'] == true,
                      hasWorktree: liveWorktree(session) != null,
                    ),
                  );
                },
              ),
              onClose: close,
            ),
          ),
          child: button,
        ),
        // 電腦版的插件按鈕（PluginsMenu.tsx 的 `.plugin-menu`：272u 寬）：裝好的插件一個一列，直接啟用或停用。
        StatusPart.plugins when PluginHost.shared.store != null => StatusPopover(
          name: '插件',
          open: _statusOpen == part,
          onClose: () => setState(() => _statusOpen = null),
          builder: (context, close) => PluginMenuList(
            store: PluginHost.shared.store!,
            addons: _addons,
            head: '插件 · 手机和电脑共用',
            locked: locked,
            onManage: () {
              close();
              final open = widget.onSettings;
              open == null ? widget.onMissing('插件') : open(SectionId.plugins);
            },
          ),
          child: button,
        ),
        // 電腦版的設備鈕（`.status-pop.is-devices`：340u 寬）。
        StatusPart.devices => StatusPopover(
          name: '设备',
          width: 340,
          open: _statusOpen == part,
          onClose: () => setState(() => _statusOpen = null),
          builder: (context, close) => DevicesPanel(
            devices: _stream.devices,
            self: _stream.selfId,
            mine: _stream.mine,
            reserved: _stream.reserved,
            onSwitch: () {
              close();
              _switchHere();
            },
            onKick: (id) => _stream.action({'type': 'kick', 'id': id}),
          ),
          child: button,
        ),
        _ => button,
      },
    );
  }

  /// 終端畫面整塊：同一個 [_termKey]，切過去時捲動位置與閱讀版都留著。網頁端的 `.session .term-card`：直接鍵入時鍵盤
  /// 打開，主題的底跟著上移（[KeyboardLift]）。對話頁不露出終端（CLI 在等你時一律用卡片上的選項）。
  Widget _terminalStage({required bool touch, required bool canInput}) => KeyboardLift(
    child: TerminalStage(
      key: _termKey,
      terminal: terminal,
      size: _stream.size,
      fontSize: widget.prefs?.terminalFontSize(touch: touch) ?? (touch ? 12 : 13),
      agent: widget.session.agent,
      // 為了完整回放自己重新接上的那一下照樣算能輸入（鍵盤不收起）。
      mine: canInput || (_direct && _stream.reclaiming),
      direct: _direct,
      connecting: _stream.link == StreamLink.connecting,
      focusNode: _termFocus,
      hasOlder: _terminalTier < 2 && _stream.hasOlder,
      loadingOlder: _loadingOlderTerminal || _preload.busy,
      onLoadOlder: _loadFullTerminal,
      // 終端的大小只照 PTY（後端的 size）：還沒收到時不照這台塞得下的大小改，串流等大小到了才交回放（api/stream.dart），
      // 回放照 PTY 的寬度解析。
      onFit: (cols, rows) {
        if (_fit?.cols == cols && _fit?.rows == rows) return;
        _fit = (cols: cols, rows: rows);
        _syncTerminal();
      },
      onReader: (reading) {
        if (reading != _reading) setState(() => _reading = reading);
      },
      onInput: _terminalInput,
      onCopyOutput: _copySheet,
      onPinch: (size) => setState(() => widget.prefs?.terminalFontSizeValue = size),
      // 滑鼠點終端：直接鍵入，焦點放進終端（對話下半部露出的小終端也是，點到別處就回到輸入卡）。
      onDirect: () {
        if (_direct) return;
        setState(() {
          _composing = false;
          _direct = true;
        });
        _termFocus.requestFocus();
      },
    ),
  );

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final session = widget.session;
    final project = widget.space.projects.where((item) => item.id == session.projectId).firstOrNull;
    final chat = hasTranscript(session.agent);
    _mobileLayout = UiScale.mobileOf(context);
    final touch = UiScale.touchOf(context);
    // 畫完再跟後端對一次終端畫面的約定（回報大小、補完整的回放、焦點回報）。
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncTerminal());
    final running = _running;
    final online = _online;
    final canInput = _stream.mine && online && running;
    final away = _away && !_switching;
    // 團隊模式：只有收件人是統籌時才照統籌的輸入權鎖定並蓋上「切换到这台」；@ 一般成員時可直接輸入發送。
    // 焦點編輯 @成员 草稿時中途刪掉前綴不立即反鎖，待失焦或清空後再恢復鎖定。
    final team = _team;
    final toLeader = team == null || team.toLeader();
    if (team == null || !away || !_focus.hasFocus || _draft.text.isEmpty) {
      _teamEditingMember = false;
    } else if (!toLeader) {
      _teamEditingMember = true;
    }
    final inputAway = away && toLeader && !_teamEditingMember;
    final blocked = _stream.kicked
        ? '这个页面已断开，按上面的「重新连接」接回来'
        : !online
        ? '正在连接…'
        : !running
        ? '会话已结束'
        : '';
    // CLI 自己的狀態最準（後端每秒推送）；對話紀錄與終端輸出的判斷等對話視圖、終端做好再接上。
    final cli = session.cli;
    // 執行內核負責這個 CLI 的權限確認與提問：它沒建卡（已收場、認不出、改到終端裡選之後）時，頁面讀到的同一個面板
    // 不接手成可以按的卡片（那條路由頁面自己按鍵，沒有防偽、寫入設定的確認與 Ctrl+G 的提示），只寫在等你、給「在终端里选」。
    // 換模型、信任資料夾這類選單照舊接手。
    // 以會話所在那台的 `/info` 為主、會話快照的 `cli.screenApprovals` 為補充（快照只在 CLI 狀態已知時才帶）。
    final screenOwned = screenApprovalsOwned(
      capabilities: widget.space.capabilities,
      cli: cliOf(session.agent),
      session: cli?.screenApprovals ?? false,
    );
    // 頁面自己接手的審批、提問面板，在執行內核接管時只是同一個等你的另一份讀法：接手之後後端說過在等你、現在又不等了（選了
    // 之後 CLI 接著工作、終端一直在輸出，頁面一時還讀得到舊面板），就放掉接手的選單，卡片與「在等你选择」一起收起。後端從頭到尾
    // 沒說等你的面板（後端讀不出的提問）照舊算在等你，留著「在终端中处理」的退路。
    final handedOffMenu =
        screenOwned && (_settings.adopted?.kind == MenuKind.approval || _settings.adopted?.kind == MenuKind.question);
    // 接手的選單原地換成另一個面板（答完 A 立刻出現 B）時重新算：B 是後端讀不出的提問時仍留著退路。
    final adoptKey = switch (_settings.cliMenu.state) {
      final MenuOpen open when handedOffMenu => menuKey(open.menu),
      _ => null,
    };
    if (adoptKey != _adoptKey) {
      _adoptKey = adoptKey;
      _adoptSawWait = false;
    }
    if (handedOffMenu && cli?.state == 'waiting') _adoptSawWait = true;
    final handedOffStale = handedOffMenu && _adoptSawWait && cli != null && cli.state != 'waiting';
    final cliWaiting = running && (cli?.state == 'waiting' || (!handedOffStale && _settings.adopted != null));
    // 卡片上剛答過的那一次等你：CLI 還寫著在等你的那一兩秒當成在工作（選完 CLI 自己的選單的不算），不顯示在等你。同一次等你
    // 換成另一個讀得出選項的面板（多步面板的下一步）時不算。
    final resuming =
        !nextPanelAfterAnswer(_answeredWait, _stream.screen) &&
        resumingAfterAnswer(_answeredWait, cliWaiting, cli?.since);
    // 沒有 CLI 的狀態時看對話紀錄寫的。
    final working = cli != null
        ? cli.state == 'busy' || workingAfterAnswer(_answeredWait, resuming)
        : _cliStatus == 'busy';
    final queueable = running && tracksState(session.agent);
    // ⚡ 送進 CLI 的這一輪結束 8 秒後還沒出現的拿掉；送出後留在 CLI 輸入框裡的，CLI 在工作、在等你選擇或會話停了就不再追。
    _steers.state(working: working, running: running);
    _unsent.state(working: working, waiting: cli?.state == 'waiting', running: running);
    final unsentShown = _unsent.shown && !working && cli?.state != 'waiting' && running;
    final asking = _pending != null || (cliWaiting && !resuming);
    // 現在看的是對話（「在终端里选」之後看的是終端畫面）。
    final chatView = chat && _view == StageView.chat;
    // 團隊模式：「对话」是統籌的每一輪（含處理通知的那幾輪），「团队动态」只有卡片；兩個分頁共用同一個
    // 工作膠囊與目前命令小卡。看「团队动态」時統籌正在做的那一輪在「对话」：膠囊上簡短標示「对话」，點擊後切過去並定位到最新。
    final rounds = team != null && _feed != null ? team.rounds(_feed!.timeline.items) : null;
    // 看「面板」時對話照舊留著（藏起來、捲動位置不變），用的是切過去之前那一份。
    final leaderTab = team?.conversationTab ?? LeaderTab.chat;
    final liveInChat = team != null && leaderTab == LeaderTab.team;
    final elsewhere = _elsewhere(team, _feed);
    // 壓縮可能先於新一輪紀錄，不能等待後端忙閒欄位變成 busy 才顯示。
    final compacting = chatView && online && running && !asking && _compacting;
    // 統籌頁的團隊工作膠囊：統籌這一輪停下（不在工作、不在等子代理、不在壓縮）時，團隊還有事在進行就顯示；統籌
    // 工作中照舊是「工作中」膠囊。照「后台在跑」的條件：統籌在等你批准、回答時讓給等你的卡片；會話已結束不顯示。
    // 也要連線中：斷線時團隊的推送一起停了，膠囊會停在過時的狀態（重新連上後照最新的摘要再顯示）。
    // 「团队动态」頂部的概況列已寫幾人正在執行：沒有批次、只寫人數的膠囊在那裡不放。
    final teamPill =
        team != null && running && online && !asking && !working && cli?.state != 'background' && !compacting
        ? team.pillState
        : null;
    final shownTeamPill = liveInChat && teamPill?.title == null ? null : teamPill;
    // CLI 在等你：經 hook 交來的請求、提問，或只有終端提醒（啟動時的選擇畫面寫出是哪一種）。
    final approval = running ? session.approval : null;
    final startup = cliWaiting ? cli?.prompt : null;
    // CLI 自己開的選單（換模型時的確認…）：對話視圖裡 CLI 在等你、沒有經 hook 交來的卡片時接手，列在卡片上；
    // 卡片到了就讓給卡片（只收起，不按任何鍵）。讀了一陣子還讀不到（unreadable）時卡片寫「未能识别选项」、給「在终端中处理」，
    // 對話頁不嵌入終端畫面，保持對話模式操作專注，需要終端時由使用者明確切換至終端分頁。
    final ownCard = approval != null || startup == 'trust' || startup == 'hooks';
    final waitingInChat = chatView && running && asking && !ownCard;
    _settings.waiting(waitingInChat);
    // 先改好等不等你再放掉（放掉時若還算在等你，讀取會立刻把畫面上殘留的舊面板再接手回來）；過期的面板另記下，終端一直輸出
    // 時同一個面板不再被原生選單的監看接回（[SessionOptions.releaseStale]）。
    if (_settings.adopted != null) {
      if (handedOffStale) {
        _settings.releaseStale();
      } else if (ownCard) {
        _settings.cliMenu.release();
      }
    }
    // 等你的寬限（agy 的確認狀態比終端面板早到、啟動時的登入檢查）：還沒有卡片時先不顯示「终端里有选项在等你选择」，
    // 寬限過了（後端不再帶、或本機算的上限到了）才顯示。狀態、角標與推送照舊。執行內核已經送來讀得出選項的畫面時（例如命令卡
    // 按「查看完整命令」換成預覽頁）卡片已經有內容，不必等。
    final readableScreen =
        screenOwned && widget.space.capabilities['screenKeys'] == true && _stream.screen?.choices != null;
    final graceHold = _holdWaitGrace(
      approval == null && startup == null && _pending == null && cliWaiting && !readableScreen
          ? cli?.waitGraceSince
          : null,
    );
    final adoptedMenu = _settings.adopted;
    final handedOff =
        screenOwned &&
        adoptedMenu != null &&
        (adoptedMenu.kind == MenuKind.approval || adoptedMenu.kind == MenuKind.question);
    // 執行內核給得出等待區域（`capabilities.screenKeys`）：agy 等你時一律在卡片上處理——讀得出選項（`screen.choices`，
    // `capabilities.screenChoices`）時列成選項按鈕，讀不出時寫「未能识别选项」、給「在终端中处理」。
    final screenKeys = screenOwned && widget.space.capabilities['screenKeys'] == true;
    // 畫面原文只經這個會話自己的串流送（會話清單只帶指紋與代數，見後端 sessions.rs 的 `screen_message`）。
    final screenWait = screenKeys && cliWaiting ? _stream.screen : null;
    final terminalShown = _terminalShown;
    // 換到對話畫面時回到輸入卡；電腦在終端畫面：拿得到輸入權就直接鍵入（按了
    // 「返回输入框」的除外）。
    if (_direct && !terminalShown) _direct = false;
    // 只給眼前的會話：保持掛載、藏起來的會話（Offstage 不拿掉焦點）重畫時拿到輸入權，焦點會被看不到的終端搶走，⌘1 這類
    // 快捷鍵與打的字都進到那裡（避免切換離終端會話後該終端又把焦點搶回去）。
    if (!chatView && !touch && canInput && !_composing && !_direct && widget.visible) {
      _direct = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _direct && widget.visible && !_focus.hasFocus) _termFocus.requestFocus();
      });
    }
    // 電腦上打開會話、第一次真正能輸入時，焦點放進輸入卡，直接打字（網頁端 SessionView.tsx 的
    // `autoFocus={visible && !touch && canInput}`，Composer 只聚焦一次；觸控的裝置不自動聚焦，免得鍵盤蓋住輸出）。
    // 直接鍵入時輸入卡藏著、上面蓋著別的頁面時，網頁端聚焦不了，這一次照樣算用掉（之後按「返回输入框」才回到輸入卡）。
    if (!_autoFocused && widget.visible && !touch && canInput) {
      _autoFocused = true;
      if (!_direct) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _direct || !widget.visible || !_canInput) return;
          if (ModalRoute.of(context)?.isCurrent ?? true) _focus.requestFocus();
        });
      }
    }
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final armed = _modifiers.ctrl || _modifiers.alt;
    // 鍵帽（觸控的裝置）：能輸入時在終端畫面一直顯示，輸入字中或手機軟鍵盤升起且聚焦輸入框時收起消除四層疊羅漢，
    // 直接鍵入、黏著修飾鍵、CLI 在等你時一定顯示；對話畫面只在直接鍵入時。
    // 設定的「显示终端按键」（網頁端的 prefs.keybar，沒設過時觸控裝置才顯示）。
    final hideKeysForInput = _typing || (_mobileLayout && _composerFocused && keyboard > 0);
    final showKeys =
        !_secretCardOpen &&
        ViewPrefs.of(context).keybar &&
        canInput &&
        (chatView ? _direct : (_direct || armed || asking || !hideKeysForInput));
    final waitingText =
        _pending?.message ??
        switch (startup) {
          'trust' => '要你确认是否信任这个文件夹',
          'hooks' => '要你确认是否信任新的 hook',
          'choice' => '启动时有个选项在等你选',
          _ => '终端里有选项在等你选择',
        };
    final card = running && (approval != null || (asking && !graceHold))
        ? WaitingCard(
            // 終端畫面審批的卡片不跟著請求的 ID 重建：換了 ID、下一題接著來時不閃一下，輸入框也不重新聚焦；
            // 跟著請求的狀態（說明欄、寫入設定的確認、提問的作答）各自照 ID 或畫面指紋重設。其他 CLI 照舊一個請求一張卡。
            key: ValueKey(screenOwned || (approval?.screen ?? false) ? 'waiting:screen' : 'waiting:${approval?.id}'),
            agent: session.agent,
            approval: approval,
            message: approval == null ? waitingText : null,
            startup: startup,
            startupPath: sessionWorkPath(session.worktree, project?.path, session.directory),
            approving: _cardApproving(approval),
            notice: _failureNotice(approval),
            trusting: _trusting,
            onDecide: _decide,
            onTrust: startup == null ? null : () => _trust(startup),
            // 改到終端裡選（信任資料夾、信任 hook、CLI 的選單、讀不到的選單，提問前的說明「到终端查看」）：接手的選單
            // 留著，回到對話照樣列在卡片上。
            onTerminal: _showTerminal,
            // 沒有經 hook 交來的請求時，寫出 CLI 正在做的那一步。
            open: approval == null ? _feed?.timeline.open : null,
            terminalOnly: handedOff && screenWait == null,
            screen: screenWait,
            onScreenChoose: screenWait == null ? null : _screenChoose,
            // 還在讀 CLI 的選單（[menuWait] 之內）：卡片先寫「正在读取选项…」，讀不到才寫「未能识别选项」。
            menuReading: _settings.reading,
            // 輸入權在其他設備上（被別台佔著）才停用鍵帽；沒有人佔著時頁面會自己取得輸入權。
            screenInputHere: _stream.mine || !_stream.occupied,
            onScreenTakeInput: !_stream.mine && _stream.occupied && online && running
                ? () => _switchHere(focus: false)
                : null,
            menu: switch (handedOff ? null : adoptedMenu) {
              final menu? => WaitingMenu(
                title: menu.title,
                subtitle: menu.subtitle,
                detail: menu.detail,
                detailKind: menu.detailKind,
                kind: menu.kind,
                multiSelect: menu.multiSelect,
                skippable: menu.skippable,
                textInput: menu.textInput,
                items: menu.items,
                busy: menu.busy,
                error: menu.error,
              ),
              null => null,
            },
            onMenuPick: _settings.pickAdopted,
            onMenuToggle: _settings.toggleAdopted,
            onMenuSubmit: _settings.submitAdopted,
            onMenuWriteIn: _settings.writeInAdopted,
            onMenuSkip: _settings.skipAdopted,
            onAllowPrefixRules: session.agent == 'agy' && !screenOwned ? _allowAgyPrefixRules : null,
            askLead: _askLeadCard(session, approval),
            // CLI 交來的提問前說明照回覆的樣子畫（網頁端 AskLead 的 Markdown）；從終端讀的照舊是純文字。
            markdown: (text) => _markdown(text, _leadImage()),
            // 「其他」與「拒绝并说明」的欄位跟輸入卡一樣接上插件（繁體轉換），照這個會話的 CLI 與 ID。
            fieldAddons: (controller, focus) => [
              for (final plugin in composerPlugins)
                plugin(
                  ComposerContext(
                    agent: session.agent,
                    controller: controller,
                    focusNode: focus,
                    sessionId: session.id,
                    api: widget.space.api,
                    onMissing: widget.onMissing,
                    field: true,
                  ),
                ),
            ],
          )
        : null;
    // 沒有卡片（不在等你、會話結束了）：不必再讀提問前的說明。
    if (card == null) _stopLead();
    final options = _options;
    final safeBottom = MediaQuery.viewPaddingOf(context).bottom;
    final notice = _stream.notice;
    // 終端較早的輸出沒有保留：只在看終端時提示，對話不受影響（讀的是 CLI 自己的紀錄；網頁端 SessionView 的 gap）。
    final gapShown = _stream.gap > 0 && _terminalInView;
    // 像素寵物（輸入卡上緣）照這個動：連線中一閃一閃，等你回應時揮手、頭上問號，工作中推工作膠囊，只剩後台命令
    // 在跑時靠著「后台在跑」膠囊。在另一台被斷開的不算連線中（它不會自己重連）。輸入卡上面
    // 接著提示時不蹲（會被擋住，網頁端 `.dock:has(> .dock-note)`）。
    final petMood = !online && !_stream.kicked && running
        ? PetMood.connecting
        : asking
        ? PetMood.asking
        : working || waitingBackgroundAgents(cli)
        ? PetMood.working
        : onlyBackgroundShells(cli) || shownTeamPill != null
        ? PetMood.background
        : PetMood.idle;
    // 重新連接的提示（Agent 的設定改了、CLI 更新了，這個會話還在用舊的）：忽略過的那一次不再提示。
    final reconnectDismissed = _reconnectDismissed;
    final autoWakeable = _isAutoWakeable;
    if (!running ||
        team != null ||
        (session.teamId?.isNotEmpty ?? false) ||
        (_feed != null && _feed!.timeline.items.isNotEmpty) ||
        _steers.steers.isNotEmpty) {
      _latchedInitialPrompt = null;
    } else if (_latchedInitialPrompt == null && (cli == null || cli.state != 'busy')) {
      final firstQueued = userQueue(session.queue).firstOrNull;
      if (firstQueued != null && firstQueued.state != 'failed' && firstQueued.text.trim().isNotEmpty) {
        _latchedInitialPrompt = _formatSessionQueuedText(firstQueued.text).trim();
      }
    }
    final pendingInitialPrompt = _latchedInitialPrompt;
    final startupWaitingPrompt = pendingInitialPrompt != null && running && (startup != null || asking)
        ? (startup ?? 'choice')
        : null;
    final wtSetupKey = '${session.id}:${session.worktree?.setupState}:${session.worktree?.setupError}';
    final wtSetupShown = worktreeSetupNoteShown(
      session,
      capabilityEnabled: widget.space.capabilities['worktreeSetup'] == true,
      dismissed: _dismissedWorktreeSetup.contains(wtSetupKey),
    );
    final terminalNoticeShown = running && !_terminalInView && _terminalNotice != null && _terminalNotice!.isNotEmpty;
    final docked =
        compacting ||
        autoWakeable ||
        unsentShown ||
        terminalNoticeShown ||
        notice.isNotEmpty ||
        gapShown ||
        (asking && _stream.mine && !chatView) ||
        (running && reconnectShown(session, dismissed: reconnectDismissed)) ||
        wtSetupShown ||
        _poolNoteShown ||
        _poolUnpushedBarShown;
    // 團隊切換至純數據「面板」分頁時對話視圖處於 Offstage：手機端同時隱藏底部輸入卡，電腦端保留輸入卡；
    // 兩種寬度下「面板」分頁皆不把 Offstage 內的工作小卡算作可見，避免派工／子代理被吸收或寵物與圓角錯位。
    final inDashboard = chatView && team != null && team.tab == LeaderTab.dashboard;
    final inFlow = chatView && team != null && team.tab == LeaderTab.flow;
    final mobilePlanGate = (_mobileLayout && chatView && team != null) ? team.mobilePlanGate : null;
    final hideComposer = _mobileLayout && (inDashboard || mobilePlanGate != null);
    final mobileWebKeyboardUp = kIsWeb && MediaQuery.sizeOf(context).height < 640;
    final hideComposerForSecret = _mobileLayout && _secretCardOpen && (keyboard > 0 || mobileWebKeyboardUp);
    final allOnline = online && !_eventsOffline;
    final linkPillShown = _stream.kicked || (_grace && !allOnline);
    final offlineStashable = running && !online && !_stream.kicked;
    // 輸入卡上方的工作小卡（對話視圖算、畫在對話的最下面，見 work_dock.dart）：在不在照同一組狀態算。接在輸入卡上（輸入卡上面
    // 沒有提示且展開態下沒有派工／子代理小卡隔在中間）時輸入區上面不留白、輸入卡上面兩角變直角，像素寵物蹲在小卡上。
    final waitingAgents = running && waitingBackgroundAgents(cli);
    _dockInputs = (
      chat: chatView && !inDashboard && !inFlow,
      running: running,
      working: working,
      waiting: waitingAgents,
      pending: asking,
    );
    _dockShown = _dockShownFor(_feed);
    // 從這個會話派出去的任务或正在運行的子代理（輸入卡上方那張清單，網頁端 `.dispatch-dock`）。
    final dispatchedSessions = (!isShell(session.agent) && !hideComposer)
        ? dispatchedFrom(widget.space.sessions, session.id, session.id)
        : const <Session>[];
    final activeSubagents = (!isShell(session.agent) && !hideComposer && _feed != null)
        ? _dockSubagents.sync(_feed!.subagents, clock.now().millisecondsSinceEpoch)
        : const <Subagent>[];
    final asideCount = dispatchedSessions.where((item) => item.aside).length;
    final dispatchSummary = WorkDockDispatchSummary(
      tasks: dispatchedSessions.length - asideCount,
      asides: asideCount,
      subagents: activeSubagents.length,
      runningSubagents: activeSubagents.where((agent) => agent.state == SubagentState.running).length,
    );
    final hasDispatchedTasks = dispatchedSessions.isNotEmpty;
    final hasSubagentDock = activeSubagents.isNotEmpty;
    final dispatching = dispatchSummary.isNotEmpty;
    // 手機預設收合為單行、電腦預設展開；收合態下若工作小卡存在，子代理與派工濃縮進單行摘要列、暫不渲染下方 DispatchDock。
    final workAreaCollapsed = _workAreaCollapsed ?? _mobileLayout;
    final absorbDispatchIntoWorkDock = _dockShown && !hideComposer && workAreaCollapsed && dispatching;
    final dispatchShown = dispatching && !absorbDispatchIntoWorkDock;
    final workDockFloats = docked || dispatchShown;
    final dockAttached = _dockShown && !workDockFloats && !hideComposer;
    // 只要工作小卡存在且沒有提示橫幅（docked），即使展開態下方另顯示子代理／派工小卡，寵物仍蹲在最上方工作小卡上緣推膠囊，不夾在卡片之間。
    final workDockCanPerch = _dockShown && !docked && !hideComposer;
    // 像素寵物蹲在哪裡（網頁端的 .composer-perch、.tasks-perch、.keybar-perch 哪一個顯示）：輸入卡上面接著提示時都不蹲；
    // 工作小卡顯示時優先蹲在工作小卡上緣；有派出去的任务且無工作小卡時不蹲（會蓋住最後一列）；僅有子代理小卡時改蹲在子代理小卡上緣
    // （避免子代理運行中且工作小卡不在時寵物與小幫手整隻消失）；有鍵帽時蹲在鍵帽上，不然蹲在輸入卡上；直接鍵入又沒有
    // 鍵帽時輸入卡藏起來了，沒有地方蹲。
    final perch = petPerch(
      noted: docked || _secretCardOpen,
      dockAttached: workDockCanPerch && !_secretCardOpen,
      dispatching: hasDispatchedTasks && !absorbDispatchIntoWorkDock,
      subagentDock: hasSubagentDock && !absorbDispatchIntoWorkDock,
      keys: showKeys,
      composer: !_direct && !hideComposer && !hideComposerForSecret,
    );
    // 設定關掉「像素小图」時不畫（網頁端沒有 data-mascots 時 `.composer-perch` 是 display: none）。輸入權在另一台時，蹲在輸入卡
    // 或鍵帽上的跟輸入區一起變淡（`.dock-input.is-away`）；蹲在工作小卡或子代理小卡上的不在輸入區裡，照常。
    final pet = running && perch != null && ViewPrefs.mascotsOf(context)
        ? Pet(
            link: _petLink,
            // 蹲在鍵帽上時照鍵帽列量（電腦上最寬 640，比輸入卡窄）。
            host: perch == PetPerch.keys ? _keysHost : _petHost,
            agent: session.agent,
            mood: petMood,
            stage: _petStage,
            draft: _draft,
            active: _onScreen,
            crew: running ? _crew : const [],
            sink: perch == PetPerch.dock || perch == PetPerch.dispatch ? 1 : 2,
            faded: inputAway && perch != PetPerch.dock && perch != PetPerch.dispatch,
          )
        : null;
    // 右側欄這一刻要的資料：電腦上直接畫；手機上推入的那一頁畫完再換上（不在畫的途中通知別的地方重畫）。
    _lastWorking = working;
    _lastAsking = asking;
    final inspectorData = _inspectorNow(working: working);
    if (_inspectorData case final notifier?) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) notifier.value = inspectorData;
      });
    }
    final screen = _edgeSwipe(
      // 會話這一塊的底（`.session` 的 --session-bg：官方是 --bg，主題包可以另外寫，可以是漸層或圖檔）。
      NotchPage(
        bar: widget.tabs == null || _mobileLayout ? 0 : 46 * desktopPx,
        paint: ThemePaints.of(context).session,
        color: c.sessionBg,
        child: Stack(
          children: [
            SafeArea(
              bottom: false,
              child: Padding(
                padding: EdgeInsets.only(bottom: keyboard),
                child: Column(
                  children: [
                    Topbar(
                      title: team?.summary?.name ?? displayTitle(session),
                      state: GlyphState.values.byName(sessionState(session, widget.now).name),
                      // 連線點同步監聽會話串流與工作區事件連線：任一條離線皆標紅，消除假在線。
                      link: allOnline ? Link.online : Link.offline,
                      linkLabel: allOnline
                          ? '已连接'
                          : _stream.kicked
                          ? '已断开'
                          : '重新连接中',
                      // 手機看終端畫面時寫終端的大小（列×行）；中轉／次要遠端會話顯示遠端機器名。
                      subtitle: [
                        if (team != null) '统筹',
                        ?_remoteMachineName,
                        ?project?.name,
                        session.agent,
                        if (_mobileLayout && !chatView && _stream.size != null)
                          '${_stream.size!.cols}×${_stream.size!.rows}',
                      ].join(' · '),
                      waiting: widget.waiting,
                      onMenu: widget.onMenu,
                      onMenuLongPress: widget.onSelect == null ? null : _jumpNextWaiting,
                      onTapTitle: () {
                        final fullTitle = team?.summary?.name ?? displayTitle(session);
                        final sub = [
                          if (team != null) '统筹',
                          ?_remoteMachineName,
                          ?project?.name,
                          session.agent,
                        ].join(' · ');
                        unawaited(
                          showSessionTitleSheet(
                            context,
                            title: fullTitle,
                            subtitle: sub,
                            customName: session.name,
                            onRename: team == null && session.teamId == null ? _renameSession : null,
                          ),
                        );
                      },
                      updates: widget.updates,
                      // 手機推入右側欄那一頁；電腦上打開、收起右邊那一欄。
                      onInspector: () => _mobileLayout ? _showInspector() : _inspectorShown = !_inspectorShown,
                      inspectorOpen: _mobileLayout ? null : _inspectorShown,
                      dockOpen: _shellDocked ? _shellDockOpen : null,
                      onDock: () => _shellDockOpen = !_shellDockOpen,
                      onMore: () => widget.onMissing('更多操作'),
                      // 手機上沒有對話／終端切換鍵時，「新建会话」在頂欄；有切換鍵時在「⋯」裡。
                      onNew: chat ? null : widget.onNew,
                      more: MoreMenu(
                        running: running,
                        transcript: chat,
                        chatView: chatView,
                        chatFontSize: widget.prefs?.chatSize(touch: touch),
                        onChatFontSize: widget.prefs == null
                            ? null
                            : (size) => setState(() => widget.prefs!.chatSizeValue = size),
                        fontSize: widget.prefs?.terminalFontSize(touch: touch) ?? 12,
                        onFontSize: (size) => setState(() => widget.prefs?.terminalFontSizeValue = size),
                        onCopyTerminal: _copyTerminal,
                        onReloadTerminal: _reloadTerminal,
                        onTerminate: _terminate,
                        onMissing: widget.onMissing,
                        onNew: chat ? widget.onNew : null,
                        goal: session.goal != null,
                        onGoal: _editGoal,
                        ports: _devPorts,
                        onPreview: _openPreview,
                        onAnnotate: widget.onAnnotate,
                        onManage: widget.onManage,
                        onUpgradeToTeam: widget.team == null && team == null ? widget.onUpgradeToTeam : null,
                        team: team == null
                            ? null
                            : (
                                onSettings: () {
                                  if (team.summary case final summary?) unawaited(team.ops.openManageSheet(summary));
                                },
                                onAddMember: () {
                                  if (team.summary case final summary?) unawaited(team.ops.openAddMemberSheet(summary));
                                },
                                onTeam: () => _openTeam(TeamInspectorTab.tasks),
                              ),
                        onExport: () => unawaited(
                          showExportSheet(context, space: widget.space, sessionId: session.id, meta: _shareMeta),
                        ),
                        onUsage: () => unawaited(
                          showSessionUsageSheet(
                            context,
                            space: widget.space,
                            sessionId: session.id,
                            title: displayTitle(session),
                          ),
                        ),
                        // 「设置」：打開設定（網頁端 SessionView 的 props.onSettings）。
                        onSettings: widget.onSettings == null ? null : () => widget.onSettings!(null),
                        worktree: switch (session.worktree) {
                          final tree? when tree.removedAt == null => (name: tree.name, base: tree.base),
                          _ => null,
                        },
                      ),
                      view: chat ? _view : null,
                      // 切換只改這個會話；切到終端時捲到最新的地方。
                      onView: (view) {
                        setState(() {
                          _view = view;
                          if (view == StageView.terminal) _terminalNotice = null;
                        });
                        if (view == StageView.terminal) {
                          WidgetsBinding.instance.addPostFrameCallback((_) => _termKey.currentState?.bottom());
                        }
                      },
                      swipe: switch (widget.nav) {
                        final nav? => (
                          id: session.id,
                          nav: TopbarNav(
                            neighbours: (id) => teamFirstNeighbours(widget.space.sessions, id, nav.neighbours),
                            projects: nav.projects,
                            go: nav.go,
                          ),
                        ),
                        null => null,
                      },
                      tabs: _mobileLayout ? null : widget.tabs,
                    ),
                    if (widget.team case final team? when widget.onBackToTeam != null)
                      _TeamReturnStrip(
                        team: team,
                        canWatchdog: teamWatchdogSupported(widget.space.capabilities),
                        onReturn: widget.onBackToTeam!,
                      ),
                    Expanded(
                      child: _withInspector(
                        Column(
                          children: [
                            Expanded(
                              // 對話或終端（網頁端的 `.stage`），上面浮著斷線的提示（`.link-pill`：在別台被斷開、斷線超過 4 秒）。
                              // 一直包著同一個 Stack：提示出現、收起時下面的對話與終端不重建。
                              child: Stack(
                                children: [
                                  Positioned.fill(
                                    child: _feed != null && _view == StageView.chat
                                        // 對話（不露出終端，CLI 在等你時用卡片上的選項）。
                                        ? _ChatStage(
                                            chat: _withLeaderTabs(
                                              team,
                                              rounds,
                                              // 點對話的空白處收起鍵盤（網頁端點了輸入框以外的地方，輸入框就失去焦點）；按鈕、輸入欄自己的點按優先。
                                              GestureDetector(
                                                behavior: HitTestBehavior.translucent,
                                                // 背景失焦不建立可點的正文語意，避免網頁引擎把拖動當點擊等待200毫秒。
                                                excludeFromSemantics: true,
                                                onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
                                                // 讀寫檔案那一步的「预览」、寫出網頁那一步的「标注」（會話執行中才有）。
                                                child: StepFiles(
                                                  onPreview: (path, uuid, cwd) =>
                                                      unawaited(_openFile(path, uuid: uuid, cwd: cwd)),
                                                  onAnnotate: _running
                                                      ? (path, uuid, cwd) =>
                                                            unawaited(_annotateFile(path, uuid: uuid, cwd: cwd))
                                                      : null,
                                                  child: UiCardDraftScope(
                                                    controller: _uiCardDraft,
                                                    canInput:
                                                        !_direct &&
                                                        !hideComposer &&
                                                        (toLeader
                                                            ? (running
                                                                  ? canInput
                                                                  : (team != null || (autoWakeable && !_launching)))
                                                            : true),
                                                    child: Conversation(
                                                      // 團隊模式的兩個分頁各自一份對話。
                                                      key: team == null ? null : ValueKey(leaderTab),
                                                      stepTarget: _stepTarget,
                                                      feed: _feed!,
                                                      agent: session.agent,
                                                      live: working,
                                                      weave: _weave(context),
                                                      select: rounds == null
                                                          ? null
                                                          : (items) => team!.rounds(items).of(leaderTab),
                                                      elsewhere: elsewhere,
                                                      // 看「团队动态」時統籌正在處理的這一輪在「对话」：共用工作膠囊標示「对话」並點擊切換過去、定位到最新。
                                                      liveElsewhereLabel: liveInChat ? '对话' : null,
                                                      onLiveElsewhere: liveInChat
                                                          ? () => team.show(chatLatest, tab: LeaderTab.chat)
                                                          : null,
                                                      livePillKey: team == null ? null : _sharedLivePillKey,
                                                      workDockKey: team == null ? null : _sharedWorkDockKey,
                                                      // 「全部记录」找到的那一處在另一個分頁：換過去再跳。
                                                      onElsewhere: team == null ? null : _revealAt,
                                                      // 一般會話照原本的「还没有对话」說明；「团队动态」照正在看的篩選提示。
                                                      emptyText: team == null
                                                          ? null
                                                          : leaderTab == LeaderTab.chat
                                                          ? '尚未与统筹对话。在下方输入消息后，统筹的回复将显示在这里。'
                                                          : team.chatEmptyText,
                                                      running: running,
                                                      compacting: compacting,
                                                      reconnecting: running ? retryText(cli) : null,
                                                      // 先停下來等子代理：這一輪照樣算還在進行，膠囊寫等誰回來（網頁端 SessionView 的 waiting）。
                                                      waiting: waitingAgents
                                                          ? (agents: cli?.agents, workflows: cli?.workflows)
                                                          : null,
                                                      // 工作小卡下面不是輸入卡（輸入卡上面有提示或展開態下方緊接派工／子代理小卡）時浮成一張完整的卡；
                                                      // 接在輸入卡上時像素寵物蹲在它上面。
                                                      workDockFloats: workDockFloats,
                                                      workDockDispatch: dispatchSummary.isNotEmpty
                                                          ? dispatchSummary
                                                          : null,
                                                      workDockCollapsed: workAreaCollapsed,
                                                      onWorkDockCollapsedChanged: (collapsed) =>
                                                          setState(() => _workAreaCollapsed = collapsed),
                                                      onWorkDockShown: (shown) {
                                                        if (!mounted || _conversationDockShown == shown) return;
                                                        setState(() => _conversationDockShown = shown);
                                                      },
                                                      // 送進 CLI（直接送出與 ⚡ 插入）、還沒寫進紀錄的訊息（對話最後面淡淡的氣泡）與改成新的一輪送出的；團隊模式只在「对话」。
                                                      pendingInserts: leaderTab == LeaderTab.chat
                                                          ? _steers.steers
                                                          : const [],
                                                      lateInserts: _steers.late,
                                                      // 收尾列「更多」：從這裡分叉（對得上 CLI 的對話、CLI 接得回對話才有）、回到这一轮之前
                                                      // （CLI 有自己的回退清單才有）。
                                                      onFork:
                                                          (session.agentSessionId ?? '').isNotEmpty &&
                                                              (cliOf(session.agent)?.supportsFork ?? false)
                                                          ? _fork
                                                          : null,
                                                      onRewind: cliOf(session.agent)?.rewind != null ? _rewindTo : null,
                                                      rewindMenu: _rewindMenu,
                                                      rewound: _rewoundRange(),
                                                      workDockPet: pet != null && perch == PetPerch.dock
                                                          ? _petLink
                                                          : null,
                                                      // 做完了、只剩後台命令在跑：工作膠囊的位置換成「后台在跑」（網頁端 SessionView 的 shells）。
                                                      shells: onlyBackgroundShells(cli) ? cli!.tasks : null,
                                                      // 統籌停下、團隊還有事在進行：同一個位置換成團隊工作膠囊，點了打開面板的概览。
                                                      teamPill: shownTeamPill == null
                                                          ? null
                                                          : (maxWidth) => TeamPill(
                                                              state: shownTeamPill,
                                                              maxWidth: maxWidth,
                                                              hint: team!.teamWorkHint,
                                                              onTap: team.openTeamWork,
                                                            ),
                                                      // 對話上方置頂的目標（設定的目標，沒有時是 CLI 任務清單的自動目標）；手機端當自動目標僅來自 TodoWrite 且
                                                      // WorkDock 已顯示任務徽章時隱藏重複的頂部 GoalBar。
                                                      header: switch (_goalView(_feed!)) {
                                                        final view?
                                                            when !(_mobileLayout &&
                                                                view.auto &&
                                                                _dockShown &&
                                                                planTasks(_feed!.timeline).isNotEmpty) =>
                                                          GoalBar(
                                                            goal: view.goal,
                                                            auto: view.auto,
                                                            evidence: view.evidence,
                                                            busy: _goalBusy,
                                                            onCheck: _checkCondition,
                                                            onEdit: () => _editGoal(view.auto ? view.goal : null),
                                                            onSend: _sendGoal,
                                                            onResult: () => _showInspector(
                                                              (view) =>
                                                                  view.patch(tab: InspectorTab.result, result: null),
                                                            ),
                                                          ),
                                                        _ => null,
                                                      },
                                                      // 回到會話時：這台裝置離開期間（超過三分鐘）做完了什麼；斷線提示顯示時讓位不互蓋。
                                                      away: linkPillShown
                                                          ? null
                                                          : switch (_awaySummary(_feed)) {
                                                              null => null,
                                                              final summary => (
                                                                summary: summary,
                                                                state: !running
                                                                    ? AwayState.ended
                                                                    : asking
                                                                    ? AwayState.asking
                                                                    : working
                                                                    ? AwayState.working
                                                                    : AwayState.idle,
                                                                onClose: () => setState(() => _awayDismissed = true),
                                                              ),
                                                            },
                                                      pending: asking,
                                                      // 收尾列的「交付」打開那一輪的交付卡，成果摘要的「改动」看那一輪的改動（右側欄）。
                                                      onResult: (prompt) => _showInspector(
                                                        (view) => view.patch(tab: InspectorTab.result, result: prompt),
                                                      ),
                                                      onTurnChanges: (prompt) => _showInspector(
                                                        (view) => view.patch(
                                                          tab: InspectorTab.changes,
                                                          scope: ChangeScope.turn(prompt),
                                                          diff: null,
                                                        ),
                                                      ),
                                                      petStage: _petStage,
                                                      onMissing: widget.onMissing,
                                                      // 等你的卡片（網頁端畫在 `.session .dock` 裡）：「其他」「拒绝并说明」的欄位聚焦時主題的底跟著鍵盤上移。
                                                      // 團隊模式：成員等你處理的在「对话」接在最下面；「团队动态」畫成清單裡的泡泡，這裡只放統籌自己的。
                                                      footer: _footerWith(
                                                        card,
                                                        leaderTab == LeaderTab.team ? null : team,
                                                      ),
                                                      next: _handled && card == null
                                                          ? widget.nextWaiting?.call()
                                                          : null,
                                                      // 成員的往來、團隊的提示與驗證只在「团队动态」；本會話的記憶體保護系統卡片在對話時間軸中呈現。
                                                      inserts: [
                                                        if (leaderTab == LeaderTab.team && team != null)
                                                          ...team.inserts(
                                                            moreNotices: _feed!.more,
                                                            loadingNotices: _feed!.older,
                                                            onOlderNotices: () => unawaited(_feed!.loadOlder()),
                                                          ),
                                                        ..._memoryGuardInserts(running: running, canInput: canInput),
                                                      ],
                                                      insertsOnly: leaderTab == LeaderTab.team && team != null,
                                                      userItem: team != null ? team.userItem : _sessionUserItem,
                                                      promptText: team != null ? team.railText : _sessionRailText,
                                                      // 收尾列的「复制为图片」：設定記在這台裝置，圖片放進系統的剪貼簿。
                                                      share: ShareSetup(
                                                        meta: _shareMeta,
                                                        prefs: widget.prefs,
                                                        copy: copyPng,
                                                      ),
                                                      // 子代理卡片的「查看过程」：推入那個子代理的過程（電腦上是置中的對話框）。
                                                      onSubagent: (agent) => openSubagent(
                                                        context,
                                                        space: widget.space,
                                                        session: session.id,
                                                        agent: agent,
                                                        list: _feed!,
                                                        onMissing: widget.onMissing,
                                                      ),
                                                      // 回覆照 Markdown 畫（[_markdown]）。
                                                      // 選字的「引用」接在草稿後面（引用格式，空一行），游標放在最後接著寫；會話結束了沒有
                                                      // 輸入卡。「顺便问」要對得上 CLI 的對話才能分叉（lib/pages/aside_sheet.dart）。
                                                      onQuote: (running || autoWakeable) ? _quote : null,
                                                      onAside:
                                                          (session.agentSessionId ?? '').isNotEmpty &&
                                                              (cliOf(session.agent)?.supportsFork ?? false)
                                                          ? _openAside
                                                          : null,
                                                      onOpenFileAt: (path, line, endLine) => unawaited(
                                                        _openFile(path, initialLine: line, endLine: endLine),
                                                      ),
                                                      onEditPrompt: (running || autoWakeable) ? _putInComposer : null,
                                                      pendingApprovalCount: session.pendingApprovalCount,
                                                      linkPillShown: linkPillShown,
                                                      pendingInitialPrompt: pendingInitialPrompt,
                                                      startupConnecting: _stream.link == StreamLink.connecting,
                                                      startupPrompt: startupWaitingPrompt,
                                                      startupTrusting: _trusting,
                                                      onStartupTerminal: _showTerminal,
                                                      onStartupTrust: (startup == 'trust' || startup == 'hooks')
                                                          ? () => unawaited(_trust(startup!))
                                                          : null,
                                                      reply: _markdown,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                              keyboardOpen: keyboard > 0,
                                            ),
                                          )
                                        // 終端畫面看不到對話上方的目標：右上角浮著「目标 1/3」，點開是同一份內容（`.stage-goal`）。
                                        : Stack(
                                            children: [
                                              Positioned.fill(
                                                child: _terminalStage(touch: touch, canInput: canInput),
                                              ),
                                              if (_feed != null)
                                                if (_goalView(_feed!) case final view?)
                                                  Positioned(
                                                    top: 20 * (touch ? 1 : desktopPx),
                                                    right: 26 * (touch ? 1 : desktopPx),
                                                    child: GoalChip(
                                                      goal: view.goal,
                                                      auto: view.auto,
                                                      evidence: view.evidence,
                                                      busy: _goalBusy,
                                                      onCheck: _checkCondition,
                                                      onEdit: () => _editGoal(view.auto ? view.goal : null),
                                                      onSend: _sendGoal,
                                                      onResult: () => _showInspector(
                                                        (view) => view.patch(tab: InspectorTab.result, result: null),
                                                      ),
                                                    ),
                                                  ),
                                            ],
                                          ),
                                  ),
                                  if (linkPillShown)
                                    Positioned(
                                      top: 22 * _px,
                                      left: 20 * _px,
                                      right: 20 * _px,
                                      child: Center(
                                        child: LinkPill(
                                          key: ValueKey(_stream.kicked),
                                          kicked: _stream.kicked,
                                          onReconnect: () {
                                            _stream.reconnect();
                                            widget.space.events?.wake();
                                          },
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            // 輸入區（`.dock`）：手機上留白 6，底部至少讓出 Home 指示條；輸入框有焦點（鍵盤要升起）時只留 6，
                            // 焦點一進來就移好，鍵盤打開後不再移動。
                            // 對話視圖：輸入區跟對話欄同寬、置中（`.stage.is-chat ~ .dock` 的 `min(100%, var(--column) + 32px)`，32 是
                            // 輸入區左右的內距；這裡的內距是 6）。終端畫面照舊佔滿。
                            // 電腦版（寬度 768 起）的 `.dock` 是 10 16 10：輸入卡與狀態列離兩邊 16、上下 10；對話視圖離兩邊 32，
                            // 會話區被右側欄擠窄時跟泡泡、步驟同一條外緣（右緣的縮影也在這 32 裡）。
                            _DockColumn(
                              limit: chatView,
                              inset: _mobileLayout ? 6 : _dockSide(chatView),
                              child: Padding(
                                // 工作小卡接在輸入卡上、或展開態浮在派工／子代理小卡上方（本身已帶 8 * px 下緣間距）時不再重複加上方留白。
                                padding: _mobileLayout
                                    ? EdgeInsets.fromLTRB(
                                        6,
                                        workDockCanPerch ? 0 : 6,
                                        6,
                                        // 升起與收合途中連續銜接剩餘安全區，不在聚焦第 0 幀或收合最後一格突然跳動。
                                        math.max(6, safeBottom - keyboard),
                                      )
                                    : EdgeInsets.fromLTRB(
                                        _dockSide(chatView),
                                        workDockCanPerch ? 0 : 10 * _px,
                                        _dockSide(chatView),
                                        10 * _px,
                                      ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    if (compacting) const DockNote(text: '正在压缩上下文，完成后将继续回复。'),
                                    if (chatView &&
                                        running &&
                                        !asking &&
                                        _limitNotice != null &&
                                        _limitNotice != _dismissedLimit)
                                      DockNote(
                                        attention: true,
                                        text: '已触发额度限制：$_limitNotice',
                                        action: (label: '查看终端', onTap: _openTerminalMenu),
                                        closeLabel: '关闭提示',
                                        onClose: () => setState(() => _dismissedLimit = _limitNotice),
                                      ),
                                    if (unsentShown)
                                      DockNote(
                                        attention: true,
                                        text: '这条消息还在 ${agentName(session.agent)} 的输入框里，没有送出',
                                        action: (label: '按回车送出', onTap: _pressEnter),
                                        closeLabel: '关闭提示',
                                        onClose: _unsent.clear,
                                      ),
                                    if (gapShown)
                                      DockNote(
                                        text: '终端较早的输出没有保留，下面从还留着的部分接着显示。',
                                        onClose: () => setState(() => _stream.gap = 0),
                                      ),
                                    if (terminalNoticeShown)
                                      DockNote(
                                        text: _terminalNotice!,
                                        action: (label: '进入终端', onTap: _showTerminal),
                                        closeLabel: '关闭提示',
                                        onClose: () => setState(() => _terminalNotice = null),
                                      ),
                                    if (notice.isNotEmpty) DockNote(text: notice, onClose: () => _notice('')),
                                    if (running)
                                      ReconnectNote(
                                        session: session,
                                        api: widget.space.api,
                                        dismissed: reconnectDismissed,
                                        onDismiss: _dismissReconnect,
                                        onReplaced: (next) => widget.onReplaced?.call(next),
                                        pendingTarget: session.agent == 'agy' && session.reconnect?.pending == true
                                            ? _agyPendingSwitchTarget(session)
                                            : null,
                                        onCancelled: session.agent == 'agy'
                                            ? () => clearAgyModelSwitch(
                                                widget.space,
                                                oldSessionId: session.id,
                                                newSessionId: session.id,
                                              )
                                            : null,
                                        // 團隊模式沒有「切换到这台」：重新連接經後端的接口，不需要輸入權。
                                        disabled: away && team == null,
                                      ),
                                    if (wtSetupShown)
                                      WorktreeSetupNote(
                                        session: session,
                                        api: widget.space.api,
                                        capabilityEnabled: widget.space.capabilities['worktreeSetup'] == true,
                                        dismissed: _dismissedWorktreeSetup.contains(wtSetupKey),
                                        onDismiss: () => setState(() => _dismissedWorktreeSetup.add(wtSetupKey)),
                                        onRefresh: () => unawaited(widget.space.refresh()),
                                        onFillComposer: (running || autoWakeable) ? _fillComposerSnippet : null,
                                      ),
                                    // 工作目錄在共享副本裡、來源有新版本：一鍵更新（不需要輸入權，不動 CLI）。
                                    if (_poolNoteShown) _poolNote(),
                                    // 遠端任務輪次結束或空閒後，若仍有未推送改動，非干擾提醒一鍵推送寫回本機。
                                    if (_poolUnpushedBarShown && _poolReplica != null)
                                      PoolUnpushedNoticeBar(
                                        dirty: _poolReplica!.local?.dirty ?? 0,
                                        ahead: _poolReplica!.local?.ahead ?? 0,
                                        source: _isLocalOwnerView ? null : _poolServerName,
                                        pushing: _poolPushing,
                                        preparing: _poolPushPreparing,
                                        offline: _poolPushOffline,
                                        outcome: _poolPushOutcome,
                                        onPush: () => unawaited(_pushPoolReplica()),
                                        onClose: _closeUnpushedNotice,
                                      ),
                                    // 會話結束了，派出去的任務還看得到（排在結束的卡片上面）。
                                    if (!running && !isShell(session.agent)) _dispatchDock(),
                                    if (!running &&
                                        !autoWakeable &&
                                        (team == null || widget.space.isProjectUnavailable(session.projectId)))
                                      EndedCard(
                                        status: _status,
                                        exitCode: _stream.exitCode ?? session.exitCode,
                                        agent: session.agent,
                                        queued: userQueue(session.queue).length,
                                        teamQueued: teamQueue(session.queue),
                                        reconnect: session.reconnect,
                                        label: recovery(session).label,
                                        launching: _launching,
                                        onRestore: widget.space.isProjectUnavailable(session.projectId)
                                            ? null
                                            : _restore,
                                        unavailableNote: widget.space.isProjectRemoving(session.projectId)
                                            ? '所属项目正在移除。'
                                            : widget.space.isProjectMissing(session.projectId)
                                            ? '所属项目已移除，无法恢复此会话。'
                                            : null,
                                        restartCount: widget.space.isProjectUnavailable(session.projectId)
                                            ? 0
                                            : widget.restartCount,
                                        restoringAll: widget.restoringAll,
                                        onRestoreAll: widget.space.isProjectUnavailable(session.projectId)
                                            ? null
                                            : widget.onRestoreAll,
                                        onNew:
                                            isShell(session.agent) ||
                                                widget.space.isProjectUnavailable(session.projectId)
                                            ? null
                                            : (widget.onNewHere ?? () => widget.onMissing('新会话')),
                                      )
                                    else ...[
                                      // 團隊模式：統籌的會話結束了照樣能發消息（團隊的發送接口會恢復它），也可以先恢復。
                                      // 休眠或置頂的已停止會話：直接輸入發送即自動喚醒並接續，亦可一鍵「立即唤醒」。
                                      if (!running && team != null)
                                        DockNote(
                                          text: '统筹的会话已结束，发送消息时会自动恢复。',
                                          action: (label: '恢复会话', onTap: () => unawaited(_restore())),
                                        )
                                      else if (autoWakeable)
                                        _HibernatedBanner(launching: _launching, onWake: () => unawaited(_restore())),
                                      if (asking && _stream.mine && !chatView)
                                        DockNote(
                                          attention: true,
                                          lead: '${agentName(session.agent)} 在等你',
                                          text: _pending?.message != null ? '：${_pending!.message}' : '：发出了终端响铃',
                                          onClose: _pending != null ? _settle : null,
                                        ),
                                      if (!isShell(session.agent) &&
                                          !hideComposer &&
                                          !hideComposerForSecret &&
                                          !absorbDispatchIntoWorkDock)
                                        _dispatchDock(
                                          pet: pet != null && perch == PetPerch.dispatch ? _petLink : null,
                                          defaultTasksOpen: _dockShown && _workAreaCollapsed == false ? true : null,
                                          defaultSubagentsOpen: _dockShown && _workAreaCollapsed == false ? true : null,
                                        ),
                                      Stack(
                                        key: _petHost,
                                        children: [
                                          _AwayScope(
                                            away: inputAway,
                                            child: IgnorePointer(
                                              ignoring: inputAway,
                                              child: Column(
                                                mainAxisSize: MainAxisSize.min,
                                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                                children: [
                                                  if (showKeys)
                                                    Padding(
                                                      // `.keybar` 底下：手機 6、電腦 8。
                                                      padding: EdgeInsets.only(
                                                        bottom: _mobileLayout ? 6 : 8 * desktopPx,
                                                      ),
                                                      child: Align(
                                                        alignment: Alignment.centerLeft,
                                                        // 寵物蹲在鍵帽列的右上角（`.keybar-perch`）：電腦上鍵帽列最寬 640，比輸入卡窄。
                                                        child: Stack(
                                                          key: _keysHost,
                                                          clipBehavior: Clip.none,
                                                          children: [
                                                            KeyBar(
                                                              disabled: !canInput,
                                                              modifiers: _modifiers,
                                                              onModifiers: (next) => setState(() => _modifiers = next),
                                                              onKey: _sendKey,
                                                            ),
                                                            if (perch == PetPerch.keys)
                                                              Positioned(
                                                                top: 0,
                                                                right: 0,
                                                                child: CompositedTransformTarget(
                                                                  link: _petLink,
                                                                  child: const SizedBox.shrink(),
                                                                ),
                                                              ),
                                                          ],
                                                        ),
                                                      ),
                                                    ),
                                                  // A 端有待處理的寫回衝突時，在輸入卡上方顯示琥珀輕提示條（可暫時收起，膠囊常駐；不阻斷本地對話）。
                                                  if (_currentPoolSync case final poolSync?
                                                      when poolSync.isConflict &&
                                                          !_poolConflictDismissed &&
                                                          !_direct &&
                                                          !hideComposer)
                                                    PoolConflictBanner(
                                                      serverName: poolSync.serverName,
                                                      localOwner: _isLocalOwnerView,
                                                      refreshing: _poolRefreshing,
                                                      onRefresh: () => unawaited(
                                                        _loadPoolSync(
                                                          _currentSessionWorkPath,
                                                          force: true,
                                                          showFeedback: true,
                                                        ),
                                                      ),
                                                      onResolveLocal:
                                                          _poolLocalShare != null &&
                                                              _poolLocalShare!.isBlocked &&
                                                              _poolLocalShare!.blockedTx != null
                                                          ? _openLocalConflictResolution
                                                          : null,
                                                      onOpenDetail:
                                                          widget.onOpenPoolReplica == null ||
                                                              _poolReplica == null ||
                                                              _isRelayedPoolSession
                                                          ? null
                                                          : () => widget.onOpenPoolReplica!(_poolReplica!.id),
                                                      onDismiss: () => setState(() => _poolConflictDismissed = true),
                                                    ),
                                                  if (_secretCardOpen && !hideComposer)
                                                    SecretEnvCard(
                                                      key: ValueKey('secret-env:${session.id}:$_secretCardEpoch'),
                                                      api: widget.space.api,
                                                      sessionId: session.id,
                                                      online: online,
                                                      page: _stream.page,
                                                      ownerKey: _stream.ownerKey,
                                                      onSaved: _onSecretEnvSaved,
                                                      onCancel: _closeSecretEnvCard,
                                                      onControlDenied: _onHttpControlDenied,
                                                    ),
                                                  // 直接鍵入、手機「面板」分頁或手機開啟私密卡片且軟鍵盤彈起時只藏起輸入卡，不拿掉，草稿與游標都留著。
                                                  Offstage(
                                                    offstage: _direct || hideComposer || hideComposerForSecret,
                                                    child: ExcludeFocus(
                                                      excluding: _direct || hideComposer || hideComposerForSecret,
                                                      child: Composer(
                                                        agent: session.agent,
                                                        controller: _draft,
                                                        focusNode: _focus,
                                                        flatTop: dockAttached && !_secretCardOpen,
                                                        canInput: toLeader
                                                            ? (running
                                                                  ? canInput
                                                                  : (team != null || (autoWakeable && !_launching)))
                                                            : true,
                                                        blocked: toLeader
                                                            ? (running
                                                                  ? blocked
                                                                  : (autoWakeable && _launching
                                                                        ? '正在唤醒会话…'
                                                                        : (team == null && !autoWakeable
                                                                              ? blocked
                                                                              : '')))
                                                            : '',
                                                        busy: working,
                                                        working: queueable && (working || cliWaiting),
                                                        pending: asking,
                                                        onSend: team != null
                                                            ? _sendTeam
                                                            : (autoWakeable ? _wakeAndSend : _send),
                                                        onInterrupt: _interrupt,
                                                        // 團隊模式：排隊交給團隊的發送接口（後端在收件人忙時排進它的佇列）；插入當前回合只給統籌。
                                                        onQueue: team != null
                                                            ? (text) => _sendTeam(text, true, queued: true)
                                                            : (autoWakeable ? null : _enqueue),
                                                        onSteer: team == null
                                                            ? _steerNow
                                                            : team.toLeader()
                                                            ? _steerLeader
                                                            : null,
                                                        placeholder:
                                                            team?.placeholder ?? (autoWakeable ? '发送消息自动唤醒会话…' : null),
                                                        inputLabel: team == null ? '会话输入' : '发给团队',
                                                        mentionItems: team == null
                                                            ? null
                                                            : (query) {
                                                                _wantProjectFiles();
                                                                return team.mentionItems(
                                                                  query,
                                                                  files: _projectFiles,
                                                                  changed: _changedFiles,
                                                                );
                                                              },
                                                        onBeforeSend: team == null
                                                            ? null
                                                            : (draft) => team.beforeSend(draft, _addons),
                                                        onAfterSend: team?.afterSend,
                                                        onSendStarted: _onSendStarted,
                                                        onSendSettled: _onSendSettled,
                                                        onAdd: () => widget.onMissing('更多输入方式'),
                                                        onPill: _pillMenu,
                                                        onAnnotatePill: (pill) {
                                                          if (pill.image) _markup(pill);
                                                        },
                                                        onPickCommand: _pickCommand,
                                                        offlineStashable: offlineStashable,
                                                        onOfflineStash: _stashOffline,
                                                        pillImage: _uploadBytes,
                                                        add: AddMenu(
                                                          agent: session.agent,
                                                          commands: _commands,
                                                          disabled: !canInput,
                                                          uploading: _uploading,
                                                          onUpload: _upload,
                                                          onCamera: touch ? () => unawaited(_upload(true)) : null,
                                                          onDirect: _enterDirect,
                                                          onCommand: _pickCommand,
                                                          onDispatch: isShell(session.agent) ? null : _openDispatch,
                                                          onAside:
                                                              (session.agentSessionId ?? '').isNotEmpty &&
                                                                  (cliOf(session.agent)?.supportsFork ?? false)
                                                              ? () => _openAside('', false)
                                                              : null,
                                                          onHistory: () => unawaited(
                                                            showComposerHistorySheet(
                                                              context,
                                                              history: widget.space.composerHistory(_draftKey),
                                                              controller: _draft,
                                                              focusNode: _focus,
                                                            ),
                                                          ),
                                                          onFullscreenEdit: () => unawaited(
                                                            showFullscreenDraftSheet(
                                                              context,
                                                              controller: _draft,
                                                              placeholder:
                                                                  team?.placeholder ??
                                                                  '给 ${agentName(session.agent)} 发消息',
                                                              focusNode: _focus,
                                                              onSend: canInput || offlineStashable
                                                                  ? _submitDraftFromSheet
                                                                  : null,
                                                              sendLabel: offlineStashable ? '暂存待发' : '发送',
                                                            ),
                                                          ),
                                                          onCommandSheet: hasTranscript(session.agent)
                                                              ? () => unawaited(
                                                                  showCommandSheet(
                                                                    context,
                                                                    commands: _commands,
                                                                    onPick: _pickCommand,
                                                                  ),
                                                                )
                                                              : null,
                                                          onSecretEnv:
                                                              (widget.space.capabilities['secretEnv'] == true ||
                                                                  (widget.space.info?.can('secretEnv') ?? false))
                                                              ? _openSecretEnvCard
                                                              : null,
                                                        ),
                                                        // 終端與加進來的 CLI：「+」旁邊的「直接键入」。
                                                        onDirect: _enterDirect,
                                                        commands: hasTranscript(session.agent) ? _commands : const [],
                                                        onRunCommand: (item) => autoWakeable
                                                            ? _wakeAndSend(item.command, true)
                                                            : _send(item.command, true),
                                                        // 打 @ 引用檔案（有對話紀錄的 CLI 才有）：打了 @ 才讀專案的檔案清單。
                                                        mention: hasTranscript(session.agent)
                                                            ? MentionSource(
                                                                files: _projectFiles,
                                                                changed: _changedFiles,
                                                                load: _wantProjectFiles,
                                                              )
                                                            : null,
                                                        // 審批模式在加號旁邊，模型與強度在送出鍵左邊；CLI 正在等你選擇時停用（命令會被當成選單的回答）。
                                                        lead: _composerLead(
                                                          team?.badge(),
                                                          options == null
                                                              ? null
                                                              : _withModeBadge(
                                                                  _settings.modeChip(
                                                                    context,
                                                                    _settings.apply(options),
                                                                    args: session.args,
                                                                    disabled: !canInput || cliWaiting,
                                                                  ),
                                                                  _settings.apply(options).mode,
                                                                ),
                                                        ),
                                                        trail: options == null
                                                            ? null
                                                            : _settings.modelPair(
                                                                context,
                                                                _withPendingModelSwitch(_settings.apply(options)),
                                                                disabled:
                                                                    !canInput ||
                                                                    cliWaiting ||
                                                                    _reconnectingModel != null,
                                                              ),
                                                        arrived: _arrived,
                                                        editing: _editingQueue == null
                                                            ? null
                                                            // 「排队」只列使用者的，第幾條照那一份數。
                                                            : userQueue(
                                                                    session.queue,
                                                                  ).indexWhere((item) => item.id == _editingQueue!.id) +
                                                                  1,
                                                        onSaveEdit: _saveEdit,
                                                        onCancelEdit: _cancelEdit,
                                                        onDispatch: isShell(session.agent) ? null : _openDispatch,
                                                        history: widget.space.composerHistory(_draftKey),
                                                        onPasteFiles: _pasteFiles,
                                                        addons: team == null ? _addons : team.addons(_addons),
                                                        addonsInMenu: _mobileLayout,
                                                        // 鍵帽黏著的 Ctrl、Alt：打的下一個字套上修飾鍵直接送進終端（網頁端 Composer 的 beforeInput）。
                                                        modifiers: _modifiers,
                                                        onModifiers: (next) => setState(() => _modifiers = next),
                                                        onRaw: _raw,
                                                        aside: () {
                                                          final teamNotice = team?.aside();
                                                          // 看終端時排隊清單改成狀態列的「排队 N 条」小膠囊（[TerminalQueueList]）：不改終端的
                                                          // 列數，清單出現、消失時 PTY 不改大小；看對話時排隊訊息一律列在輸入卡上方。
                                                          // 對話視圖排除已轉為 ⚡ 待插入（fromQueueId）的項目避免重複；
                                                          // 統籌空閒直發且未被失敗項擋住時濾除過渡佇列項。
                                                          final rawPanelQueue = _steers.visibleQueue(
                                                            session.queue,
                                                            idleDirect:
                                                                team != null &&
                                                                chatView &&
                                                                leaderTab == LeaderTab.chat &&
                                                                !working &&
                                                                !cliWaiting &&
                                                                !_queueBlocked,
                                                            excludePromoted: chatView,
                                                            idleDirectBeforeIds:
                                                                _leaderSentCheck?.beforeIds ?? const {},
                                                            typed: team?.isUserTyped,
                                                          );
                                                          // 對話頂部已呈現新建會話首條樂觀氣泡時，不再於底部輸入卡上方重複列出同一筆單條待發訊息。
                                                          final panelQueue =
                                                              pendingInitialPrompt != null &&
                                                                  chatView &&
                                                                  rawPanelQueue.length == 1 &&
                                                                  !rawPanelQueue.single.automatic &&
                                                                  rawPanelQueue.single.state != 'failed'
                                                              ? const <QueuedMessage>[]
                                                              : rawPanelQueue;
                                                          final queuePanel =
                                                              queueable &&
                                                                  !terminalShown &&
                                                                  (panelQueue.isNotEmpty ||
                                                                      (!chatView && _steers.inserts.isNotEmpty))
                                                              ? QueuePanel(
                                                                  queue: panelQueue,
                                                                  // 對話視圖裡待插入的畫在對話最後面，這裡不列；排隊中的訊息一律列在輸入卡上方。
                                                                  steers: chatView ? const [] : _steers.inserts,
                                                                  formatText: team == null
                                                                      ? _formatSessionQueuedText
                                                                      : (text) => stripLeaderPreface(
                                                                          text,
                                                                          typed: team.isUserTyped,
                                                                        ),
                                                                  working: working,
                                                                  waiting: cliWaiting,
                                                                  editing: _editingQueue?.id,
                                                                  busy: _queueBusy,
                                                                  onSteer: (item) => _queueAction(item, 'send'),
                                                                  onEdit: _editQueued,
                                                                  onRemove: (item) => _queueAction(item, 'remove'),
                                                                  onUndoRemove: (item) =>
                                                                      unawaited(_enqueue(item.text)),
                                                                  onRetry: (item) => _queueAction(item, 'retry'),
                                                                )
                                                              : null;
                                                          final stashBar = _offlineStash == null
                                                              ? null
                                                              : _OfflineStashBar(
                                                                  text: _offlineStash!,
                                                                  onCancel: _cancelOfflineStash,
                                                                );
                                                          final bars = <Widget>[?teamNotice, ?stashBar, ?queuePanel];
                                                          if (bars.isEmpty) return null;
                                                          if (bars.length == 1) return bars.first;
                                                          return Column(
                                                            mainAxisSize: MainAxisSize.min,
                                                            crossAxisAlignment: CrossAxisAlignment.stretch,
                                                            children: bars,
                                                          );
                                                        }(),
                                                      ),
                                                    ),
                                                  ),
                                                  if (mobilePlanGate != null && team != null)
                                                    TeamFlowMobilePlanGateBar(
                                                      controller: team.flowDiagram,
                                                      wait: mobilePlanGate,
                                                      leaderControlAvailable: !_away,
                                                      onTakeLeaderControl: () => _switchHere(focus: false),
                                                      onControlDenied: _onTeamControlDenied,
                                                    ),
                                                ],
                                              ),
                                            ),
                                          ),
                                          // 卡片本身畫在會話畫面最上層（見下面）：確認時比輸入卡高，超出輸入卡的部分在這一層點不到。
                                          if (inputAway && !hideComposer)
                                            Positioned.fill(child: HandoffAnchor(link: _handoffLink)),
                                          // 像素寵物跟著輸入卡的右上角（牠畫在會話畫面最上層，見下面）；蹲在工作小卡、鍵帽上時跟著
                                          // 小卡、鍵帽列的（同一個 LayerLink 只能有一個目標）。
                                          if (perch == PetPerch.composer)
                                            Positioned(
                                              top: 0,
                                              right: 0,
                                              child: CompositedTransformTarget(
                                                link: _petLink,
                                                child: const SizedBox.shrink(),
                                              ),
                                            ),
                                        ],
                                      ),
                                      // 輸入卡藏起來（直接鍵入）又沒有鍵帽時，狀態列直接接在提示下面：網頁端提示的下外距（6／8）跟狀態列
                                      // 的上外距（2）疊成一個（CSS 的外距合併），不是加起來。
                                      if (!hideComposerForSecret) ...[
                                        if (docked && (_direct || hideComposer) && !showKeys && !dispatching)
                                          PullUp(
                                            by: 2 * _px,
                                            child: _statusRow(
                                              session,
                                              project,
                                              away,
                                              size: chatView ? null : _stream.size,
                                            ),
                                          )
                                        else
                                          _statusRow(session, project, away, size: chatView ? null : _stream.size),
                                      ],
                                    ],
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                        inspectorData,
                        // 像素寵物：疊在對話與輸入卡上面（身體伸出輸入卡外，點得到；抽屜、小框、浮起的右側欄照舊蓋在牠上面）。
                        pet: pet,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            // 「另一台设备正在输入」：疊在寵物上面、對著輸入卡的正中間（見 handoff.dart 的 HandoffLayer；網頁端 .handoff 的
            // z-index 是 6，確認的卡片比輸入卡高時蓋過寵物）。
            if (inputAway && !hideComposer)
              () {
                final otherHolder = _stream.devices
                    .where((item) => item.controlling && item.id != _stream.selfId)
                    .firstOrNull;
                final showOtherOccupied = _stream.occupied && (otherHolder != null || !_stream.knownSingleDevice);
                final showOtherReserved = _stream.reserved && !_stream.knownSingleDevice;
                return HandoffLayer(
                  link: _handoffLink,
                  occupied: showOtherOccupied,
                  reserved: showOtherReserved,
                  holderName: otherHolder?.name,
                  onSwitch: _switchHere,
                  onMentionMember: team != null && team.nonLeaderMembers.isNotEmpty ? team.pickMemberMenu : null,
                );
              }(),
            // 從右緣拉出右側欄、還沒放手：那一頁先畫在這裡跟著手指走。
            Positioned.fill(
              child: ValueListenableBuilder<double?>(
                valueListenable: _edgeReveal,
                builder: (context, fraction, _) => fraction == null
                    ? const SizedBox.shrink()
                    : InspectorPreview(fraction: fraction, data: inspectorData, view: _inspectorView),
              ),
            ),
            // 全屏的開發伺服器預覽畫在整個畫面上（停靠時畫在會話區裡，見 _withDevDock）：掛在這個不佔位的點上（在 SafeArea
            // 外面，看到的安全區是整個畫面的；不包住整個會話畫面，OverlayPortal 加的語意標記不影響裡面的節點）。
            Positioned(
              left: 0,
              top: 0,
              child: FloatPortal(
                controller: _devPortal,
                overlayChildBuilder: _devOverlay,
                child: const SizedBox.shrink(),
              ),
            ),
          ],
        ),
      ),
    );
    // 把檔案拖進會話畫面（網頁端 `<section className="session">` 的 onDragEnter…onDrop）：目前顯示的分頁且能輸入時皆收件
    // （與 App 是否在前景脫鉤，從 Finder 或其他視窗拖檔時引擎處於 inactive 仍可正常拖入）。
    final dropped = SessionDrop(
      enabled: _current && canInput,
      // 電腦上頂欄併進標籤列那一行（46）：網頁端的會話區在它下面。
      top: !_mobileLayout && widget.tabs != null ? 46 * desktopPx : 0,
      onFiles: _dropFiles,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        includeSemantics: false,
        onKeyEvent: (_, event) {
          if (!chat || !widget.visible || event is! KeyDownEvent) return KeyEventResult.ignored;
          if (event.logicalKey != LogicalKeyboardKey.keyJ) return KeyEventResult.ignored;
          final hw = HardwareKeyboard.instance;
          if (hw.isAltPressed || hw.isShiftPressed) return KeyEventResult.ignored;
          final metaMatch = hw.isMetaPressed && !hw.isControlPressed;
          final ctrlMatch = !ViewPrefs.mac && !_direct && hw.isControlPressed && !hw.isMetaPressed;
          if (!metaMatch && !ctrlMatch) return KeyEventResult.ignored;
          _toggleStageView();
          return KeyEventResult.handled;
        },
        child: screen,
      ),
    );
    // 團隊模式：成員的上下文與額度圖示照這一台伺服器讀 CPA 帳號池（TeamMemberQuotaScope；對話裡的卡片、最下面的
    // 待處理、「团队现场」、@ 成員清單、右側欄都在這一層裡）。
    // 成員的狀態照成員會話這一刻的 CLI 狀態寫（重新連線時寫第幾次，TeamMemberCliScope 也在 scope 裡）。
    return _team?.scope(dropped) ?? dropped;
  }
}

/// 對話的那一塊（網頁端 `.stage.is-chat` 的 `.chat`）：撐滿整塊。對話頁不露出終端（CLI 在等你時用卡片上的選項），
/// 對話一直是同一個元件。
class _ChatStage extends StatelessWidget {
  const _ChatStage({required this.chat});

  final Widget chat;

  @override
  Widget build(BuildContext context) => chat;
}

/// 追蹤頁內橫向捲動區（寬表格、程式碼塊、橫向圖片列）的指標，供右緣左滑判定禮讓橫滑，避免搶奪內容捲動。
class _HorizontalSwipeYield {
  final _metrics = Expando<ScrollMetrics>();

  bool note(Notification notification) {
    final (context, metrics) = switch (notification) {
      ScrollNotification(:final context, :final metrics) => (context, metrics),
      ScrollMetricsNotification(:final context, :final metrics) => (context, metrics),
      _ => (null, null),
    };
    if (context == null || metrics == null || metrics.axis != Axis.horizontal || !context.mounted) return false;
    final box = context.findRenderObject();
    if (box != null) _metrics[box] = metrics;
    return false;
  }

  /// 手指下是否存在仍可往左拖（往右捲動內容）的橫向捲動區。
  bool under(Offset position, int viewId, RenderObject? stop) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, position, viewId);
    for (final entry in result.path) {
      final target = entry.target;
      if (identical(target, stop)) break;
      if (target is! RenderObject) continue;
      final metrics = _metrics[target];
      if (metrics == null || !metrics.hasPixels || !metrics.hasContentDimensions) continue;
      final canForward = metrics.axisDirection == AxisDirection.left
          ? metrics.pixels > metrics.minScrollExtent + 0.5
          : metrics.pixels < metrics.maxScrollExtent - 0.5;
      if (canForward) return true;
    }
    return false;
  }
}

/// 地鐵離線暫存待發輕條：顯示於輸入框上方，恢復連線且取得輸入權後自動提交。
class _OfflineStashBar extends StatelessWidget {
  const _OfflineStashBar({required this.text, required this.onCancel});

  final String text;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = touch ? 1.0 : desktopPx;
    final preview = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return Container(
      margin: EdgeInsets.only(bottom: 6 * k),
      padding: EdgeInsets.fromLTRB(10 * k, 5 * k, 6 * k, 5 * k),
      decoration: BoxDecoration(
        color: c.brandSoft,
        border: Border.all(color: c.brand.withValues(alpha: 0.28), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Row(
        spacing: 8 * k,
        children: [
          TapIconView(TapIcon.clock, size: 13.5 * k, color: c.brand),
          Expanded(
            child: Text(
              '待发送：$preview',
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(11.6, height: 16.8, color: c.fg),
            ),
          ),
          TapTextButton(label: '取消', size: 11.4, onPressed: onCancel),
        ],
      ),
    );
  }
}

/// 輸入權在另一台時，輸入卡變淡、強調色換成說明灰（styles.css 的 `.dock-input.is-away`，260ms 淡出）。
class _AwayScope extends StatelessWidget {
  const _AwayScope({required this.away, required this.child});

  final bool away;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final grey = c.mutedFg;
    final soft = grey.withValues(alpha: 0.12);
    return AnimatedOpacity(
      duration: TapMotion.panel,
      curve: tapEase,
      opacity: away ? 0.32 : 1,
      // 接管時只換顏色，保留輸入框與原生鍵盤的連線；插入或移除主題層會重建整個輸入區。
      child: TapTheme(
        colors: away
            ? c.copyWith(
                brand: grey,
                brandFill: grey,
                primary: grey,
                brandSoft: soft,
                success: grey,
                warning: grey,
                warningSoft: soft,
                destructive: grey,
                destructiveFill: grey,
              )
            : c,
        shadows: theme.shadows,
        dark: theme.dark,
        tones: theme.tones,
        look: theme.look,
        child: child,
      ),
    );
  }
}

/// 輸入卡上方的提示（`.dock-note`）：一般的是淡灰底（`.is-notice`），等你的是淡黃底加黃框；右邊一個關閉鈕，前面可以多一顆
/// 文字按鈕（`.dock-note-actions`：「按回车送出」，字較粗、跟關閉鈕隔 2）。手機版下面隔 6、內距 5 4 5 10，電腦版隔 8、
/// 內距 7 6 7 12；這些與字和按鈕之間的 10、框線、圓角、關閉鈕都是寫死的 CSS 像素，滑鼠操作時乘 desktopPx（跟
/// reconnect_note.dart 同一套）。
class DockNote extends StatelessWidget {
  const DockNote({
    super.key,
    required this.text,
    this.lead,
    this.attention = false,
    this.onClose,
    this.action,
    this.closeLabel,
  });

  final String text;

  /// 前面加粗的那幾個字（「Claude Code 在等你」）。
  final String? lead;
  final bool attention;
  final VoidCallback? onClose;

  /// 關閉鈕前面的文字按鈕（訊息還在 CLI 的輸入框裡時的「按回车送出」）。
  final ({String label, VoidCallback onTap})? action;

  /// 關閉鈕的名稱：沒給時一般的是「关闭提示」、等你的是「知道了」。
  final String? closeLabel;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final mobile = UiScale.mobileOf(context);
    // 12.5 × 介面縮放（觸控 13/14）的字、行高 1.55，字放在行的正中間（CSS 的 half-leading）。
    final style = TapText.sans(
      11.6071,
      height: 17.9911,
      color: c.fg2,
    ).copyWith(leadingDistribution: TextLeadingDistribution.even);
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        margin: EdgeInsets.only(bottom: (mobile ? 6 : 8) * k),
        padding: mobile
            ? EdgeInsets.fromLTRB(10 * k, 5 * k, 4 * k, 5 * k)
            : EdgeInsets.fromLTRB(12 * k, 7 * k, 6 * k, 7 * k),
        decoration: BoxDecoration(
          color: attention ? c.warningSoft : c.muted,
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
          border: attention ? Border.all(color: c.warning.withValues(alpha: 0.4), width: k) : null,
        ),
        child: Row(
          children: [
            Expanded(
              child: Text.rich(
                TextSpan(
                  children: [
                    if (lead != null)
                      TextSpan(
                        text: lead,
                        style: style.copyWith(fontWeight: tapWeight(FontWeight.w600), color: mix(c.warning, 0.7, c.fg)),
                      ),
                    TextSpan(text: text),
                  ],
                ),
                style: style,
              ),
            ),
            if (action != null || onClose != null) SizedBox(width: 10 * k),
            if (action case final action?) ...[
              // 自己一個節點：不然名稱與點擊併進提示那一列（整條提示變成一顆按鈕）。
              Semantics(
                container: true,
                child: TapTextButton(
                  label: action.label,
                  weight: FontWeight.w600,
                  lineHeight: 1.55,
                  onPressed: action.onTap,
                ),
              ),
              if (onClose != null) SizedBox(width: 2 * k),
            ],
            if (onClose != null)
              // `.icon-button.is-small`：26 見方、15 的叉，按著時 --muted 的底、--fg 的叉；自己一個節點（container），
              // 不然名稱併進提示那一列（「…显示。\n关闭提示」），照名稱點不到。
              InspIconButton(
                icon: TapIcon.x,
                label: closeLabel ?? (attention ? '知道了' : '关闭提示'),
                small: true,
                onTap: onClose!,
              ),
          ],
        ),
      ),
    );
  }
}

/// 會話結束了（`.ended`）：說明為什麼、留著的輸出照樣看得到；恢復或開新會話。重新連接時舊的結束、新的馬上接上，
/// 只寫正在重新連接（不給「恢复」，免得跟它搶著開）。
class EndedCard extends StatelessWidget {
  const EndedCard({
    super.key,
    required this.status,
    required this.exitCode,
    required this.agent,
    required this.queued,
    this.teamQueued = const [],
    required this.label,
    required this.onRestore,
    this.unavailableNote,
    this.reconnect,
    this.launching = false,
    this.onNew,
    this.restartCount = 0,
    this.restoringAll = false,
    this.onRestoreAll,
  });

  final String status;
  final int? exitCode;
  final String agent;

  /// 沒有發出的使用者訊息（「排队」裡的）。
  final int queued;

  /// 沒有送達的團隊通知、派工（Tap-Code 自動送的，另外寫）。
  final List<QueuedMessage> teamQueued;

  /// 這次後端重啟停掉了幾個會話（這一個也是其中之一時；不是時為 0）：超過一個時多一顆「全部恢复（N 个）」，一次
  /// 全部接回去（每段照它最後的設定）。
  final int restartCount;

  /// 正在一個一個恢復這次重啟停掉的會話（那顆按鈕轉圈、按不下）。
  final bool restoringAll;
  final VoidCallback? onRestoreAll;

  /// 恢復那顆按鈕的字：「恢复这段对话」（對上了 CLI 的對話）、「继续最近的对话」、「重新打开终端」。
  final String label;
  final VoidCallback? onRestore;

  /// 所屬項目正在移除或已移除時的附加說明（此時不提供恢復按鈕）。
  final String? unavailableNote;

  /// 重新連接走到哪裡（正在做、已經換好、沒成功的原因）。
  final SessionReconnect? reconnect;

  /// 恢復送出中：按鈕轉圈、按不下。
  final bool launching;
  final VoidCallback? onNew;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final shadows = TapTheme.of(context).shadows;
    final style = TapText.sans(12.5357, height: 18.8036, color: c.fg2);
    // `.ended` 的內距 14、間距 12、按鈕間距 8、圓角、框線、陰影與按鈕的圖示是 CSS 像素：滑鼠操作時乘 desktopPx
    // 以維持電腦端精確間距。
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final reconnect = this.reconnect;
    final Widget body;
    if (reconnect != null && (reconnect.running || reconnect.done)) {
      body = Text(reconnect.done ? '已重新连接，正在打开接续会话…' : '正在重新连接…', style: style);
    } else {
      final text = StringBuffer(
        status == 'interrupted'
            ? '执行主机的内核重启过，CLI 进程已结束，保留的输出仍可查看。${resumes(agent) ? '可以让 ${agentName(agent)} 从原来的对话继续。' : ''}'
            : '会话已结束${exitCode != null ? '（退出码 $exitCode）' : ''}。',
      );
      // 重新連接時舊的已經結束、新的沒開成：寫明原因，恢復時照新的設定再試。
      final error = reconnect?.error;
      if (error != null && error.isNotEmpty) text.write(' 重新连接没成功：$error。');
      // 結束時還沒送出的排隊訊息：不悄悄丟掉，恢復後在佇列裡可以重發。
      if (queued > 0 && onRestore != null) text.write(' 排队的 $queued 条消息没有发出，$label后可以在队列里重发。');
      if (teamQueued.isNotEmpty) text.write(' ${teamCounts(teamQueued)}尚未送达。');
      if (unavailableNote case final note? when note.isNotEmpty) text.write(' $note');
      final hasActions =
          onRestore != null || (status == 'interrupted' && restartCount > 1 && onRestoreAll != null) || onNew != null;
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(text.toString(), style: style),
          if (hasActions) ...[
            SizedBox(height: 12 * k),
            Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                if (onRestore != null)
                  TapButton(
                    label: label,
                    icon: TapIcon.rotateCcw,
                    iconSize: 16 * k,
                    primary: true,
                    spin: launching,
                    onPressed: launching ? null : onRestore,
                  ),
                // 後端重啟一次停掉好幾個：一次全部接回去（每段照它最後的設定）。
                if (status == 'interrupted' && restartCount > 1 && onRestoreAll != null)
                  TapButton(
                    label: '全部恢复（$restartCount 个）',
                    icon: TapIcon.rotateCcw,
                    iconSize: 16 * k,
                    spin: restoringAll,
                    onPressed: launching || restoringAll ? null : onRestoreAll,
                  ),
                if (onNew != null) TapButton(label: '新会话', icon: TapIcon.plus, iconSize: 15 * k, onPressed: onNew),
              ],
            ),
          ],
        ],
      );
    }
    return Container(
      padding: EdgeInsets.all(14 * k),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusXl * k),
        border: Border.all(color: c.border, width: k),
        // `--shadow-float` 的位移、模糊、擴散也是 CSS 像素。
        boxShadow: [for (final shadow in shadows.shadowFloat) shadow.scale(k)],
      ).withInset([for (final shadow in shadows.floatInset) shadow.scale(k)]),
      child: body,
    );
  }
}

/// 輸入區照對話欄限寬、置中（[limit] 為假、或外面沒有給對話欄的寬度時佔滿）。[inset] 是輸入區左右的內距。整塊是網頁端的
/// `.session .dock`：焦點在裡面（輸入卡、狀態列小框裡的欄位）時鍵盤打開，主題的底跟著上移（[KeyboardLift]）。
class _DockColumn extends StatelessWidget {
  const _DockColumn({required this.limit, required this.inset, required this.child});

  final bool limit;
  final double inset;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final column = limit ? ChatColumn.of(context) : null;
    return KeyboardLift(
      child: column == null
          ? child
          : Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: column + inset * 2),
                child: child,
              ),
            ),
    );
  }
}

/// 當原生會話隸屬某個活躍團隊時，在頂欄正下方呈現的折返條：點擊一鍵回到團隊群聊視圖。
class _TeamReturnStrip extends StatelessWidget {
  const _TeamReturnStrip({required this.team, required this.onReturn, this.canWatchdog = false});

  final TeamSummary team;
  final VoidCallback onReturn;
  final bool canWatchdog;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final alerts = team.alertCountFor(watchdogEnabled: canWatchdog);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onReturn,
      child: Container(
        height: 32 * k,
        padding: EdgeInsets.symmetric(horizontal: 12 * k),
        decoration: BoxDecoration(
          color: c.brandSoft,
          border: Border(
            bottom: BorderSide(color: mix(c.brand, 0.22, c.border), width: k),
          ),
        ),
        child: Row(
          spacing: 6 * k,
          children: [
            TapIconView(TapIcon.chevronLeft, size: 14 * k, color: c.brand),
            TapIconView(TapIcon.messagesSquare, size: 13 * k, color: c.brand),
            Expanded(
              child: Text(
                '返回团队「${team.name}」',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(11.8, weight: FontWeight.w600, color: c.brand),
              ),
            ),
            if (alerts > 0)
              Container(
                padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1 * k),
                decoration: BoxDecoration(
                  color: mix(c.warning, 0.16, c.bg),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: Text(
                  '$alerts 项待处理',
                  style: TapText.sans(10.5, weight: FontWeight.w600, color: c.warning),
                ),
              )
            else
              Text(
                teamSummaryText(team, watchdogEnabled: canWatchdog),
                style: TapText.sans(11.0, color: c.fg2),
              ),
          ],
        ),
      ),
    );
  }
}

/// 休眠或置頂已停止會話在輸入框上方呈現的緊湊狀態條：提示當前不佔記憶體、發訊息自動喚醒，並提供「立即唤醒」快捷按鈕。
class _HibernatedBanner extends StatelessWidget {
  const _HibernatedBanner({required this.launching, required this.onWake});

  final bool launching;
  final VoidCallback onWake;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final mobile = UiScale.mobileOf(context);
    final style = TapText.sans(
      11.6071,
      height: 17.9911,
      color: c.fg2,
    ).copyWith(leadingDistribution: TextLeadingDistribution.even);
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        margin: EdgeInsets.only(bottom: (mobile ? 6 : 8) * k),
        padding: mobile
            ? EdgeInsets.fromLTRB(10 * k, 6 * k, 8 * k, 6 * k)
            : EdgeInsets.fromLTRB(12 * k, 7 * k, 10 * k, 7 * k),
        decoration: surfaceDecoration(
          context,
          paint: null,
          color: c.surface,
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: Row(
          children: [
            TapIconView(TapIcon.moon, size: 14 * k, color: c.mutedFg),
            SizedBox(width: 7 * k),
            Expanded(child: Text('会话已休眠（当前不占内存） · 发送消息即自动唤醒并接续', style: style)),
            SizedBox(width: 10 * k),
            if (launching)
              Padding(
                padding: EdgeInsets.symmetric(horizontal: 6 * k),
                child: RepaintBoundary(
                  child: Spinner(size: 13 * k, color: c.brand),
                ),
              )
            else
              Semantics(
                container: true,
                child: TapTextButton(label: '立即唤醒', weight: FontWeight.w600, lineHeight: 1.55, onPressed: onWake),
              ),
          ],
        ),
      ),
    );
  }
}

class _SessionMemoryProbe implements ClientSessionMemoryProbe {
  const _SessionMemoryProbe(this._state);

  final _SessionScreenState _state;

  @override
  String get title => _state._team?.summary?.name ?? displayTitle(_state.widget.session);

  @override
  String get agent => _state.widget.session.agent;

  @override
  bool get current => _state._current;

  @override
  bool get terminalShown => _state._terminalShown;

  @override
  int get terminalLines => _state.terminal.bufferedLines;

  @override
  int get terminalMaxLines => _state.terminal.maxLines;

  @override
  int get terminalParagraphs => _state._termKey.currentState?.cachedParagraphCount ?? 0;

  @override
  int get transcriptEvents => _state._feed?.events.list.length ?? 0;

  @override
  int get transcriptItems => _state._feed?.timeline.items.length ?? 0;

  @override
  int get uploadedCount => _state._uploaded.length;

  @override
  int get uploadedBytes => _state._uploadedBytes;

  @override
  bool get webViewMounted => _state._devKey.currentContext != null;

  @override
  bool get shellMounted {
    if (_state._shellDockOpen) return true;
    final inspectorOpen =
        (!_state._mobileLayout && _state._inspectorShown && !_state._shellDocked) ||
        (_state._mobileLayout && _state._inspectorRoute != null);
    return inspectorOpen && _state._inspectorView.value.tab == InspectorTab.terminal;
  }

  @override
  void trimBackground() => _state._trimBackgroundResources();
}

/// 供測試核對真正執行深層結構快照（走訪 `capabilities`、`info`、`agents` 等物件內部）的次數。
@visibleForTesting
int debugSessionSpaceDeepCaptureCount = 0;

/// 會話頁與子元件實際讀取的 `space`／`localSpace` 欄位快照：
/// - 先比對物件引用並以 [Expando] 記住每個物件（`capabilities`、`info`、`agents`、`remote`、`server`、
///   專案／終端／團隊／會話清單摘要）的快照結果，同一份資料跨多次通知、多個分頁與本機空間只算一次；
/// - 換成新物件但內容完全相同時結構相等仍為真（重畫 0 次）；
/// - 任一會話頁依賴欄位內容改變時，觸發前景會話頁重畫一次。
@immutable
class SessionSpaceSnapshot {
  const SessionSpaceSnapshot._(
    this._spaceId,
    this._spaceCore,
    this._project,
    this._projectRemoving,
    this._projectMissing,
    this._shells,
    this._dispatched,
    this._team,
    this._workingCount,
    this._waitingCount,
    this._localSpaceId,
    this._localSpaceCore,
    this._ownerProject,
    this._ownerProjectRemoving,
    this._ownerProjectMissing,
    this._localOwnerSessionId,
    this._runningLocalTitles,
  );

  final int _spaceId;
  final _SpaceCoreSnapshot _spaceCore;
  final _DeepSnapshotValue _project;
  final bool _projectRemoving;
  final bool _projectMissing;
  final _DeepSnapshotValue _shells;
  final _DeepSnapshotValue _dispatched;
  final _DeepSnapshotValue _team;
  final int _workingCount;
  final int _waitingCount;
  final int? _localSpaceId;
  final _SpaceCoreSnapshot? _localSpaceCore;
  final _DeepSnapshotValue _ownerProject;
  final bool _ownerProjectRemoving;
  final bool _ownerProjectMissing;
  final String? _localOwnerSessionId;
  final _DeepSnapshotValue _runningLocalTitles;

  static final _spaceMemos = Expando<_SpaceMemo>('SessionSpaceMemo');
  static final _objectSnapshots = Expando<_DeepSnapshotValue>('SessionSpaceObjectSnapshot');

  static _SpaceMemo _memoOf(ServerSpace space) => _spaceMemos[space] ??= _SpaceMemo();

  static _DeepSnapshotValue _captureObject(Object? target, Object? Function() extract) {
    if (target == null) return _DeepSnapshotValue.nullValue;
    try {
      final hit = _objectSnapshots[target];
      if (hit != null) return hit;
    } catch (_) {
      // const 字面量在部分執行環境不可掛載 Expando，由外層 _SpaceMemo 的 identical 引用快取兜底。
    }
    debugSessionSpaceDeepCaptureCount++;
    final built = _DeepSnapshotValue.captureUncached(extract());
    try {
      _objectSnapshots[target] = built;
    } catch (_) {}
    return built;
  }

  factory SessionSpaceSnapshot.capture(Session session, ServerSpace space, [ServerSpace? localSpace]) {
    final memo = _memoOf(space);
    final core = memo.coreOf(space);
    final project = memo.projectOf(space.projects, session.projectId);
    final shells = memo.shellsOfSession(space.shells, session.id);
    final sessionsIdx = memo.sessionsOf(space.sessions);
    final dispatched = sessionsIdx.dispatchedOf(session.id);
    final teamId = session.teamId;
    final team = (teamId == null || teamId.isEmpty) ? _DeepSnapshotValue.nullValue : memo.teamOf(space.teams, teamId);

    final distinctLocal = localSpace != null && !identical(localSpace, space);
    final localMemo = localSpace == null ? null : (distinctLocal ? _memoOf(localSpace) : memo);
    final localCore = (distinctLocal && localMemo != null) ? localMemo.coreOf(localSpace) : null;

    final ownerProjectId = session.ownerProjectId;
    _DeepSnapshotValue ownerProject = _DeepSnapshotValue.nullValue;
    var ownerRemoving = false;
    var ownerMissing = false;
    String? localOwnerSessionId;
    _DeepSnapshotValue runningLocalTitles = _DeepSnapshotValue.emptyList;
    if (localSpace != null && localMemo != null && ownerProjectId != null) {
      ownerProject = localMemo.ownerProjectOf(localSpace.projects, ownerProjectId);
      ownerRemoving = localSpace.isProjectRemoving(ownerProjectId);
      ownerMissing = localSpace.isProjectMissing(ownerProjectId);
      final localSessionsIdx = localMemo.sessionsOf(localSpace.sessions);
      final ownerSessions = localSessionsIdx.localOwnerSessionsOf(ownerProjectId);
      localOwnerSessionId = ownerSessions.$1;
      runningLocalTitles = ownerSessions.$2;
    }

    return SessionSpaceSnapshot._(
      identityHashCode(space),
      core,
      project,
      space.isProjectRemoving(session.projectId),
      space.isProjectMissing(session.projectId),
      shells,
      dispatched,
      team,
      sessionsIdx.working,
      sessionsIdx.waiting,
      localSpace == null ? null : identityHashCode(localSpace),
      localCore,
      ownerProject,
      ownerRemoving,
      ownerMissing,
      localOwnerSessionId,
      runningLocalTitles,
    );
  }

  static List<Object?> _extractBackendInfo(BackendInfo info) => [
    info.backendId,
    info.host,
    info.name,
    info.icon,
    info.version,
    info.webCommit,
    info.webVersion,
    info.webMode,
    info.user?.name,
    info.user?.root,
    info.os,
    info.arch,
    info.bootedAt,
    info.protocolVersion,
    info.listenAddress,
    info.lanAddresses,
    info.compat.coreApiLevel,
    info.compat.minClientLevel,
    info.compat.minClientVersion,
    info.compat.channel,
    info.compat.known,
    info.hasMemoryGuard,
    info.capabilities,
    [for (final agent in info.agents) agent.json],
  ];

  static List<Object?> _extractRemote(RemoteServer remote) => [
    remote.id,
    remote.name,
    remote.url,
    remote.backendId,
    remote.host,
    remote.version,
    remote.os,
    remote.arch,
    remote.icon,
    remote.remoteName,
    remote.remoteIcon,
    remote.state,
    remote.error,
    remote.kernelPool,
    remote.kernelPoolReverse,
    remote.pairing != null,
  ];

  static List<Object?> _extractServer(Server server) => [
    server.id,
    server.name,
    server.address,
    server.icon,
    server.off,
    server.selected,
    server.activeRouteKey,
    server.connectAddress,
    server.displayAddress,
    server.usesBridgedRoute,
  ];

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is SessionSpaceSnapshot &&
          _spaceId == other._spaceId &&
          _localSpaceId == other._localSpaceId &&
          _workingCount == other._workingCount &&
          _waitingCount == other._waitingCount &&
          _projectRemoving == other._projectRemoving &&
          _projectMissing == other._projectMissing &&
          _ownerProjectRemoving == other._ownerProjectRemoving &&
          _ownerProjectMissing == other._ownerProjectMissing &&
          _localOwnerSessionId == other._localOwnerSessionId &&
          _spaceCore == other._spaceCore &&
          _localSpaceCore == other._localSpaceCore &&
          _project == other._project &&
          _shells == other._shells &&
          _dispatched == other._dispatched &&
          _team == other._team &&
          _ownerProject == other._ownerProject &&
          _runningLocalTitles == other._runningLocalTitles);

  @override
  int get hashCode => Object.hash(
    _spaceId,
    _spaceCore,
    _project,
    _projectRemoving,
    _projectMissing,
    _shells,
    _dispatched,
    _team,
    _workingCount,
    _waitingCount,
    _localSpaceId,
    _localSpaceCore,
    _ownerProject,
    _ownerProjectRemoving,
    _ownerProjectMissing,
    _localOwnerSessionId,
    _runningLocalTitles,
  );
}

@immutable
class _SpaceCoreSnapshot {
  const _SpaceCoreSnapshot({
    required this.capabilities,
    required this.info,
    required this.agents,
    required this.infoError,
    required this.bootedAt,
    required this.link,
    required this.linkReason,
    required this.hasEvents,
    required this.relay,
    required this.direct,
    required this.remote,
    required this.server,
  });

  final _DeepSnapshotValue capabilities;
  final _DeepSnapshotValue info;
  final _DeepSnapshotValue agents;
  final String? infoError;
  final int? bootedAt;
  final Link link;
  final String? linkReason;
  final bool hasEvents;
  final String? relay;
  final bool direct;
  final _DeepSnapshotValue remote;
  final _DeepSnapshotValue server;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is _SpaceCoreSnapshot &&
          infoError == other.infoError &&
          bootedAt == other.bootedAt &&
          link == other.link &&
          linkReason == other.linkReason &&
          hasEvents == other.hasEvents &&
          relay == other.relay &&
          direct == other.direct &&
          capabilities == other.capabilities &&
          info == other.info &&
          agents == other.agents &&
          remote == other.remote &&
          server == other.server);

  @override
  int get hashCode => Object.hash(
    capabilities,
    info,
    agents,
    infoError,
    bootedAt,
    link,
    linkReason,
    hasEvents,
    relay,
    direct,
    remote,
    server,
  );
}

/// 依附於單一 [ServerSpace] 實例的引用快取：所有欄位先比 `identical`，未換新物件時 O(1) 直接複用既有快照。
class _SpaceMemo {
  Object? _capabilitiesRef;
  _DeepSnapshotValue _capabilitiesVal = _DeepSnapshotValue.nullValue;

  BackendInfo? _infoRef;
  bool _infoInit = false;
  _DeepSnapshotValue _infoVal = _DeepSnapshotValue.nullValue;

  Object? _agentsRef;
  _DeepSnapshotValue _agentsVal = _DeepSnapshotValue.nullValue;

  RemoteServer? _remoteRef;
  bool _remoteInit = false;
  _DeepSnapshotValue _remoteVal = _DeepSnapshotValue.nullValue;

  Server? _serverRef;
  _DeepSnapshotValue _serverVal = _DeepSnapshotValue.nullValue;

  _SpaceCoreSnapshot? _coreVal;

  List<Project>? _projectsRef;
  Map<String, _DeepSnapshotValue> _projectsById = const {};
  Map<String, _DeepSnapshotValue> _ownerProjectsById = const {};

  Map<String, Session>? _shellsRef;
  Map<String, _DeepSnapshotValue> _shellsByParent = const {};

  List<TeamSummary>? _teamsRef;
  Map<String, _DeepSnapshotValue> _teamsById = const {};

  List<Session>? _sessionsRef;
  _SessionsSnapshotIndex? _sessionsIndex;

  _SpaceCoreSnapshot coreOf(ServerSpace space) {
    var changed = _coreVal == null;
    if (!identical(_capabilitiesRef, space.capabilities)) {
      _capabilitiesRef = space.capabilities;
      _capabilitiesVal = SessionSpaceSnapshot._captureObject(space.capabilities, () => space.capabilities);
      changed = true;
    }
    if (!_infoInit || !identical(_infoRef, space.info)) {
      _infoInit = true;
      _infoRef = space.info;
      final info = space.info;
      _infoVal = info == null
          ? _DeepSnapshotValue.nullValue
          : SessionSpaceSnapshot._captureObject(info, () => SessionSpaceSnapshot._extractBackendInfo(info));
      changed = true;
    }
    if (!identical(_agentsRef, space.agents)) {
      _agentsRef = space.agents;
      _agentsVal = SessionSpaceSnapshot._captureObject(space.agents, () => space.agents);
      changed = true;
    }
    if (!_remoteInit || !identical(_remoteRef, space.remote)) {
      _remoteInit = true;
      _remoteRef = space.remote;
      final remote = space.remote;
      _remoteVal = remote == null
          ? _DeepSnapshotValue.nullValue
          : SessionSpaceSnapshot._captureObject(remote, () => SessionSpaceSnapshot._extractRemote(remote));
      changed = true;
    }
    if (!identical(_serverRef, space.server)) {
      _serverRef = space.server;
      _serverVal = SessionSpaceSnapshot._captureObject(
        space.server,
        () => SessionSpaceSnapshot._extractServer(space.server),
      );
      changed = true;
    }
    final hasEvents = space.events != null;
    final prev = _coreVal;
    if (!changed &&
        prev != null &&
        prev.infoError == space.infoError &&
        prev.bootedAt == space.bootedAt &&
        prev.link == space.link &&
        prev.linkReason == space.linkReason &&
        prev.hasEvents == hasEvents &&
        prev.relay == space.relay &&
        prev.direct == space.direct) {
      return prev;
    }
    return _coreVal = _SpaceCoreSnapshot(
      capabilities: _capabilitiesVal,
      info: _infoVal,
      agents: _agentsVal,
      infoError: space.infoError,
      bootedAt: space.bootedAt,
      link: space.link,
      linkReason: space.linkReason,
      hasEvents: hasEvents,
      relay: space.relay,
      direct: space.direct,
      remote: _remoteVal,
      server: _serverVal,
    );
  }

  void _ensureProjects(List<Project> projects) {
    if (identical(_projectsRef, projects)) return;
    _projectsRef = projects;
    if (projects.isEmpty) {
      _projectsById = const {};
      _ownerProjectsById = const {};
      return;
    }
    final byId = <String, _DeepSnapshotValue>{};
    final ownerById = <String, _DeepSnapshotValue>{};
    for (final p in projects) {
      byId[p.id] = _DeepSnapshotValue.captureUncached([p.id, p.name, p.path, p.server]);
      ownerById[p.id] = _DeepSnapshotValue.captureUncached([p.id, p.name, p.path]);
    }
    _projectsById = byId;
    _ownerProjectsById = ownerById;
  }

  _DeepSnapshotValue projectOf(List<Project> projects, String projectId) {
    if (projects.isEmpty) return _DeepSnapshotValue.nullValue;
    _ensureProjects(projects);
    return _projectsById[projectId] ?? _DeepSnapshotValue.nullValue;
  }

  _DeepSnapshotValue ownerProjectOf(List<Project> projects, String projectId) {
    if (projects.isEmpty) return _DeepSnapshotValue.nullValue;
    _ensureProjects(projects);
    return _ownerProjectsById[projectId] ?? _DeepSnapshotValue.nullValue;
  }

  _DeepSnapshotValue shellsOfSession(Map<String, Session> shells, String sessionId) {
    if (shells.isEmpty) return _DeepSnapshotValue.emptyList;
    if (!identical(_shellsRef, shells)) {
      _shellsRef = shells;
      final parents = <String>{
        for (final sh in shells.values)
          if (sh.parent != null && sh.parent!.isNotEmpty) sh.parent!,
      };
      _shellsByParent = {
        for (final parentId in parents)
          parentId: _DeepSnapshotValue.captureUncached([
            for (final sh in shellsOf(shells.values, parentId))
              [sh.id, sh.status, sh.title, sh.terminalTitle, sh.parent, sh.replaces],
          ]),
      };
    }
    return _shellsByParent[sessionId] ?? _DeepSnapshotValue.emptyList;
  }

  _DeepSnapshotValue teamOf(List<TeamSummary> teams, String teamId) {
    if (teams.isEmpty) return _DeepSnapshotValue.nullValue;
    if (!identical(_teamsRef, teams)) {
      _teamsRef = teams;
      _teamsById = {
        for (final team in teams)
          team.id: _DeepSnapshotValue.captureUncached([
            team.id,
            team.name,
            team.projectId,
            team.effectiveLeaderSessionId,
            team.primaryLeaderSessionId,
            team.status,
            team.archived,
            team.lastSeq,
            team.revision,
            team.verifyRequestRevision,
            team.leadershipEpoch,
            team.members.length,
          ]),
      };
    }
    return _teamsById[teamId] ?? _DeepSnapshotValue.nullValue;
  }

  _SessionsSnapshotIndex sessionsOf(List<Session> sessions) {
    final prev = _sessionsIndex;
    if (prev != null && identical(_sessionsRef, sessions)) return prev;
    _sessionsRef = sessions;
    return _sessionsIndex = _SessionsSnapshotIndex.of(sessions);
  }
}

/// 同一份 `space.sessions` 清單在單次通知內共用的索引：工作計數只掃描一次，派出子會話與本機專案會話按需記住。
class _SessionsSnapshotIndex {
  _SessionsSnapshotIndex._({
    required this.sessions,
    required this.working,
    required this.waiting,
    required this.hasDispatchLinks,
  });

  factory _SessionsSnapshotIndex.of(List<Session> sessions) {
    var hasDispatchLinks = false;
    for (var i = 0; i < sessions.length; i++) {
      final s = sessions[i];
      if (s.origin != null || s.parent != null || s.reviewOf != null) {
        hasDispatchLinks = true;
        break;
      }
    }
    final counts = workCounts(sessions);
    return _SessionsSnapshotIndex._(
      sessions: sessions,
      working: counts.working,
      waiting: counts.waiting.length,
      hasDispatchLinks: hasDispatchLinks,
    );
  }

  final List<Session> sessions;
  final int working;
  final int waiting;
  final bool hasDispatchLinks;
  Map<String, _DeepSnapshotValue>? _dispatchedBySession;
  Map<String, (String?, _DeepSnapshotValue)>? _localOwnerByProject;

  _DeepSnapshotValue dispatchedOf(String sessionId) {
    if (!hasDispatchLinks) return _DeepSnapshotValue.emptyList;
    final cache = _dispatchedBySession ??= <String, _DeepSnapshotValue>{};
    final hit = cache[sessionId];
    if (hit != null) return hit;
    final children = dispatchedFrom(sessions, sessionId, sessionId);
    final built = children.isEmpty
        ? _DeepSnapshotValue.emptyList
        : _DeepSnapshotValue.captureUncached([
            for (final child in children)
              [
                child.id,
                child.status,
                child.exitCode,
                child.aside,
                child.title,
                child.name,
                child.topic,
                child.agent,
                child.reviewOf,
                child.replaces,
                child.hiddenAt,
                child.cli?.state,
                child.cli?.step,
                child.approval?.id,
                child.pendingApprovalCount,
              ],
          ]);
    return cache[sessionId] = built;
  }

  (String?, _DeepSnapshotValue) localOwnerSessionsOf(String ownerProjectId) {
    final cache = _localOwnerByProject ??= <String, (String?, _DeepSnapshotValue)>{};
    if (cache.containsKey(ownerProjectId)) return cache[ownerProjectId]!;
    final localId = poolLocalProjectSession(ownerProjectId, sessions)?.id;
    final titles = poolRunningLocalProjectSessionTitles(ownerProjectId, sessions);
    final titlesVal = titles.isEmpty ? _DeepSnapshotValue.emptyList : _DeepSnapshotValue.captureUncached(titles);
    return cache[ownerProjectId] = (localId, titlesVal);
  }
}

/// 將可變的 `Map`／`List` 深拷貝為不可變結構值並支援結構相等比對，避免 Dart `List.==` 參考誤判。
@immutable
class _DeepSnapshotValue {
  const _DeepSnapshotValue._(this.raw, this._hash);

  static const nullValue = _DeepSnapshotValue._(null, 0);
  static const emptyList = _DeepSnapshotValue._(<_DeepSnapshotValue>[], 1);

  final Object? raw;
  final int _hash;

  factory _DeepSnapshotValue.captureUncached(Object? input) {
    if (input == null) return nullValue;
    if (input is Map) {
      if (input.isEmpty) return const _DeepSnapshotValue._(<MapEntry<String, _DeepSnapshotValue>>[], 2);
      final keys = input.keys.map((k) => '$k').toList()..sort();
      final entries = <MapEntry<String, _DeepSnapshotValue>>[
        for (final key in keys) MapEntry(key, _DeepSnapshotValue.captureUncached(input[key])),
      ];
      return _DeepSnapshotValue._(
        entries,
        Object.hashAll([for (final e in entries) Object.hash(e.key, e.value._hash)]),
      );
    }
    if (input is Iterable) {
      final list = input is List ? input : input.toList(growable: false);
      if (list.isEmpty) return emptyList;
      final items = <_DeepSnapshotValue>[for (final item in list) _DeepSnapshotValue.captureUncached(item)];
      return _DeepSnapshotValue._(items, Object.hashAll([for (final item in items) item._hash]));
    }
    return _DeepSnapshotValue._(input, input.hashCode);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _DeepSnapshotValue || _hash != other._hash) return false;
    final a = raw;
    final b = other.raw;
    if (identical(a, b)) return true;
    if (a is List<_DeepSnapshotValue> && b is List<_DeepSnapshotValue>) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) return false;
      }
      return true;
    }
    if (a is List<MapEntry<String, _DeepSnapshotValue>> && b is List<MapEntry<String, _DeepSnapshotValue>>) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (a[i].key != b[i].key || a[i].value != b[i].value) return false;
      }
      return true;
    }
    return a == b;
  }

  @override
  int get hashCode => _hash;
}
