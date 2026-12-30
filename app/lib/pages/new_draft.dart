// 新會話的首頁：沒有打開會話時是這一頁。對應 web/src/NewDraft.tsx 與 styles.css 的 .draft、.draft-hero、.draft-mark、
// .draft-hello、.draft-composer、.draft-picks、.draft-actions、.draft-note、.draft-error、.draft-recent（手機的覆寫約
// 4395 行：標題區撐滿剩下的高度，最近的對話在輸入卡上面，輸入卡在底部；項目、CLI、配置、審批模式與「＋ 方案」一行，
// 模型、思考強度與送出另一行靠右）、.draft-more-toggle、.draft-more（約 10520 行）與 plans.css 的 .draft-plan-tabs、
// .draft-plan-tab、.draft-plan-add、.draft-editing、.draft-plan-start-button。數字照網頁端量的（app/tool/spec/measure.mjs
// 的 draft 情境）。
// - 寫第一句話、選項目目錄與 CLI，按送出：開一個會話（POST /sessions），第一句話排進它的佇列，CLI 準備好就送進去。終端與
//   加進來的 CLI 不寫第一句話，直接打開。
// - 開始時的審批模式、模型（含快速模式）、思考強度照 CLI 的適配器（lib/cli/<id>_options.dart）列出，用啟動參數帶上；
//   「默认」照那一組配置（設定 → Agent）。有兩組以上的配置時多一顆「配置」。
// - 「＋ 方案」：同一句話交給幾個方案（各開一個 worktree，名稱後面加 -a、-b），輸入卡上方一排方案標籤，下方那一排設定
//   選中的方案；統籌等各方案做完後比較改動、做出最終版本（邏輯在 lib/logic/new_draft.dart、plans.dart）。
// - 「更多选项」就地展開：继续最近的对话、在新的 worktree 里（worktree_fields.dart）、启动参数；收起時旁邊寫出選了什麼。
// - 「接着之前的对话」：這個項目（本機的）在 CLI 裡最近、還沒在 Tap-Code 開著的幾段，點了接著做。手機上與電腦收起會話欄
//   時才列（看得到會話欄時它們本來就在會話欄裡）。
// - 「添加项目…」打開獨立分步頁（add_project_page.dart），「历史对话」打開新会话頁（new_session.dart）。
// - 插件槽跟會話的輸入卡同一套（lib/plugins/composer_addons.dart，網頁端的 useComposerAddons）：浮在輸入卡右上方的提示、
//   有字時輸入框下方的預覽、送出鍵左邊的工具鍵（終端與加進來的 CLI 沒有），開始會話前照順序交給各插件處理（例如發送
//   前自動轉為繁體）。首頁沒有會話 ID，插件讀設定照選中項目所在的那台；換了 CLI、那台就重建插件。
// 電腦版沿用手機版的輸入卡排法並放大。回車照設定的「回车发送」（網頁端 NewDraft.tsx 的 onKeyDown 與 enterKeyHint），滑鼠操作時提示裡寫出怎麼送出。
import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb, listEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../api/api.dart' show Api, ApiError;
import '../api/models.dart';
import '../cli/index.dart' show StartOptions, StartPatch, resolveLaunchContextWindow, startArgs;
import '../logic/agent_kinds.dart';
import '../logic/composer.dart'
    show
        Pill,
        SlashCommand,
        commandsFromJson,
        folderUploadNotice,
        insertedCommand,
        mergeCommands,
        normalizeSlashCommand,
        noteUploadPath,
        pillsOf,
        replaceRef,
        slashMatches,
        spacedRefs,
        splitUploadRefs,
        stagedUploadPath,
        uploadMimeOf,
        uploadName,
        withoutRange;
import '../logic/format.dart' show relativeTime;
import '../logic/new_draft.dart';
import '../logic/new_session.dart' show HistoryItem, basename, historyItems, resumeArgs, shortPath;
import '../logic/pill_field.dart';
import '../logic/plans.dart';
import '../logic/pool.dart';
import '../logic/pool_guide.dart';
import '../logic/servers.dart' show isIdleDisconnected;
import '../logic/view_prefs.dart' show sendHint;
import '../logic/worktree.dart';
import '../logic/worktree_setup.dart';
import '../logic/github_issues.dart';
import '../platform/paste_files.dart';
import '../platform/window_chrome.dart';
import '../plugins/composer_addons.dart';
import '../state/notice_feeds.dart' show UpdateFeed;
import '../state/prefs.dart';
import '../state/servers.dart' show Server;
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import '../ui/agent_icon.dart';
import '../ui/controls.dart';
import '../ui/cursor_blink.dart';
import '../ui/drop_menu.dart';
import '../ui/form.dart';
import '../ui/float_portal.dart';
import '../ui/git_notice.dart';
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/notch_frame.dart' show NotchPage;
import '../ui/keyboard_bar.dart' show KeyboardBarAction, KeyboardBarScope, KeyboardLift;
import '../ui/option_menu.dart';
import '../ui/sheet.dart' show showSheet;
import '../ui/theme_part.dart';
import '../ui/theme_surface.dart';
import '../ui/toast.dart' show showToast, showToastIn;
import '../ui/ui_scale.dart';
import '../ui/view_prefs.dart';
import 'history_list.dart' show invalidateHistory;
import 'session/command_sheet.dart' show showCommandSheet;
import 'session/composer.dart' show SplitRow, showFullscreenDraftSheet;
import 'session/composer_pills.dart';
import 'session/drop_hint.dart';
import 'session/image_markup.dart' show showImageMarkup;
import 'session/slash_suggestions.dart';
import 'session/topbar.dart' show MenuButton;
import 'session_tabs.dart' show TabRow;
import 'tab_overview.dart' show MobileTabCountButton, TopbarPullOpenDetector;
import 'settings/pool_authorize_sheet.dart' show showPoolAuthorizeSheet;
import 'settings/pool_guide_page.dart' show openPoolGuide;
import 'settings/pool_invite.dart' show normalizePoolServerUrl;
import 'settings/pool_parts.dart' show PoolBranchChoiceCard;
import 'team/team_member_options.dart' show ContextWindowMenuFooter;
import 'github_issues_sheet.dart';
import 'worktree_fields.dart';
import 'worktree_setup_sheet.dart';

/// 照時段打招呼（web/src/NewDraft.tsx 的 greeting）。
/// 讀 `clock`：截圖測試用 withClock 固定時段，讀 DateTime.now() 時問候會跟著跑測試的時刻變，截圖換個時段就不符。
String greeting([int? hour]) {
  final h = hour ?? clock.now().hour;
  if (h >= 5 && h < 11) return '早上好';
  if (h >= 11 && h < 13) return '中午好';
  if (h >= 13 && h < 18) return '下午好';
  if (h >= 18 && h < 23) return '晚上好';
  return '夜深了';
}

/// 沒指定、找不到時用的 CLI（排第一的那一個，web/src/cli/index.ts 的 DEFAULT_CLI）。
final defaultCli = clis.first.id;

/// `--u`：手機上的介面縮放（預設的介面字號 13 ÷ 14）。
const _u = 13 / 14;

/// 讀過的模型清單（`那台|CLI`）、倉庫資訊（`那台|專案`）、CLI 裡最近的對話（那台）與讀到的時間：網頁端 TanStack Query 的
/// 快取（模型清單、最近的對話 staleTime 60 秒，倉庫資訊 15 秒）。關掉首頁再打開不用重讀。
final _models = <String, ({AgentModels list, int at})>{};
final _bases = <String, ({WorktreeBases? bases, int at})>{};
final _worktreeSetups = <String, ({WorktreeSetupConfig? config, int at})>{};
final _history = <String, ({List<HistoryItem> items, int at})>{};
final _loading = <String>{};

/// 清掉讀過的模型清單、倉庫資訊與最近的對話（測試用）。
void clearDraftCaches() {
  _models.clear();
  _bases.clear();
  _worktreeSetups.clear();
  _history.clear();
  _loading.clear();
}

String _keyOf(ServerSpace space, String what) => '${space.api.address}${space.api.base}|$what';

/// 新會話建立前暫存在記憶體中的待上傳附件（僅存於當次執行記憶體，不寫入磁碟草稿庫）。
class StagedUpload {
  const StagedUpload({required this.virtualPath, required this.name, required this.bytes, this.type});

  final String virtualPath;
  final String name;
  final Uint8List bytes;
  final String? type;
}

/// 新會話草稿的完整配置狀態：保留於工作區，切換會話後返回不遺失，送出或關閉草稿後清空。
class DraftConfig {
  /// 單一上傳檔案大小上限（對齊後端 `uploads::LIMIT` 25 MiB）。
  static const maxSingleUploadBytes = 25 * 1024 * 1024;

  /// 新會話記憶體暫存附件總位元組上限（64 MiB）。
  static const maxTotalStagedBytes = 64 * 1024 * 1024;

  /// 新會話記憶體暫存附件總筆數上限。
  static const maxTotalStagedCount = 20;

  static const _maxUndoUnreferencedCount = 4;
  static const _maxUndoUnreferencedBytes = 16 * 1024 * 1024;

  String? agent;
  String? projectId;

  /// 本地專案的執行位置：`null` 表示「本机」，非空表示在該遠端執行內核（`serverId`）上以副本執行。
  String? executionServerId;

  /// 本次遠端池化執行請求的冪等鍵管理：同一個分支選擇或封存確認重送複用同一個鍵，換另一個選擇或確認數字更新時換新鍵。
  final PoolExecuteKeyTracker executeKeys = PoolExecuteKeyTracker();

  /// 在 B 上直接以共享副本開會話（`POST /sessions`）的冪等鍵管理。
  final PoolExecuteKeyTracker replicaLaunchKeys = PoolExecuteKeyTracker();

  PoolReplica? replica;
  DraftSetup setup = DraftSetup();
  String? setupAgent;
  bool more = false;
  bool continueLast = false;
  bool worktreeOn = false;
  String worktreeName = '';
  String worktreeBase = '';
  String extra = '';

  /// 按 CLI 記住最近使用的配置、審批模式與思考強度（reset 清空單次草稿時保留）。
  final Map<String, ({String? profile, String mode, String effort})> cliPrefs = {};

  /// 以虛擬相對路徑為鍵的待送出附件暫存表。
  final Map<String, StagedUpload> stagedUploads = {};

  int get totalStagedBytes => stagedUploads.values.fold<int>(0, (sum, entry) => sum + entry.bytes.length);

  /// 暫存一筆待送出附件：先修剪未被 [currentDraft]（及同批次 [activePaths]）引用的舊項目（最多保留最近 4 筆且不超過 16 MiB
  /// 供 `Ctrl+Z`／`Cmd+Z` 撤銷，空間不足時釋放全部未引用項目），仍超過總上限時拋出 413 錯誤。
  void stageUpload(StagedUpload item, {required String currentDraft, Set<String> activePaths = const {}}) {
    if (item.bytes.isEmpty) throw const ApiError('文件是空的', 400);
    if (item.bytes.length > maxSingleUploadBytes) throw const ApiError('文件太大', 413);
    stagedUploads.remove(item.virtualPath);
    final referenced = <String>{for (final pill in pillsOf(currentDraft)) pill.path, ...activePaths};
    final unreferenced = [
      for (final key in stagedUploads.keys)
        if (!referenced.contains(key)) key,
    ];
    if (unreferenced.isNotEmpty) {
      var keptCount = 0;
      var keptBytes = 0;
      final keepUndo = <String>{};
      for (var i = unreferenced.length - 1; i >= 0; i--) {
        final key = unreferenced[i];
        final size = stagedUploads[key]!.bytes.length;
        if (keptCount + 1 <= _maxUndoUnreferencedCount && keptBytes + size <= _maxUndoUnreferencedBytes) {
          keptCount++;
          keptBytes += size;
          keepUndo.add(key);
        }
      }
      for (final key in unreferenced) {
        if (!keepUndo.contains(key)) stagedUploads.remove(key);
      }
    }
    if (stagedUploads.length + 1 > maxTotalStagedCount || totalStagedBytes + item.bytes.length > maxTotalStagedBytes) {
      final evictable = [
        for (final key in stagedUploads.keys)
          if (!referenced.contains(key)) key,
      ];
      for (final key in evictable) {
        stagedUploads.remove(key);
        if (stagedUploads.length + 1 <= maxTotalStagedCount &&
            totalStagedBytes + item.bytes.length <= maxTotalStagedBytes) {
          break;
        }
      }
    }
    if (stagedUploads.length + 1 > maxTotalStagedCount || totalStagedBytes + item.bytes.length > maxTotalStagedBytes) {
      throw const ApiError('待发送附件过多，请先发送或移除部分附件', 413);
    }
    stagedUploads[item.virtualPath] = item;
    noteUploadPath(item.virtualPath);
  }

  /// 釋放所有未在 [currentDraft] 中被引用的暫存附件（例如收到系統記憶體壓力通知時）。
  void pruneUnreferenced(String currentDraft) {
    if (stagedUploads.isEmpty) return;
    final referenced = {for (final pill in pillsOf(currentDraft)) pill.path};
    stagedUploads.removeWhere((path, _) => !referenced.contains(path));
  }

  /// 剝除草稿中僅存在於記憶體 [stagedUploads] 的虛擬附件引用，避免未上傳的虛擬路徑寫入磁碟草稿庫跨重啟殘留。
  String withoutStagedRefs(String draft) {
    if (stagedUploads.isEmpty || draft.isEmpty) return draft;
    final pills = pillsOf(draft);
    if (pills.isEmpty) return draft;
    var clean = draft;
    for (var i = pills.length - 1; i >= 0; i--) {
      final pill = pills[i];
      if (stagedUploads.containsKey(pill.path)) {
        clean = withoutRange(clean, pill.from, pill.to);
      }
    }
    return clean;
  }

  /// 選中共享副本準備建立新會話（清除專案與 worktree／多方案）。
  void selectReplica(PoolReplica value) {
    replica = value;
    projectId = null;
    executionServerId = null;
    executeKeys.reset();
    replicaLaunchKeys.reset();
    worktreeOn = false;
    worktreeName = '';
    worktreeBase = '';
    setup.plans = 1;
  }

  void reset({Set<String> keepStagedPaths = const {}}) {
    agent = null;
    projectId = null;
    executionServerId = null;
    executeKeys.reset();
    replicaLaunchKeys.reset();
    replica = null;
    setup = DraftSetup();
    setupAgent = null;
    more = false;
    continueLast = false;
    worktreeOn = false;
    worktreeName = '';
    worktreeBase = '';
    extra = '';
    if (keepStagedPaths.isEmpty) {
      stagedUploads.clear();
    } else {
      stagedUploads.removeWhere((path, _) => !keepStagedPaths.contains(path));
    }
  }
}

class NewDraft extends StatefulWidget {
  const NewDraft({
    super.key,
    required this.workspace,
    required this.text,
    required this.agent,
    required this.projectId,
    required this.waiting,
    required this.onMenu,
    this.onMenuLongPress,
    required this.onCreated,
    required this.onMissing,
    this.config,
    this.onPick,
    this.onHistory,
    this.onAddProject,
    this.hello,
    this.prefs,
    this.suggestName = suggestWorktreeName,
    this.plugins,
    this.tabs,
    this.updates,
    this.onNewTeam,
    this.focusToken = 0,
  });

  /// 草稿配置容器（工作區持有，切換會話再回來完整保留已選項目、CLI、模型、思考強度、審批模式、Worktree 與多方案設定）。
  final DraftConfig? config;

  /// 外層遞增此計數時聚焦首頁輸入框（例如從「添加项目」點擊「在此项目开始会话」返回）。
  final int focusToken;

  /// 「新建团队协作」快捷入口；未提供時不渲染，保持無團隊情境零像素變動。
  final VoidCallback? onNewTeam;

  /// 電腦上的標籤列（session_tabs.dart）：有給時最上面一列是標籤列（「新会话」是最後一個標籤），不畫「新会话」那一列。
  final Widget? tabs;

  /// 本機的更新摘要：手機上選單鈕沒有角標時，有新版可以更新就畫一個小點（網頁端 App.tsx 的 updateDot）；電腦版不給。
  final UpdateFeed? updates;

  final Workspace workspace;

  /// 第一句話（工作區拿著：關掉再打開還在）。
  final TextEditingController text;

  /// 上次選的 CLI 與項目目錄。
  final String? agent;
  final String? projectId;
  final int waiting;

  /// 打開會話欄（手機）；電腦版是 null。
  final VoidCallback? onMenu;

  /// 手機頂欄選單鈕長按（有待處理項時直接跳轉下一條）。
  final VoidCallback? onMenuLongPress;

  /// 開好了：打開那個會話（同時做幾個方案時是方案 A，其他的已經在會話欄裡），記住這次選的 CLI 與項目目錄。
  final void Function(Session session) onCreated;
  final ValueChanged<String> onMissing;

  /// 選了別的 CLI 或項目目錄：記住（下次預設選它們）。
  final void Function({String? agent, String? projectId})? onPick;

  /// 「历史对话」：打開新会话頁的「历史对话」（範圍是這裡選著的項目）。沒給時先提示。
  final VoidCallback? onHistory;

  /// 「添加项目…」：打開獨立分步頁新增專案。沒給時先提示。
  final VoidCallback? onAddProject;

  /// 問候語（測試用；沒給時照現在的時段）。
  final String? hello;

  /// 這台的偏好：電腦上會話欄收著時才列「接着之前的对话」（網頁端照頂欄有沒有選單鈕）。沒給時當成會話欄開著。
  final Prefs? prefs;

  /// 預填的 worktree 名稱（測試用固定的）。
  final String Function() suggestName;

  /// 上輸入卡的插件（測試用；沒給時照 [composerPlugins]）。
  final List<ComposerPlugin>? plugins;

  @override
  State<NewDraft> createState() => _NewDraftState();
}

/// 這一頁這一刻的狀況（網頁端 NewDraft 每次畫的時候算的那些）：送出時照同一份算。
class _Now {
  _Now({
    required this.project,
    this.replica,
    required this.space,
    this.executionServerId,
    this.localShare,
    this.remoteAuthorized = true,
    required this.agent,
    required this.usable,
    required this.choices,
    required this.bases,
    required this.planned,
    required this.worktreeOn,
    required this.resumeOn,
    required this.extra,
    required this.args,
    required this.worktreeProblem,
    required this.book,
    required this.menus,
  });

  final Project? project;
  final PoolReplica? replica;
  final ServerSpace? space;
  final String? executionServerId;
  final PoolShare? localShare;
  final bool remoteAuthorized;
  final String? agent;

  bool get remoteExecution => executionServerId != null && executionServerId!.isNotEmpty;

  /// 那台能用的 CLI。
  final List<String> usable;

  /// 方案能選的 CLI（看得出忙閒、能排隊的）。
  final List<String> choices;

  /// 項目的倉庫資訊（還沒讀到是 null）。
  final WorktreeBases? bases;
  final bool planned;
  final bool worktreeOn;
  final bool resumeOn;
  final List<String> extra;

  /// 方案 A 開始時帶的參數。
  final List<String> args;
  final String? worktreeProblem;
  final AgentBook book;
  final StartMenus menus;

  bool get shell => agent != null && isShell(agent!);

  /// 終端與加進來的 CLI：不寫第一句話，在項目目錄裡直接打開。
  bool get plain => agent != null && terminalLike(agent!);

  bool get planRepo => bases?.repo == true;
  bool get planReady => planRepo && (bases?.commits ?? false);
}

class _NewDraftState extends State<NewDraft> {
  final _focus = FocusNode();

  /// 打開時打一次招呼，開著的時候不跟著時間變。
  late final _hello = widget.hello ?? greeting();
  var _sending = false;
  var _error = '';
  var _pendingNotice = '';
  var _preparingWorktree = false;
  Timer? _worktreeHintTimer;
  var _replicaErrorRetryable = false;
  PoolBranchChoicePrompt? _branchChoice;
  String? _branchChoiceError;
  String? _branchChoiceBusyMode;
  PoolBranchChoice? _pendingBranchChoice;
  PoolArchivePrompt? _archivePrompt;
  var _archivePromptUpdated = false;
  String? _archiveError;

  /// 送出時正在取得共享副本（或首次同步到遠端）的進度。
  PoolTransfer? _transfer;

  // 核心池共享副本清單（僅當本機開啟 capabilities.kernelPool 時載入）。
  ServerSpace? _poolSpace;
  var _poolLoading = false;
  var _poolGen = 0;
  var _poolReplicas = <PoolReplica>[];
  var _poolServers = <PoolSourceServer>[];
  var _poolAvailable = <String, List<PoolAvailableShare>>{};
  var _poolAvailErrors = <String, String?>{};
  var _localShares = <PoolShare>[];
  var _localPeers = <PoolPeer>[];
  String? _lastAttemptedDraft;
  String? _lastIssuePrompt;

  /// 草稿配置（外層提供 [widget.config] 時共享實例，切去別的會話再回來完整保留）。
  late final DraftConfig _cfg = widget.config ?? DraftConfig();

  String? get _agent => _cfg.agent;
  set _agent(String? value) => _cfg.agent = value;

  String? get _projectId => _cfg.projectId;
  set _projectId(String? value) => _cfg.projectId = value;

  DraftSetup get _setup => _cfg.setup;

  String? get _setupAgent => _cfg.setupAgent;
  set _setupAgent(String? value) => _cfg.setupAgent = value;

  bool get _more => _cfg.more;
  set _more(bool value) => _cfg.more = value;

  bool get _continueLast => _cfg.continueLast;
  set _continueLast(bool value) => _cfg.continueLast = value;

  bool get _worktreeOn => _cfg.worktreeOn;
  set _worktreeOn(bool value) => _cfg.worktreeOn = value;

  late final TextEditingController _worktreeName = TextEditingController(text: _cfg.worktreeName);

  String get _worktreeBase => _cfg.worktreeBase;
  set _worktreeBase(String value) => _cfg.worktreeBase = value;

  late final TextEditingController _extra = TextEditingController(text: _cfg.extra);

  /// 「接着之前的对话」正在打開的那一段（`CLI:對話`）。
  String? _resuming;

  /// 輸入卡上的插件（lib/plugins/composer_addons.dart）與建它們時的 CLI、那台的接口、草稿：換了就重建（網頁端的 hook
  /// 照新的 ComposerContext 重跑）。
  List<ComposerAddon> _addons = const [];
  (String, Api?, TextEditingController)? _addonsFor;

  /// 插件浮在輸入卡右上方的提示（`.zhtw-note-anchor`）：另一層，跟著輸入卡的位置。
  final _notes = OverlayPortalController();
  final _noteLink = LayerLink();
  final _commandMenu = FloatPortalController();
  final _moreKey = GlobalKey(debugLabel: 'draft-more');
  (Api?, String?, String)? _commandScope;
  List<SlashCommand> _commands = const [];
  var _commandSelected = 0;
  String? _commandDraft;
  String? _dismissedCommand;

  final _codes = PillCodes();
  late final _field = PillFieldController(_codes);
  var _syncingField = false;
  var _isPlainAgent = false;
  var _attaching = false;
  final _attachQueue = <({List<DropUpload> files, bool focus})>[];
  Timer? _flashTimer;
  DateTime? _lastOverflowAt;
  Object? _barKey;
  List<KeyboardBarAction> _barActions = const [];

  Workspace get _workspace => widget.workspace;

  void _syncDraftToField() {
    if (_syncingField) return;
    final next = draftToPillFieldValue(_codes, widget.text.value);
    if (next == _field.value) return;
    _syncingField = true;
    try {
      _field.value = next;
    } finally {
      _syncingField = false;
    }
  }

  void _syncFieldToDraft() {
    if (_syncingField) return;
    final next = pillFieldToDraftValue(_codes, _field.value);
    if (next == widget.text.value) return;
    _syncingField = true;
    try {
      widget.text.value = next;
    } finally {
      _syncingField = false;
    }
  }

  void _syncPasteFocus() {
    if (mounted && _focus.hasFocus && !_isPlainAgent && !_sending) {
      PasteFiles.focus(this, _pasteFiles);
    } else {
      PasteFiles.blur(this);
    }
  }

  @override
  void initState() {
    super.initState();
    PasteFiles.listen();
    _cfg.agent ??= widget.agent;
    _cfg.projectId ??= widget.projectId;
    for (final path in _cfg.stagedUploads.keys) {
      noteUploadPath(path);
    }
    _syncDraftToField();
    _field.addListener(_syncFieldToDraft);
    widget.text.addListener(_syncDraftToField);
    widget.text.addListener(_changed);
    _focus.addListener(_changed);
    _worktreeName.addListener(_changed);
    _extra.addListener(_changed);
  }

  @override
  void didUpdateWidget(NewDraft old) {
    super.didUpdateWidget(old);
    // 外面換了要選的項目或 CLI（會話欄資料夾的「+」、新增好的項目、結束的會話的「新会话」）：照著選上。
    if (widget.projectId != old.projectId && widget.projectId != null && _cfg.replica == null) {
      _setProject(widget.projectId!);
    }
    if (widget.agent != old.agent && widget.agent != null) _agent = widget.agent;
    if (widget.focusToken != old.focusToken) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
    if (widget.text != old.text) {
      old.text.removeListener(_syncDraftToField);
      old.text.removeListener(_changed);
      _syncDraftToField();
      widget.text.addListener(_syncDraftToField);
      widget.text.addListener(_changed);
    }
  }

  @override
  void dispose() {
    _flashTimer?.cancel();
    _worktreeHintTimer?.cancel();
    PasteFiles.blur(this);
    _poolSpace?.unlisten(_onPoolEvent);
    _field.removeListener(_syncFieldToDraft);
    _field.dispose();
    widget.text.removeListener(_syncDraftToField);
    widget.text.removeListener(_changed);
    _dropAddons();
    _focus.dispose();
    _worktreeName.dispose();
    _extra.dispose();
    super.dispose();
  }

  void _onPoolEvent(Map<String, dynamic> message) {
    final event = PoolEvent.fromMessage(message);
    if (event != null && (event.affectsReplicas || event.affectsShares) && _poolSpace != null) {
      unawaited(_loadPoolReplicas(_poolSpace!));
    }
  }

  void _syncPoolReplicas(ServerSpace? local) {
    final supported = local != null && local.capabilities['kernelPool'] == true;
    if (!supported) {
      if (_poolSpace != null) {
        _poolSpace!.unlisten(_onPoolEvent);
        _poolSpace = null;
        _poolReplicas = const [];
        _poolServers = const [];
        _poolAvailable = const {};
        _poolAvailErrors = const {};
        _localShares = const [];
        _localPeers = const [];
      }
      return;
    }
    if (_poolSpace != local) {
      _poolSpace?.unlisten(_onPoolEvent);
      _poolSpace = local;
      local.listen(_onPoolEvent);
      unawaited(_loadPoolReplicas(local));
    }
  }

  Future<void> _loadPoolReplicas(ServerSpace local) async {
    if (_poolLoading && _poolSpace == local) return;
    final gen = ++_poolGen;
    _poolLoading = true;
    try {
      final poolApi = PoolApi(local.api);
      final sharesFuture = poolApi.listShares().then((s) => s.shares).catchError((_) => _localShares);
      final peersFuture = poolApi.listPeers().catchError((_) => _localPeers);
      final list = await poolApi.listReplicas().catchError(
        (_) => const PoolReplicasList(replicas: [], servers: [], writable: false),
      );
      final shares = await sharesFuture;
      final peers = await peersFuture;
      if (!mounted || gen != _poolGen) return;
      final nextAvailable = <String, List<PoolAvailableShare>>{};
      final nextErrors = <String, String?>{};
      await Future.wait([
        for (final server in list.servers)
          if (server.paired && server.connected)
            poolApi
                .listAvailableFromServer(server.id)
                .then<void>(
                  (avail) {
                    nextAvailable[server.id] = avail;
                  },
                  onError: (Object err) {
                    nextErrors[server.id] = err is ApiError ? err.code : 'unknown';
                  },
                ),
      ]);
      if (!mounted || gen != _poolGen) return;
      setState(() {
        _poolReplicas = list.replicas;
        _poolServers = list.servers;
        _poolAvailable = nextAvailable;
        _poolAvailErrors = nextErrors;
        _localShares = shares;
        _localPeers = peers;
      });
    } catch (_) {
      // 讀不到核心池清單時維持現狀，不干擾普通專案新會話。
    } finally {
      if (gen == _poolGen) _poolLoading = false;
    }
  }

  List<({PoolReplica replica, String effectiveState})> _selectableSharedReplicas() {
    final local = _workspace.spaces.firstOrNull;
    if (local == null || local.capabilities['kernelPool'] != true) return const [];
    final serversById = {for (final s in _poolServers) s.id: s};
    final usable = usableReplicasForNewSession(
      _poolReplicas,
      serversById: serversById,
      availableByServer: _poolAvailable,
      availableErrorCodeByServer: _poolAvailErrors,
    );
    final knownKeys = {for (final r in _poolReplicas) '${r.serverId}:${r.folderId}'};
    final extra = <({PoolReplica replica, String effectiveState})>[];
    for (final server in _poolServers) {
      final shares = _poolAvailable[server.id];
      if (shares == null) continue;
      for (final share in shares) {
        if (share.state != 'active') continue;
        if (knownKeys.contains('${server.id}:${share.id}')) continue;
        extra.add((
          replica: PoolReplica(
            id: '',
            serverId: server.id,
            folderId: share.id,
            name: share.name,
            path: '',
            state: 'not_cloned',
            epoch: share.epoch,
            serverName: server.name,
            remoteHead: share.head,
          ),
          effectiveState: 'not_cloned',
        ));
      }
    }
    return [...usable, ...extra];
  }

  void _changed() {
    _cfg.worktreeName = _worktreeName.text;
    _cfg.extra = _extra.text;
    _syncPasteFocus();
    final draft = widget.text.text;
    if (!_sending && _lastAttemptedDraft != null && draft != _lastAttemptedDraft) {
      _cfg.executeKeys.reset();
      _lastAttemptedDraft = null;
    }
    if (draft != _commandDraft) {
      _commandDraft = draft;
      _commandSelected = 0;
      _dismissedCommand = null;
    }
    if (mounted) setState(() {});
  }

  void _noticeError(String message) {
    _flashTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _error = message;
      _replicaErrorRetryable = false;
    });
  }

  void _flashError(String message) {
    _flashTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _error = message;
      _replicaErrorRetryable = false;
    });
    if (message.isEmpty) return;
    _flashTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _error == message) {
        setState(() => _error = '');
      }
    });
  }

  Future<void> _pickAttachments(bool images) async {
    if (_sending || _isPlainAgent) return;
    final List<PlatformFile> picked;
    try {
      picked = await pickUploads(images: images);
    } catch (error) {
      _noticeError('无法打开文件选择：$error');
      return;
    }
    if (picked.isEmpty || !mounted) return;
    await _enqueueAttachments([
      for (final file in picked)
        (
          name: file.name,
          type: uploadMimeOf(file.name),
          isDirectory: false,
          read: () async {
            final knownLength = file.lengthSync() ?? await file.length();
            if (knownLength != null && knownLength > DraftConfig.maxSingleUploadBytes) {
              throw const ApiError('文件太大', 413);
            }
            final bytes = await file.readAsBytes();
            if (bytes.isEmpty) throw const ApiError('文件是空的', 400);
            if (bytes.length > DraftConfig.maxSingleUploadBytes) {
              throw const ApiError('文件太大', 413);
            }
            return bytes;
          },
        ),
    ]);
  }

  void _pasteFiles(List<PastedFile> files) {
    if (files.isEmpty || _sending || _isPlainAgent) return;
    unawaited(_enqueueAttachments([for (final file in files) dropUploadOfPasted(file)]));
  }

  void _dropFiles(List<DropUpload> files) {
    if (files.isEmpty || _sending || _isPlainAgent) return;
    unawaited(_enqueueAttachments(files, focus: !UiScale.touchOf(context)));
  }

  Future<void> _enqueueAttachments(List<DropUpload> files, {bool focus = true}) async {
    if (files.isEmpty) return;
    _attachQueue.add((files: files, focus: focus));
    if (_attaching) return;
    setState(() => _attaching = true);
    try {
      while (_attachQueue.isNotEmpty && mounted) {
        final batch = _attachQueue.removeAt(0);
        await _stageBatch(batch.files, focus: batch.focus);
      }
    } finally {
      _attachQueue.clear();
      if (mounted) setState(() => _attaching = false);
    }
  }

  Future<void> _stageBatch(List<DropUpload> files, {bool focus = true}) async {
    final hasFolders = files.any((file) => file.isDirectory);
    final regular = [
      for (final file in files)
        if (!file.isDirectory) file,
    ];
    if (regular.isEmpty) {
      if (hasFolders) _flashError(folderUploadNotice(hasRegularFiles: false));
      return;
    }
    _flashTimer?.cancel();
    if (_error.isNotEmpty && !_replicaErrorRetryable) {
      setState(() => _error = '');
    }
    String? lastError;
    final refs = <String>[];
    final batchPaths = <String>{};
    final agent = _derive().agent;
    final adapter = agent == null ? null : cliOf(agent);
    for (final file in regular) {
      try {
        final bytes = await file.read();
        if (bytes.isEmpty) throw const ApiError('文件是空的', 400);
        if (bytes.length > DraftConfig.maxSingleUploadBytes) throw const ApiError('文件太大', 413);
        final cleanName = file.name.trim().isEmpty ? 'file' : file.name;
        final virtualPath = stagedUploadPath(cleanName, existing: {..._cfg.stagedUploads.keys, ...batchPaths});
        _cfg.stageUpload(
          StagedUpload(
            virtualPath: virtualPath,
            name: cleanName,
            bytes: bytes,
            type: file.type ?? uploadMimeOf(cleanName),
          ),
          currentDraft: widget.text.text,
          activePaths: batchPaths,
        );
        batchPaths.add(virtualPath);
        refs.add(adapter?.fileRef(virtualPath) ?? virtualPath);
      } on ApiError catch (error) {
        lastError = '${file.name.isEmpty ? '文件' : file.name}：${error.message}';
        _noticeError(lastError);
      } catch (error) {
        lastError = '${file.name.isEmpty ? '文件' : file.name}：$error';
        _noticeError(lastError);
      }
    }
    if (!mounted) return;
    if (hasFolders) {
      _flashError(folderUploadNotice(hasRegularFiles: true, lastError: lastError));
    }
    if (refs.isNotEmpty) {
      final current = widget.text.text;
      final glue = current.isNotEmpty && !RegExp(r'\s$').hasMatch(current) ? ' ' : '';
      final next = '$current$glue${refs.join(' ')} ';
      widget.text.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
      if (focus) _focus.requestFocus();
    }
  }

  void _markupPill(Pill pill) {
    final staged = _cfg.stagedUploads[pill.path];
    if (staged == null) return;
    unawaited(
      showImageMarkup(
        context,
        load: () async => staged.bytes,
        name: uploadName(pill.path),
        onDone: (bytes, name, type) async {
          final cleanName = name.trim().isEmpty ? 'image.jpg' : name;
          final virtualPath = stagedUploadPath(cleanName, existing: _cfg.stagedUploads.keys.toSet());
          _cfg.stageUpload(
            StagedUpload(virtualPath: virtualPath, name: cleanName, bytes: bytes, type: type),
            currentDraft: widget.text.text,
          );
          final agent = _derive().agent;
          final ref = (agent == null ? null : cliOf(agent))?.fileRef(virtualPath) ?? virtualPath;
          final next = replaceRef(widget.text.text, pill.ref, ref);
          widget.text.value = TextEditingValue(
            text: next,
            selection: TextSelection.collapsed(offset: next.length),
          );
        },
      ),
    );
  }

  /// 沿用已取得的副本開會話時，開始前檢查來源的結果：有更新、或該更新卻沒更新時提示（畫在最上層，換到會話之後還在）。
  /// [overlay] 在送出前取得：等回應的期間這一頁可能被換成新的一份（例如連線狀態更新），提示照樣畫出來。
  void _showPresync(OverlayState? overlay, PoolPresync? presync) {
    final notice = poolPresyncNotice(presync);
    if (notice == null || overlay == null) return;
    showToastIn(
      overlay,
      notice.title,
      note: notice.note,
      success: notice.success,
      duration: const Duration(seconds: 6),
    );
  }

  void _onDraftOverflow(String overflowText) {
    final now = clock.now();
    if (_lastOverflowAt != null && now.difference(_lastOverflowAt!) < const Duration(seconds: 1)) return;
    _lastOverflowAt = now;
    showToast(
      context,
      '内容超过 5 万字上限，已拦截',
      note: '可转为文本附件发送，完整保留内容',
      duration: const Duration(seconds: 6),
      close: '关闭提示',
      action: overflowText.isNotEmpty
          ? (
              label: '转为文本附件',
              run: () {
                if (!mounted || _sending || _isPlainAgent) return;
                _pasteFiles([
                  PastedFile(
                    name: 'paste.txt',
                    type: 'text/plain',
                    bytes: Uint8List.fromList(utf8.encode(overflowText)),
                  ),
                ]);
              },
            )
          : null,
    );
  }

  Future<void> _pasteFromBar() async {
    if (_sending || _isPlainAgent) return;
    if (!kIsWeb) {
      final clip = await PasteFiles.read();
      if (!mounted || _sending || _isPlainAgent) return;
      final files = clip == null ? const <PastedFile>[] : PasteFiles.filesToUpload(clip);
      if (files.isNotEmpty) {
        _pasteFiles(files);
        return;
      }
    }
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final rawText = data?.text;
    if (!mounted || _sending || _isPlainAgent || rawText == null || rawText.isEmpty) return;
    final text = rawText.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final current = _field.value;
    final range = current.selection.isValid ? current.selection : TextSelection.collapsed(offset: current.text.length);
    final nextDecoded = _codes.decode(current.text.replaceRange(range.start, range.end, text));
    if (nextDecoded.length > 50000) {
      _onDraftOverflow(text);
      return;
    }
    final encoded = _codes.encode(text);
    _field.value = TextEditingValue(
      text: current.text.replaceRange(range.start, range.end, encoded),
      selection: TextSelection.collapsed(offset: range.start + encoded.length),
    );
    _focus.requestFocus();
  }

  void _openCommandSheet() {
    if (_commands.isEmpty) return;
    unawaited(showCommandSheet(context, commands: _commands, onPick: _pickCommand));
  }

  void _openFullscreenDraft({required String placeholder, required bool canSend, required String sendLabel}) {
    unawaited(
      showFullscreenDraftSheet(
        context,
        controller: widget.text,
        placeholder: placeholder,
        focusNode: _focus,
        pillImage: (path) => _cfg.stagedUploads[path]?.bytes,
        onSend: canSend ? () => unawaited(_send()) : null,
        sendLabel: sendLabel,
      ),
    );
  }

  void _insertNewline() {
    final value = _field.value;
    final range = value.selection.isValid ? value.selection : TextSelection.collapsed(offset: value.text.length);
    _field.value = TextEditingValue(
      text: value.text.replaceRange(range.start, range.end, '\n'),
      selection: TextSelection.collapsed(offset: range.start + 1),
    );
  }

  List<KeyboardBarAction> _keyboardBarActions({
    required bool hasSlash,
    required bool enterSends,
    required bool canSend,
    required String placeholder,
    required String sendLabel,
  }) {
    final key = (
      slash: hasSlash,
      enterSends: enterSends,
      canSend: canSend,
      attaching: _attaching,
      placeholder: placeholder,
      sendLabel: sendLabel,
    );
    if (_barKey == key) return _barActions;
    _barKey = key;
    _barActions = [
      if (hasSlash) KeyboardBarAction(id: 'slash', label: '斜杠命令', shortLabel: '/', onTap: _openCommandSheet),
      KeyboardBarAction(
        id: 'paste',
        label: '粘贴',
        shortLabel: '粘贴',
        icon: TapIcon.clipboardPaste,
        onTap: () => unawaited(_pasteFromBar()),
      ),
      KeyboardBarAction(
        id: 'image',
        label: '上传图片',
        shortLabel: '选图',
        icon: TapIcon.imagePlus,
        enabled: !_attaching,
        onTap: () => unawaited(_pickAttachments(true)),
      ),
      KeyboardBarAction(
        id: 'file',
        label: '上传文件',
        shortLabel: '文件',
        icon: TapIcon.paperclip,
        enabled: !_attaching,
        onTap: () => unawaited(_pickAttachments(false)),
      ),
      KeyboardBarAction(
        id: 'fullscreen',
        label: '全屏编辑',
        shortLabel: '全屏',
        icon: TapIcon.maximize2,
        onTap: () => _openFullscreenDraft(placeholder: placeholder, canSend: canSend, sendLabel: sendLabel),
      ),
      if (enterSends)
        KeyboardBarAction(
          id: 'newline',
          label: '换行',
          shortLabel: '换行',
          icon: TapIcon.cornerDownLeft,
          onTap: _insertNewline,
        ),
    ];
    return _barActions;
  }

  List<SlashCommand> get _commandSuggestions {
    final value = widget.text.value;
    if (!_focus.hasFocus ||
        _sending ||
        _dismissedCommand == value.text ||
        (value.composing.isValid && !value.composing.isCollapsed)) {
      return const [];
    }
    return slashMatches(_commands, value.text);
  }

  void _syncCommands(_Now now) {
    final agent = now.agent;
    final api = now.space?.api;
    String? project;
    if (now.remoteExecution) {
      final shareId = now.localShare?.id;
      project = shareId == null ? null : now.space?.projects.where((p) => p.path.contains(shareId)).firstOrNull?.id;
    } else {
      project = now.project?.id;
    }
    final scope = agent == null || now.plain ? null : (api, project, agent);
    if (scope != _commandScope) {
      _commandScope = scope;
      _commandSelected = 0;
      _commands = scope == null ? const [] : mergeCommands(scope.$3, const []);
      if (scope != null && api != null && project != null) {
        unawaited(_loadCommands(api, project, scope.$3));
      }
    }
    if (_commandMenu.isShowing != _commandSuggestions.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_commandSuggestions.isNotEmpty) {
          _commandMenu.show();
        } else {
          _commandMenu.hide();
        }
      });
    }
  }

  Future<void> _loadCommands(Api api, String project, String agent) async {
    try {
      final json = await api.get<Map<String, dynamic>>(
        '/projects/${Uri.encodeComponent(project)}/commands?agent=${Uri.encodeQueryComponent(agent)}',
      );
      if (mounted && _commandScope == (api, project, agent)) {
        setState(() => _commands = mergeCommands(agent, commandsFromJson(json)));
      }
    } catch (_) {
      // 讀不到自訂命令時，仍列出目前 CLI 的內建命令。
    }
  }

  void _pickCommand(SlashCommand item) {
    final text = insertedCommand(item);
    widget.text.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _focus.requestFocus();
  }

  // ---- 插件 ----

  /// 照這一刻的 CLI 與那台建好插件（跟上次一樣就不動）。首頁沒有會話 ID；沒選 CLI 時照排第一的 CLI（網頁端的
  /// `agent ?? DEFAULT_CLI`）。
  void _syncAddons(String agent, Api? api) {
    final key = (agent, api, widget.text);
    if (_addonsFor == key) return;
    _dropAddons();
    _addonsFor = key;
    _addons = [
      for (final plugin in widget.plugins ?? composerPlugins)
        plugin(
          ComposerContext(
            agent: agent,
            controller: widget.text,
            focusNode: _focus,
            api: api,
            onMissing: widget.onMissing,
          ),
        ),
    ];
    for (final addon in _addons) {
      addon.addListener(_addonChanged);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncNotes());
  }

  void _dropAddons() {
    for (final addon in _addons) {
      addon
        ..removeListener(_addonChanged)
        ..dispose();
    }
    _addons = const [];
  }

  /// 插件的內容變了：重畫，提示跟著浮出或收起。
  void _addonChanged() {
    if (!mounted) return;
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncNotes());
  }

  /// 有插件要說的提示才浮出那一層（終端與加進來的 CLI 沒有，網頁端只在寫第一句話時放這個位置）。
  void _syncNotes() {
    if (!mounted) return;
    final agent = _setupAgent;
    final show = !(agent != null && terminalLike(agent)) && _addons.any((addon) => addon.note(context) != null);
    if (show && !_notes.isShowing) {
      _notes.show();
    } else if (!show && _notes.isShowing) {
      _notes.hide();
    }
  }

  void _addProject() {
    final add = widget.onAddProject;
    add == null ? widget.onMissing('添加项目') : add();
  }

  /// 換了項目：worktree 基於的分支回到那個專案目前的分支；那個項目不是倉庫（或還沒有提交）就關掉 worktree。
  void _setProject(String id) {
    _cfg.replica = null;
    _cfg.executeKeys.reset();
    _cfg.replicaLaunchKeys.reset();
    _lastAttemptedDraft = null;
    _replicaErrorRetryable = false;
    _branchChoice = null;
    _branchChoiceError = null;
    _branchChoiceBusyMode = null;
    _pendingBranchChoice = null;
    _archivePrompt = null;
    _archivePromptUpdated = false;
    _archiveError = null;
    _error = '';
    _projectId = id;
    _worktreeBase = '';
    final space = _spaceOf(id);
    final local = _workspace.hostSpace;
    if (space != null && space != local) {
      _cfg.executionServerId = null;
    }
    final cached = space == null ? null : _bases[_keyOf(space, id)]?.bases;
    if (cached != null && !cached.usable) _worktreeOn = false;
  }

  Future<void> _selectExecutionServer(String? serverId, Project? project) async {
    setState(() {
      _cfg.executionServerId = serverId;
      _cfg.executeKeys.reset();
      _cfg.replicaLaunchKeys.reset();
      _lastAttemptedDraft = null;
      _replicaErrorRetryable = false;
      _branchChoice = null;
      _branchChoiceError = null;
      _branchChoiceBusyMode = null;
      _pendingBranchChoice = null;
      _archivePrompt = null;
      _archivePromptUpdated = false;
      _archiveError = null;
      _error = '';
      if (serverId != null && serverId.isNotEmpty) {
        _worktreeOn = false;
        _worktreeName.clear();
        _setup.plans = 1;
      }
    });
    if (serverId == null || serverId.isEmpty) return;
    unawaited(_workspace.wakeRelayIfIdle(serverId));
    if (project == null) return;
    final share = findPoolShareForPath(_localShares, project.path);
    final execSpace = _workspace.spaceForServer(serverId);
    final authorized = isServerAuthorizedOnShare(
      share,
      serverId: serverId,
      backendId: execSpace?.remote?.backendId,
      peers: _localPeers,
    );
    if (!authorized && mounted) {
      await _openAuthorizeForProject(project, focusServerId: serverId);
    }
  }

  /// 打開授權面板；[focusServerId] 是「执行位置」選的遠端。關閉後那一台已授權時回 true。
  Future<bool> _openAuthorizeForProject(Project project, {String? focusServerId}) async {
    // 電腦版彈窗（PopupRoute）開啟期間會以 BlockSemantics 暫時卸載底層讀屏輸入框；先釋放焦點，避免關閉彈窗後焦點未經歷重新掛載而使網頁版文字宿主失聯。
    _focus.unfocus();
    final updated = await showPoolAuthorizeSheet(
      context,
      workspace: _workspace,
      project: project,
      focusServerId: focusServerId,
      onChanged: () {
        if (_poolSpace != null) unawaited(_loadPoolReplicas(_poolSpace!));
      },
    );
    if (!mounted) return false;
    if (updated != null) {
      setState(() {
        final idx = _localShares.indexWhere((s) => s.id == updated.id);
        _localShares = idx < 0
            ? [..._localShares, updated]
            : [..._localShares.sublist(0, idx), updated, ..._localShares.sublist(idx + 1)];
      });
    }
    if (_poolSpace != null) unawaited(_loadPoolReplicas(_poolSpace!));
    if (focusServerId == null) return false;
    final remote = _workspace.spaceForServer(focusServerId)?.remote;
    final authorized = isServerAuthorizedOnShare(
      updated,
      serverId: focusServerId,
      backendId: remote?.backendId,
      peers: _localPeers,
    );
    if (authorized) showToast(context, '已授权「${remote?.name ?? '远程内核'}」执行此项目', success: true);
    return authorized;
  }

  void _openPoolGuide() {
    _focus.unfocus();
    unawaited(openPoolGuide(context));
  }

  /// 換成共享副本：清掉一般專案與 worktree／多方案，等到首次送出才由後端取得副本並建會話。
  void _setReplica(PoolReplica replica) {
    _cfg.selectReplica(replica);
    _worktreeName.clear();
    _replicaErrorRetryable = false;
    _branchChoice = null;
    _branchChoiceError = null;
    _branchChoiceBusyMode = null;
    _pendingBranchChoice = null;
    _archivePrompt = null;
    _archivePromptUpdated = false;
    _archiveError = null;
    _error = '';
  }

  ServerSpace? _spaceOf(String? projectId) => projectId == null
      ? null
      : _workspace.spaces.where((space) => space.projects.any((item) => item.id == projectId)).firstOrNull;

  /// 那台 /info 裡這個 CLI 的資料（名稱、配置、加進來的命令）。
  static Json? _info(ServerSpace? space, String? agent) =>
      agent == null ? null : space?.agents.where((item) => item['id'] == agent).firstOrNull;

  /// CLI 給人看的名稱：接好的照適配器，終端寫「终端」，加進來的照那台給的名稱。
  static String _nameOf(String agent, ServerSpace? space) {
    final cli = cliOf(agent);
    if (cli != null) return cli.name;
    if (isShell(agent)) return '终端';
    final named = _info(space, agent)?['name'];
    return named is String && named.isNotEmpty ? named : agent;
  }

  /// 選 CLI 時的一句說明：接好的照它的適配器，終端另外寫，加進來的寫它的命令。
  static String? _noteOf(String agent, ServerSpace? space) {
    final note = cliOf(agent)?.note ?? (isShell(agent) ? '在项目目录里开一个终端' : null);
    if (note != null) return note;
    final added = _info(space, agent)?['added'];
    final command = added is Map ? added['command'] : null;
    return command is String && command.isNotEmpty ? command : null;
  }

  // ---- 讀資料（照網頁端的快取時間） ----

  static int get _nowMs => DateTime.now().millisecondsSinceEpoch;

  /// 讀那個 CLI 的模型清單（用到才讀；一分鐘內不再讀）。讀不到時當成空的：Codex 只剩「默认模型」，Claude Code 用內建的別名。
  void _ensureModels(ServerSpace space, String agent) {
    final key = _keyOf(space, 'models:$agent');
    final cached = _models[key];
    if (cached != null && _nowMs - cached.at < 60000 || _loading.contains(key)) return;
    _loading.add(key);
    unawaited(
      space.api
          .get<Map<String, dynamic>>('/agents/${Uri.encodeComponent(agent)}/models')
          .then(AgentModels.fromJson)
          .catchError((Object _) => const AgentModels())
          .then((list) {
            _models[key] = (list: list, at: _nowMs);
            _loading.remove(key);
            _changed();
          }),
    );
  }

  AgentModels? _modelsOf(ServerSpace? space, String agent) =>
      space == null ? null : _models[_keyOf(space, 'models:$agent')]?.list;

  /// 手動輸入自訂模型名稱（立即套用於本次新會話，並順便保存至該 CLI 的自訂模型清單）。
  Future<void> _openCustomModelSheet(
    String agent,
    StartOptions current,
    StartMenus menus,
    ServerSpace? space,
    ValueChanged<StartPatch> applyStart,
  ) async {
    final initial = current.model == 'default' ? '' : current.model;
    final picked = await showSheet<String>(
      context,
      title: '自定义模型',
      builder: (_) => _CustomModelSheet(initial: initial),
    );
    if (!mounted || picked == null) return;
    final model = picked.trim();
    if (model.isEmpty) return;
    applyStart(menus.withModel(agent, current, model));
    if (space != null) {
      final existing = _modelsOf(space, agent)?.meta?.customModels ?? const <String>[];
      if (!existing.contains(model)) {
        unawaited(
          space.api
              .put<Map<String, dynamic>>('/agents/${Uri.encodeComponent(agent)}/models/custom', {
                'models': [...existing, model],
              })
              .then(AgentModels.fromJson)
              .then((list) {
                _models[_keyOf(space, 'models:$agent')] = (list: list, at: _nowMs);
                _changed();
              })
              .catchError((Object _) {}),
        );
      }
    }
  }

  /// 讀項目的倉庫資訊（「＋ 方案」能不能按、worktree 從哪裡開；15 秒內讀過的不再讀）。
  void _ensureBases(ServerSpace space, String projectId) {
    final key = _keyOf(space, projectId);
    final cached = _bases[key];
    if (cached != null && _nowMs - cached.at < 15000 || _loading.contains(key)) return;
    _loading.add(key);
    unawaited(
      space.api
          .get<Map<String, dynamic>>('/projects/${Uri.encodeComponent(projectId)}/worktree/bases')
          .then((json) {
            final bases = WorktreeBases.fromJson(json);
            _bases[key] = (bases: bases, at: _nowMs);
            // 不是倉庫（或還沒有提交）就關掉，送出時不會帶上。
            if (mounted && !bases.usable && _worktreeOn && _projectId == projectId) _worktreeOn = false;
          })
          .catchError((Object _) {
            // 讀不到就當成不是倉庫（沒有「＋ 方案」與 worktree 那一塊）；也記下讀過的時間，15 秒內不再讀（不然每畫一次就
            // 再問一次，例如另一台連不上時）。
            _bases[key] = (bases: null, at: _nowMs);
          })
          .whenComplete(() {
            _loading.remove(key);
            _changed();
          }),
    );
  }

  /// 讀項目的 Worktree 環境準備摘要（僅在後端支援 `worktreeSetup` 且展開更多選項或開啟 Worktree 時讀取）。
  void _ensureWorktreeSetup(ServerSpace space, String projectId, {bool force = false}) {
    if (space.capabilities['worktreeSetup'] != true) return;
    final key = _keyOf(space, 'wtsetup:$projectId');
    final cached = _worktreeSetups[key];
    if (!force && (cached != null && _nowMs - cached.at < 30000 || _loading.contains(key))) return;
    _loading.add(key);
    unawaited(
      space.api
          .get<Map<String, dynamic>>('/projects/${Uri.encodeComponent(projectId)}/worktree/setup')
          .then((json) {
            final state = WorktreeSetupState.fromJson(json);
            _worktreeSetups[key] = (config: state.config, at: _nowMs);
          })
          .catchError((Object _) {
            _worktreeSetups[key] = (config: null, at: _nowMs);
          })
          .whenComplete(() {
            _loading.remove(key);
            _changed();
          }),
    );
  }

  Future<void> _openWorktreeSetup(ServerSpace space, Project project) async {
    final saved = await showWorktreeSetupSheet(
      context,
      api: space.api,
      projectId: project.id,
      onChanged: () => _ensureWorktreeSetup(space, project.id, force: true),
    );
    if (!mounted) return;
    if (saved != null) {
      setState(() {
        _worktreeSetups[_keyOf(space, 'wtsetup:${project.id}')] = (config: saved.config, at: _nowMs);
      });
    }
  }

  Future<void> _pickFromIssue(_Now now) async {
    final space = now.space;
    final project = now.project;
    if (space == null || project == null || _sending) return;
    final picked = await showGitHubIssuesSheet(context, api: space.api, projectId: project.id);
    if (!mounted || picked == null) return;
    final prompt = formatIssueSessionPrompt(picked);
    final nextText = applyIssuePromptToDraft(widget.text.text, prompt, previousIssuePrompt: _lastIssuePrompt);
    _lastIssuePrompt = prompt;
    setState(() {
      if (now.planReady) {
        _worktreeOn = true;
        final slug = issueWorktreeSlug(picked.number, picked.title);
        _worktreeName.text = slug;
        _cfg.worktreeName = slug;
      }
      widget.text.value = TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: nextText.length),
      );
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  /// 讀 CLI 裡最近的對話（各 CLI 一份，接成一份；一分鐘內不再讀）。
  void _ensureHistory(ServerSpace space) {
    final key = _keyOf(space, 'history');
    final cached = _history[key];
    if (cached != null && _nowMs - cached.at < 60000 || _loading.contains(key)) return;
    _loading.add(key);
    Future<List<HistoryItem>> one(String agent) => space.api
        .get<Object?>('/history?agent=${Uri.encodeQueryComponent(agent)}')
        .then((json) => historyItems(json, agent))
        .catchError((Object _) => <HistoryItem>[]);
    unawaited(
      Future.wait([for (final cli in clis) one(cli.id)]).then((lists) {
        _history[key] = (items: mergeHistory(lists), at: _nowMs);
        _loading.remove(key);
        _changed();
      }),
    );
  }

  // ---- 這一刻的狀況 ----

  _Now _derive() {
    final local = _workspace.spaces.firstOrNull;
    final selectedReplica = _cfg.replica;
    PoolReplica? replica;
    if (selectedReplica != null) {
      replica = selectedReplica;
      for (final item in _poolReplicas) {
        if ((selectedReplica.id.isNotEmpty && item.id == selectedReplica.id) ||
            (item.serverId == selectedReplica.serverId && item.folderId == selectedReplica.folderId)) {
          replica = item;
          break;
        }
      }
    }
    final projects = _workspace.projects;
    final project = replica != null
        ? null
        : (projects.where((item) => item.id == _projectId).firstOrNull ?? projects.firstOrNull);
    final isLocalProj = replica == null && project != null && (project.server == null || project.server!.isEmpty);
    var execServerId = isLocalProj ? _cfg.executionServerId : null;
    ServerSpace? execSpace;
    if (execServerId != null && execServerId.isNotEmpty) {
      execSpace = _workspace.spaceForServer(execServerId);
      if (execSpace == null || execSpace == local) {
        execServerId = null;
        _cfg.executionServerId = null;
        execSpace = null;
      }
    }
    final remoteExec = execSpace != null;
    final localShare = isLocalProj ? findPoolShareForPath(_localShares, project.path) : null;
    final remoteAuthorized =
        !remoteExec ||
        isServerAuthorizedOnShare(
          localShare,
          serverId: execServerId,
          backendId: execSpace.remote?.backendId,
          peers: _localPeers,
        );
    // 本地專案選了遠端「執行位置」時：CLI、模型清單、配置與選項全部取自目標遠端內核 B（execSpace）！
    final space = remoteExec ? execSpace : (replica != null ? local : (project == null ? local : _spaceOf(project.id)));
    // 能用的 CLI：那台 /info 說可用的；還沒讀到時先照接好的 CLI。
    final listed = space?.agents ?? const [];
    final usable = listed.isEmpty
        ? [for (final cli in clis) cli.id]
        : [
            for (final item in listed)
              if (item['available'] == true && item['id'] is String) item['id'] as String,
          ];
    final wanted = _agent;
    final agent = usable.contains(wanted)
        ? wanted
        : usable.contains(defaultCli)
        ? defaultCli
        : usable.firstOrNull;
    // 新会话頁選了別的 CLI：先重設再還原該 CLI 記住的常用配置、審批模式與思考強度。
    if (agent != _setupAgent) {
      _setupAgent = agent;
      _setup.resetForAgent();
      final remembered = agent == null ? null : _cfg.cliPrefs[agent];
      if (remembered != null) {
        _setup.profile = remembered.profile;
        _setup.start = _setup.start.apply(StartPatch(mode: remembered.mode, effort: remembered.effort));
      }
    }
    final shell = agent != null && isShell(agent);
    final plain = agent != null && terminalLike(agent);
    if (plain != _isPlainAgent) {
      _isPlainAgent = plain;
      _syncPasteFocus();
    }
    // 要知道項目是不是有提交的 git 倉庫（「＋ 方案」能不能按、worktree 從哪裡開）：選了看得出忙閒的 CLI 就查。
    if (!remoteExec &&
        project != null &&
        space != null &&
        !shell &&
        (_more || _setup.plans > 1 || (agent != null && tracksState(agent)))) {
      _ensureBases(space, project.id);
    }
    final bases = remoteExec || project == null || space == null ? null : _bases[_keyOf(space, project.id)]?.bases;
    final planReady = !remoteExec && replica == null && bases != null && bases.repo && bases.commits;
    final planned =
        !remoteExec && replica == null && _setup.plans > 1 && agent != null && tracksState(agent) && planReady;
    final worktreeOn = !remoteExec && replica == null && (_worktreeOn || planned);
    if (!remoteExec && project != null && space != null && (_more || worktreeOn) && bases?.usable == true) {
      _ensureWorktreeSetup(space, project.id);
    }
    final resumeOn = !remoteExec && replica == null && _continueLast && !worktreeOn && agent != null && resumes(agent);
    final extra = extraArgs(_extra.text);
    final choices = [
      for (final id in usable)
        if (tracksState(id)) id,
    ];
    Json? book(String? id) => _info(space, id);
    final menus = StartMenus(book: book, listOf: (id) => _modelsOf(space, id));
    final primaryLaunch = agent == null
        ? (contextWindow: null, start: _setup.start)
        : resolveLaunchContextWindow(
            agent: agent,
            start: _setup.start,
            extraArgs: extra,
            models: _modelsOf(space, agent),
            agyDefaultContextWindow: widget.prefs?.agentDefaultContextWindow('agy'),
          );
    return _Now(
      project: project,
      replica: replica,
      space: space,
      executionServerId: execServerId,
      localShare: localShare,
      remoteAuthorized: remoteAuthorized,
      agent: agent,
      usable: usable,
      choices: choices,
      bases: bases,
      planned: planned,
      worktreeOn: worktreeOn,
      resumeOn: resumeOn,
      extra: extra,
      args: draftArgs(agent: agent, resume: resumeOn, start: primaryLaunch.start, extra: extra),
      worktreeProblem: !worktreeOn
          ? null
          : planned
          ? planNameProblem(_worktreeName.text)
          : worktreeNameProblem(_worktreeName.text),
      book: book,
      menus: menus,
    );
  }

  // ---- 方案 ----

  /// 方案的 worktree 名稱從這裡來：還沒填就先預填一個。
  void _addPlan(_Now now) => setState(() {
    _setup.addPlan(now.planned);
    if (_worktreeName.text.trim().isEmpty) _worktreeName.text = widget.suggestName();
  });

  // ---- 送出 ----

  /// 排進新會話的佇列：CLI 準備好（空下來）就送進去。排不進去就存成新會話的草稿，打開時在它的輸入卡裡，不會丟（網頁端的
  /// saveDraft）；沒有偏好可存時（測試）留在這一頁的輸入框裡，傳回 `clearDraft: false`。
  Future<({bool clearDraft, bool enqueued})> _queueFirst(ServerSpace space, Session session, String first) async {
    if (first.isEmpty) return (clearDraft: true, enqueued: false);
    try {
      await space.api.post<Object?>('/sessions/${Uri.encodeComponent(session.id)}/queue', {'text': first});
      return (clearDraft: true, enqueued: true);
    } catch (_) {
      final drafts = widget.prefs?.drafts;
      if (drafts == null) return (clearDraft: false, enqueued: false);
      drafts.change(session.id, first);
      return (clearDraft: true, enqueued: false);
    }
  }

  /// 舊後端（或測試假後端）在 `POST /sessions` 回傳的 `queue` 為空、改由 `_queueFirst` 成功排進佇列時，
  /// 為回傳的 `Session` 附上樂觀的排隊首句並同步更新 `space.sessions`，使進入會話頁第 0 幀即顯示使用者氣泡與啟動進度。
  Session _withOptimisticInitialPrompt(ServerSpace space, Session session, String first) {
    if (first.isEmpty || session.queue.isNotEmpty) return session;
    final at = clock.now().millisecondsSinceEpoch;
    final updated = session.copyWith(
      queue: [QueuedMessage(id: 'initial-0', text: first, at: at, state: 'pending', source: 'user')],
    );
    final index = space.sessions.indexWhere((item) => item.id == session.id);
    if (index != -1) {
      space.sessions = [...space.sessions.sublist(0, index), updated, ...space.sessions.sublist(index + 1)];
    }
    return updated;
  }

  /// 單方案帶首句建立會話後：新後端已於 `POST /sessions` 直接排入佇列（`session.queue.isNotEmpty`），省去第二次 `/queue` 往返；
  /// 舊後端未識別 `initialPrompt` 而回傳空 `queue` 時自動回落呼叫 `_queueFirst`，成功後補上樂觀佇列項目。
  Future<({Session session, bool clearDraft})> _ensureInitialPromptQueued(
    ServerSpace space,
    Session session,
    String first,
  ) async {
    if (first.isEmpty || session.queue.isNotEmpty) {
      return (session: session, clearDraft: true);
    }
    final outcome = await _queueFirst(space, session, first);
    final resolved = outcome.enqueued ? _withOptimisticInitialPrompt(space, session, first) : session;
    return (session: resolved, clearDraft: outcome.clearDraft);
  }

  Future<Map<String, ({String path, String relative})>> _uploadStagedToSession(
    Api api,
    String sessionId,
    List<StagedUpload> items,
  ) async {
    final uploaded = <String, ({String path, String relative})>{};
    for (final item in items) {
      final saved = await api.uploadPaths(sessionId, item.name, item.bytes, type: item.type ?? uploadMimeOf(item.name));
      noteUploadPath(saved.relative);
      if (saved.path.isNotEmpty) noteUploadPath(saved.path);
      uploaded[item.virtualPath] = saved;
    }
    return uploaded;
  }

  String _resolveStagedPrompt(
    String template,
    String targetAgent,
    Map<String, ({String path, String relative})> uploaded, {
    bool useAbsolutePath = false,
  }) {
    final pills = pillsOf(template);
    if (pills.isEmpty || uploaded.isEmpty) return template;
    final adapter = cliOf(targetAgent);
    final out = StringBuffer();
    var cursor = 0;
    for (final pill in pills) {
      final saved = uploaded[pill.path];
      if (saved == null) continue;
      out.write(template.substring(cursor, pill.from));
      final rawPath = useAbsolutePath && saved.path.isNotEmpty ? saved.path : saved.relative;
      out.write(adapter?.fileRef(rawPath) ?? rawPath);
      cursor = pill.to;
    }
    out.write(template.substring(cursor));
    return spacedRefs(out.toString()).trim();
  }

  Future<void> _rollbackEmptySession(ServerSpace targetSpace, String sessionId, {bool clearRemoteKey = false}) async {
    if (clearRemoteKey) _cfg.executeKeys.reset();
    try {
      await targetSpace.api.delete<Object?>('/sessions/${Uri.encodeComponent(sessionId)}');
    } catch (_) {
      // 盡力清除上傳失敗時剛建立的空會話，不掩蓋原本的上傳錯誤。
    }
    targetSpace.settle('delete', {sessionId}, clock.now().millisecondsSinceEpoch);
  }

  /// 開會話：同時做幾個方案時一個一個開（每個建一個 worktree），有的沒開成時已經開始的照樣打開、寫出哪一個沒開成；
  /// 各方案都開好了，再開一個在它們上面統籌的會話（自己的 worktree，從同一個分支開出來）。
  Future<({List<Session> sessions, List<String> failed, bool queued})> _create(
    _Now now,
    String first, {
    PoolBranchChoice? branchChoice,
    PoolArchiveConfirm? archiveConfirm,
  }) async {
    final overlay = mounted ? Overlay.maybeOf(context, rootOverlay: true) : null;
    final space = now.space!;
    final replica = now.replica;
    final agent = now.agent!;
    final setup = _setup;
    final choices = now.choices;
    final seenStaged = <String>{};
    final stagedItems = <StagedUpload>[
      for (final pill in pillsOf(first))
        if (_cfg.stagedUploads[pill.path] case final item? when seenStaged.add(pill.path)) item,
    ];
    final hasStaged = stagedItems.isNotEmpty;
    if (now.remoteExecution) {
      final local = _workspace.hostSpace!;
      final execServerId = now.executionServerId!;
      await _workspace.wakeRelayIfIdle(execServerId);
      final execSpace = _workspace.spaceForServer(execServerId) ?? space;
      final resolved = resolveLaunchContextWindow(
        agent: agent,
        start: setup.start,
        extraArgs: now.extra,
        models: _modelsOf(execSpace, agent),
        agyDefaultContextWindow: widget.prefs?.agentDefaultContextWindow('agy'),
      );
      final key = _cfg.executeKeys.resolve(branchChoice, newCompareId, archiveConfirm: archiveConfirm);
      final result = await PoolApi(local.api).executeRemote(
        idempotencyKey: key,
        projectId: now.project!.id,
        serverId: execServerId,
        agent: agent,
        args: now.args,
        initialPrompt: !hasStaged && first.isNotEmpty ? first : null,
        profile: setup.planProfile(0, agent, choices, now.book),
        contextWindow: resolved.contextWindow,
        branchChoice: branchChoice,
        archiveConfirm: archiveConfirm,
        transfer: _transfer,
      );
      if (result.archived case final archivedReport? when overlay != null) {
        showToastIn(overlay, archivedReport.noticeText(), success: true, duration: const Duration(seconds: 6));
      }
      if (result.archivedBranchNotice case final archivedMsg? when overlay != null) {
        showToastIn(overlay, archivedMsg, success: true, duration: const Duration(seconds: 6));
      }
      _showPresync(overlay, result.presync);
      final targetServerId = result.serverId.isNotEmpty ? result.serverId : execServerId;
      final remoteSession = result.session.copyWith(server: targetServerId);
      if (execSpace.capabilities['sessionContextWindow'] != true && resolved.contextWindow != null) {
        widget.prefs?.setSessionContextWindow(remoteSession.id, resolved.contextWindow);
      }
      execSpace.acceptLaunchedSession(
        remoteSession,
        project: result.remoteProjectId.isNotEmpty
            ? Project(
                id: result.remoteProjectId,
                name: result.replica?.name.isNotEmpty == true ? result.replica!.name : now.project!.name,
                path: result.replica?.path ?? '',
              )
            : null,
      );
      if (!hasStaged) {
        return (sessions: [remoteSession], failed: const <String>[], queued: true);
      }
      try {
        final uploaded = await _uploadStagedToSession(execSpace.api, remoteSession.id, stagedItems);
        final resolvedPrompt = _resolveStagedPrompt(first, agent, uploaded);
        final ensured = await _ensureInitialPromptQueued(execSpace, remoteSession, resolvedPrompt);
        return (sessions: [ensured.session], failed: const <String>[], queued: ensured.clearDraft);
      } catch (_) {
        await _rollbackEmptySession(execSpace, remoteSession.id, clearRemoteKey: true);
        rethrow;
      }
    }
    if (replica != null) {
      var targetReplica = replica;
      if (targetReplica.id.isEmpty) {
        targetReplica = await PoolApi(space.api)
            .addReplica(serverId: targetReplica.serverId, folderId: targetReplica.folderId);
        _cfg.replica = targetReplica;
      }
      final resolved = resolveLaunchContextWindow(
        agent: agent,
        start: setup.start,
        extraArgs: now.extra,
        models: _modelsOf(space, agent),
        agyDefaultContextWindow: widget.prefs?.agentDefaultContextWindow('agy'),
      );
      // 還沒取得的先取得（看得到進度、可以取消），再開會話；取得過的由開會話時檢查。
      if (!targetReplica.isCloned) {
        targetReplica = (await PoolApi(space.api).cloneReplica(targetReplica.id, transfer: _transfer)).replica;
      }
      final replicaKey = _cfg.replicaLaunchKeys.resolve(null, newCompareId, archiveConfirm: archiveConfirm);
      final session = await space.createSession(
        replicaId: targetReplica.id,
        agent: agent,
        args: now.args,
        profile: setup.planProfile(0, agent, choices, now.book),
        contextWindow: resolved.contextWindow,
        initialPrompt: !hasStaged && first.isNotEmpty ? first : null,
        archiveConfirm: archiveConfirm,
        idempotencyKey: replicaKey,
        onPoolPresync: (presync) => _showPresync(overlay, presync),
        onPoolArchived: (archivedReport) {
          if (overlay != null) {
            showToastIn(overlay, archivedReport.noticeText(), success: true, duration: const Duration(seconds: 6));
          }
        },
      );
      if (space.capabilities['sessionContextWindow'] != true && resolved.contextWindow != null) {
        widget.prefs?.setSessionContextWindow(session.id, resolved.contextWindow);
      }
      if (!hasStaged) {
        final ensured = await _ensureInitialPromptQueued(space, session, first);
        return (sessions: [ensured.session], failed: const <String>[], queued: ensured.clearDraft);
      }
      try {
        final uploaded = await _uploadStagedToSession(space.api, session.id, stagedItems);
        final resolvedPrompt = _resolveStagedPrompt(first, agent, uploaded);
        final ensured = await _ensureInitialPromptQueued(space, session, resolvedPrompt);
        return (sessions: [ensured.session], failed: const <String>[], queued: ensured.clearDraft);
      } catch (_) {
        await _rollbackEmptySession(space, session.id);
        rethrow;
      }
    }
    final project = now.project!;
    final name = _worktreeName.text.trim();
    final base = _worktreeBase.isEmpty ? null : _worktreeBase;
    final count = now.planned ? setup.plans : 1;
    final group = now.planned ? newCompareId() : null;
    final sessions = <Session>[];
    final failed = <String>[];
    Map<String, ({String path, String relative})>? firstPlanUploaded;
    Object? problem;
    var queued = true;
    for (var index = 0; index < count; index++) {
      final which = setup.planAgent(index, agent, choices)!;
      final planExtra = which == agent ? now.extra : const <String>[];
      final planStart = index == 0 ? setup.start : setup.planStart(index, agent, choices);
      final resolved = resolveLaunchContextWindow(
        agent: which,
        start: planStart,
        extraArgs: planExtra,
        models: _modelsOf(space, which),
        agyDefaultContextWindow: widget.prefs?.agentDefaultContextWindow('agy'),
      );
      Session? createdSession;
      try {
        final singleWithPrompt = group == null && !hasStaged && first.isNotEmpty;
        createdSession = await space.createSession(
          projectId: project.id,
          agent: which,
          // 方案 A 照輸入卡；其他方案照它自己的模式、模型與思考強度，啟動參數只給跟方案 A 同一個 CLI 的（參數是那個 CLI 的）。
          args: index == 0 ? now.args : [...startArgs(which, resolved.start), ...planExtra],
          worktree: now.worktreeOn ? (name: group != null ? planWorktreeName(name, index) : name, base: base) : null,
          compare: group == null ? null : {'id': group, 'plan': planLetters[index], 'plans': count},
          profile: setup.planProfile(index, agent, choices, now.book),
          contextWindow: resolved.contextWindow,
          initialPrompt: singleWithPrompt ? first : null,
        );
        if (space.capabilities['sessionContextWindow'] != true && resolved.contextWindow != null) {
          widget.prefs?.setSessionContextWindow(createdSession.id, resolved.contextWindow);
        }
        var promptToQueue = first;
        if (hasStaged) {
          final uploaded = await _uploadStagedToSession(space.api, createdSession.id, stagedItems);
          firstPlanUploaded ??= uploaded;
          promptToQueue = _resolveStagedPrompt(first, which, uploaded);
        }
        Session session = createdSession;
        if (group == null && promptToQueue.isNotEmpty) {
          final ensured = await _ensureInitialPromptQueued(space, createdSession, promptToQueue);
          session = ensured.session;
          if (!ensured.clearDraft) queued = false;
        } else {
          final outcome = await _queueFirst(space, createdSession, promptToQueue);
          if (outcome.enqueued && index == 0) {
            session = _withOptimisticInitialPrompt(space, createdSession, promptToQueue);
          }
          if (!outcome.clearDraft) queued = false;
        }
        sessions.add(session);
      } catch (error) {
        if (hasStaged && createdSession != null) {
          await _rollbackEmptySession(space, createdSession.id);
        }
        if (group == null) rethrow;
        problem ??= error;
        failed.add('方案 ${planLetters[index]} 没能开始：$error');
      }
    }
    if (sessions.isEmpty) throw problem!;
    // 統籌：它等各方案做完第一輪才收到那段話（後端照各方案的狀態送，見 queue.rs 的 release_briefs）。
    final start = sessions.first.worktree;
    if (group != null && setup.lead && sessions.length >= 2 && first.isNotEmpty && start != null) {
      final which = setup.planAgent(planLead, agent, choices)!;
      final leadTask = hasStaged && firstPlanUploaded != null
          ? _resolveStagedPrompt(first, which, firstPlanUploaded, useAbsolutePath: true)
          : first;
      final brief = leadBrief(
        leadTask,
        [
          for (final session in sessions)
            (
              letter: session.compare?.plan ?? '',
              setup: now.menus.setupText(
                session.agent,
                setup.planStart(_planIndex(session), agent, choices),
                setup.planProfile(_planIndex(session), agent, choices, now.book),
              ),
              dir: sessionWorkPath(session.worktree, project.path, session.directory) ?? '',
              branch: session.worktree?.branch ?? '',
            ),
        ],
        start.base,
        start.baseCommit,
        worktreeBranch(name),
      );
      try {
        final leadExtra = which == agent ? now.extra : const <String>[];
        final leadStart = setup.planStart(planLead, agent, choices);
        final resolved = resolveLaunchContextWindow(
          agent: which,
          start: leadStart,
          extraArgs: leadExtra,
          models: _modelsOf(space, which),
          agyDefaultContextWindow: widget.prefs?.agentDefaultContextWindow('agy'),
        );
        final lead = await space.createSession(
          projectId: project.id,
          agent: which,
          args: [...startArgs(which, resolved.start), ...leadExtra],
          worktree: (name: name, base: base),
          compare: {'id': group, 'plan': '', 'plans': count, 'lead': true, 'brief': brief},
          profile: setup.planProfile(planLead, agent, choices, now.book),
          contextWindow: resolved.contextWindow,
        );
        if (space.capabilities['sessionContextWindow'] != true && resolved.contextWindow != null) {
          widget.prefs?.setSessionContextWindow(lead.id, resolved.contextWindow);
        }
        // 取個名字：它的第一句話是那一長段統籌的說明，標題列寫成「统筹：任務」比較好認。
        try {
          final titleSource = hasStaged
              ? () {
                  final cleanText = splitUploadRefs(first).text.trim();
                  return cleanText.isEmpty ? '查看附件' : cleanText;
                }()
              : first;
          await space.api.patch<Object?>('/sessions/${Uri.encodeComponent(lead.id)}', {'name': leadName(titleSource)});
        } catch (_) {}
        sessions.add(lead);
      } catch (error) {
        failed.add('统筹没能开始：$error');
      }
    }
    return (sessions: sessions, failed: failed, queued: queued);
  }

  /// 會話是第幾個方案（認不出來的照方案 A）。
  static int _planIndex(Session session) => math.max(0, planLetters.indexOf(session.compare?.plan ?? ''));

  /// 螢幕鍵盤的換行鍵寫成「发送」、按了直接開始（網頁端的 enterKeyHint='send'）。網頁版照舊是換行鍵：瀏覽器的 Enter 會經
  /// [_enterKey] 送出，再交給輸入法的動作就送了兩次。
  bool get _sendKey => !kIsWeb && UiScale.touchOf(context) && ViewPrefs.of(context).enterSends;

  /// 實體鍵盤的回車（網頁端 NewDraft.tsx 的 onKeyDown）：⌘／Ctrl+回車一律開始；設定了「回车发送」時單按也開始，
  /// Shift+回車換行。組字中的回車是確認候選字，不攔。
  KeyEventResult _enterKey(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    final keyboard = HardwareKeyboard.instance;
    final commands = _commandSuggestions;
    if (commands.isNotEmpty &&
        event is KeyDownEvent &&
        !keyboard.isControlPressed &&
        !keyboard.isMetaPressed &&
        !keyboard.isAltPressed) {
      if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
        final direction = key == LogicalKeyboardKey.arrowDown ? 1 : -1;
        setState(() => _commandSelected = (_commandSelected + direction + commands.length) % commands.length);
        return KeyEventResult.handled;
      }
      if (!keyboard.isShiftPressed &&
          (key == LogicalKeyboardKey.tab || key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter)) {
        _pickCommand(commands[_commandSelected.clamp(0, commands.length - 1)]);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.escape) {
        setState(() => _dismissedCommand = widget.text.text);
        return KeyEventResult.handled;
      }
    }
    if (key != LogicalKeyboardKey.enter && key != LogicalKeyboardKey.numpadEnter) return KeyEventResult.ignored;
    if (event is KeyUpEvent || widget.text.value.composing.isValid) return KeyEventResult.ignored;
    final modifier = keyboard.isMetaPressed || keyboard.isControlPressed;
    if ((ViewPrefs.of(context).enterSends && !keyboard.isShiftPressed) || modifier) {
      // 按住不放的重複不再送。
      if (event is KeyDownEvent) unawaited(_send());
      return KeyEventResult.handled;
    }
    // 輸入框的動作是換行時交給它自己換行；是「发送」時自己插入，不然會被當成送出。
    if (!_sendKey) return KeyEventResult.ignored;
    _insertNewline();
    return KeyEventResult.handled;
  }

  Future<void> _send({PoolBranchChoice? branchChoice, PoolArchiveConfirm? archiveConfirm}) async {
    final now = _derive();
    final project = now.project;
    final replica = now.replica;
    final space = now.space;
    final agent = now.agent;
    if ((project == null && replica == null) ||
        space == null ||
        agent == null ||
        _sending ||
        now.worktreeProblem != null) {
      return;
    }
    if (now.remoteExecution && !now.remoteAuthorized && project != null) {
      // 按了送出才發現還沒授權：授權好就接著送出，取消時留著草稿。
      if (!await _openAuthorizeForProject(project, focusServerId: now.executionServerId)) return;
      if (!mounted || !_derive().remoteAuthorized) return;
      return _send(branchChoice: branchChoice, archiveConfirm: archiveConfirm);
    }
    // 接著最近的對話時可以不寫第一句話（恢復了再說）。
    if (!now.plain && widget.text.text.trim().isEmpty && !now.resumeOn) return;
    _lastAttemptedDraft = widget.text.text;
    _flashTimer?.cancel();
    _worktreeHintTimer?.cancel();
    final transfer = replica != null || now.remoteExecution ? PoolTransfer() : null;
    setState(() {
      _sending = true;
      _transfer = transfer;
      _error = '';
      _pendingNotice = '';
      _preparingWorktree = false;
      _replicaErrorRetryable = false;
      _branchChoiceError = null;
      _branchChoiceBusyMode = branchChoice?.mode;
      _archiveError = null;
    });
    if (now.worktreeOn && !now.remoteExecution && replica == null) {
      _worktreeHintTimer = Timer(worktreePrepareHintDelay, () {
        if (mounted && _sending) setState(() => _preparingWorktree = true);
      });
    }
    _syncPasteFocus();
    final sentDraft = widget.text.text;
    try {
      var first = '';
      if (!now.plain && sentDraft.trim().isNotEmpty) {
        // 插件先處理要送的文字（例如發送前自動轉換）；插件說不送（null）就不送，草稿原樣保留。轉換可能要等字典載入：這段
        // 時間送出鍵照樣轉圈，不會再送一次。
        final converted = await prepareSendWith(_addons, normalizeSlashCommand(_commands, spacedRefs(sentDraft)));
        if (converted == null) return;
        first = converted.trim();
      }
      if (!now.plain && first.isEmpty && !now.resumeOn) return;
      final created = await _create(now, first, branchChoice: branchChoice, archiveConfirm: archiveConfirm);
      // 只清空已送出的那一段：若草稿全等於送出快照就清空；若送出期間在後方補打新字，只去掉開頭已送出部分並保留新字與組字。
      if (created.queued) {
        final current = widget.text.text;
        if (current == sentDraft) {
          widget.text.clear();
        } else if (sentDraft.isNotEmpty && current.startsWith(sentDraft)) {
          final rest = current.substring(sentDraft.length);
          final value = widget.text.value;
          final shift = sentDraft.length;
          final sel = value.selection;
          final comp = value.composing;
          widget.text.value = TextEditingValue(
            text: rest,
            selection: sel.isValid
                ? TextSelection(
                    baseOffset: math.max(0, sel.baseOffset - shift),
                    extentOffset: math.max(0, sel.extentOffset - shift),
                    affinity: sel.affinity,
                    isDirectional: sel.isDirectional,
                  )
                : TextSelection.collapsed(offset: rest.length),
            composing: comp.isValid && comp.start >= shift
                ? TextRange(start: comp.start - shift, end: comp.end - shift)
                : TextRange.empty,
          );
        }
      }
      // 有的方案沒開成：已經開始的照樣打開，上方寫出哪一個沒開成（提示畫在最上層，換到會話之後還在）。
      if (created.failed.isNotEmpty && mounted) showGitNotice(context, created.failed.join('；'), error: true);
      final keepStagedPaths = {
        for (final pill in pillsOf(widget.text.text))
          if (_cfg.stagedUploads.containsKey(pill.path)) pill.path,
      };
      _branchChoice = null;
      _branchChoiceError = null;
      _branchChoiceBusyMode = null;
      _pendingBranchChoice = null;
      _archivePrompt = null;
      _archivePromptUpdated = false;
      _archiveError = null;
      _cfg.reset(keepStagedPaths: keepStagedPaths);
      widget.onCreated(created.sessions.first);
    } catch (error) {
      if (mounted) {
        final archivePrompt = PoolArchivePrompt.fromApiError(error);
        final prompt = PoolBranchChoicePrompt.fromApiError(error);
        setState(() {
          if (archivePrompt != null) {
            _archivePrompt = archivePrompt;
            _archivePromptUpdated = archiveConfirm != null;
            _archiveError = null;
            _pendingBranchChoice = branchChoice ?? _pendingBranchChoice;
            _branchChoice = null;
            _branchChoiceError = null;
            _error = '';
            _replicaErrorRetryable = false;
          } else if (_archivePrompt != null && archiveConfirm != null) {
            // directory_in_use 等錯誤：保留卡片與同一次確認的冪等鍵，原位顯示後端說明供重試。
            _archiveError = error is ApiError ? error.message : error.toString();
            _error = '';
            _replicaErrorRetryable = false;
          } else if (prompt != null) {
            _archivePrompt = null;
            _archivePromptUpdated = false;
            _archiveError = null;
            _pendingBranchChoice = null;
            _branchChoice = prompt;
            _branchChoiceError = null;
            _error = '';
            _replicaErrorRetryable = false;
          } else if (_branchChoice != null && branchChoice != null) {
            if (error is ApiError && error.code == 'changed') {
              // 兩邊分支在途中又改變：收起舊的選擇、清掉冪等鍵，顯示原因讓使用者重新送出。
              _branchChoice = null;
              _branchChoiceError = null;
              _cfg.executeKeys.reset();
              _error = error.message;
              _replicaErrorRetryable = true;
            } else {
              // dirty、busy_session、ignored_conflict、paused 等：原位顯示後端 error 並保留選擇以便改選。
              _branchChoiceError = error is ApiError ? error.message : error.toString();
              _error = '';
              _replicaErrorRetryable = false;
            }
          } else if (error is WorktreeCreatePendingException) {
            _pendingNotice = error.message;
            _error = '';
            _replicaErrorRetryable = false;
          } else if (!isPoolCancelled(error)) {
            _error = error is ApiError ? error.message : error.toString();
            _replicaErrorRetryable = replica != null || now.remoteExecution;
          }
        });
      }
    } finally {
      _worktreeHintTimer?.cancel();
      _worktreeHintTimer = null;
      if (mounted) {
        setState(() {
          _sending = false;
          _preparingWorktree = false;
          _transfer = null;
          _branchChoiceBusyMode = null;
        });
        _syncPasteFocus();
      }
      transfer?.dispose();
    }
  }

  /// 接著之前的一段對話：目錄還不是項目時先以目錄名建立項目，再用 CLI 自己的恢復參數在本機開（網頁端 App.tsx 的
  /// resumeHistory）。這段對話以前在 Tap-Code 開過時，新的執行取代舊的那一筆。
  Future<void> _resume(HistoryItem item) async {
    final local = _workspace.spaces.firstOrNull;
    if (local == null || _resuming != null) return;
    setState(() {
      _resuming = '${item.agent}:${item.agentSessionId}';
      _error = '';
    });
    try {
      var target = item.projectId ?? local.projects.where((project) => project.path == item.cwd).firstOrNull?.id;
      if (target == null) {
        final created = await local.createProject(name: basename(item.cwd), path: item.cwd);
        target = created.id;
      }
      final session = await local.createSession(
        projectId: target,
        agent: item.agent,
        args: resumeArgs(item.agent, item.agentSessionId),
        replaces: item.tapSessionId,
      );
      // 歷史對話記著每段對話對應的會話：下次看時重讀。
      invalidateHistory();
      _history.remove(_keyOf(local, 'history'));
      widget.onCreated(session);
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _resuming = null);
    }
  }

  // ---- 畫面 ----

  @override
  Widget build(BuildContext context) {
    final prefs = widget.prefs;
    final listenable = prefs == null ? widget.workspace : Listenable.merge([widget.workspace, prefs]);
    return DefaultTextStyle.merge(
      // 行高多出來的空間上下平分（CSS 的 half-leading）。
      style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
      child: ListenableBuilder(listenable: listenable, builder: (context, _) => _page(context)),
    );
  }

  Widget _page(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final mobile = UiScale.mobileOf(context);
    final local = _workspace.spaces.firstOrNull;
    _syncPoolReplicas(local);
    final now = _derive();
    final project = now.project;
    final replica = now.replica;
    final space = now.space;
    final agent = now.agent;
    // 插件跟著這一頁的 CLI 與選中項目所在的那台（換了就重建）。
    _syncAddons(agent ?? defaultCli, space?.api);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final safeBottom = MediaQuery.viewPaddingOf(context).bottom;
    // `.draft`：手機上左右留 6，底部至少讓出 Home 指示條；外接硬體鍵盤（keyboard == 0）聚焦時保留 safeBottom，
    // 軟體鍵盤升起時平滑扣除安全區，收起時逐步接回避免跳動。
    final bottom = math.max(6.0, safeBottom - keyboard);

    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    // 「接着之前的对话」：手機上、電腦收起會話欄時才列；CLI 最近的對話是本機的（其他伺服器的項目不列）。
    final listed = mobile || !(widget.prefs?.sidebar ?? true);
    final projectLocal = project != null && local != null && space == local;
    if (listed && projectLocal && local.capabilities['history'] == true) _ensureHistory(local);
    final history = local == null ? null : _history[_keyOf(local, 'history')]?.items;
    final recents = !listed || history == null
        ? const <HistoryItem>[]
        : draftRecents(openRecents(history, _workspace.sessions, null), project, local: projectLocal);
    final recentList = recents.isEmpty
        ? null
        : _Recents(
            items: recents,
            resuming: _resuming,
            disabled: _resuming != null || _sending,
            onResume: (item) => unawaited(_resume(item)),
          );

    final editing = _setup.editing(now.planned);
    final editAgent = _setup.planAgent(editing, agent, now.choices) ?? '';
    final editProfile = _setup.planProfile(editing, agent, now.choices, now.book);
    final editProfiles = editAgent.isEmpty ? null : now.menus.profileMenu(editAgent, editProfile);
    final chosen = [
      if (now.planned) '${_setup.plans} 个方案',
      if (editProfiles != null && editProfile != null && editProfile != editProfiles.options.firstOrNull?.value)
        '配置 ${editProfiles.current?.name ?? ''}',
      ...chosenSummary(
        resume: now.resumeOn,
        worktree: now.worktreeOn,
        worktreeName: _worktreeName.text,
        extra: now.extra.length,
      ),
    ];
    // 輸入卡與底下的選項：焦點在裡面時鍵盤打開，主題的底跟著上移（[KeyboardLift]；網頁端在 iPhone 上是 iOS 把整頁捲到底，
    // `.app` 的底邊貼著鍵盤）。
    final main = KeyboardLift(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 手機：最近的對話在輸入卡上面（`.draft-recent` 的 order: -1）。
          if (mobile && recentList != null) Padding(padding: const EdgeInsets.only(bottom: 12), child: recentList),
          // 首次送出取得共享副本或遠端池化執行失敗時在輸入卡上方提示具體原因並提供「重试」，保留輸入草稿與冪等鍵。
          if (_archivePrompt != null && (now.remoteExecution || now.replica != null))
            PoolBranchChoiceCard.archive(
              archivePrompt: _archivePrompt!,
              archiveUpdated: _archivePromptUpdated,
              busy: _sending,
              error: _archiveError,
              onArchiveConfirm: () =>
                  unawaited(_send(branchChoice: _pendingBranchChoice, archiveConfirm: _archivePrompt!.toConfirm())),
              onCancel: () => setState(() {
                _archivePrompt = null;
                _archivePromptUpdated = false;
                _archiveError = null;
                _pendingBranchChoice = null;
                _cfg.executeKeys.reset();
                _cfg.replicaLaunchKeys.reset();
              }),
            )
          else if (_branchChoice != null && now.remoteExecution)
            PoolBranchChoiceCard(
              serverName: space?.remote?.name ?? space?.server.name ?? now.executionServerId ?? '',
              prompt: _branchChoice!,
              busy: _sending,
              busyMode: _branchChoiceBusyMode,
              error: _branchChoiceError,
              onFollow: () => unawaited(
                _send(
                  branchChoice: PoolBranchChoice(mode: 'follow', branch: _branchChoice!.sourceBranch),
                ),
              ),
              onKeep: () => unawaited(
                _send(
                  branchChoice: PoolBranchChoice(mode: 'keep', branch: _branchChoice!.replicaBranch),
                ),
              ),
            ),
          if (_error.isNotEmpty && _replicaErrorRetryable)
            _ReplicaErrorBanner(message: _error, busy: _sending, onRetry: () => unawaited(_send())),
          if (now.remoteExecution && !now.remoteAuthorized && project != null)
            _RemoteAuthorizePromptBar(
              serverName: space?.remote?.name ?? space?.server.name ?? now.executionServerId!,
              onAuthorize: () => unawaited(_openAuthorizeForProject(project, focusServerId: now.executionServerId)),
            ),
          _composer(c, now),
          if (project == null && replica == null) _Note(text: '还没有项目目录。', action: '添加一个', onAction: _addProject),
          if (now.usable.isEmpty) _Error('执行机器上没有找到可用的 CLI，先在设置里指定 ${clis.map((cli) => cli.name).join(' 或 ')} 的路径。'),
          if (_sending && _preparingWorktree) const _StatusNote(worktreePreparingHint, busy: true),
          if (_pendingNotice.isNotEmpty) _StatusNote(_pendingNotice),
          if (_error.isNotEmpty && !_replicaErrorRetryable) _Error(_error),
          Padding(
            padding: mobile ? const EdgeInsets.fromLTRB(6, 8, 6, 0) : EdgeInsets.fromLTRB(6 * px, 12 * px, 6 * px, 0),
            child: Wrap(
              spacing: 18 * px,
              runSpacing: 4 * px,
              children: [
                if (!now.plain)
                  TextFieldTapRegion(
                    child: DropMenu(
                      up: true,
                      anchor: (open, toggle) {
                        final disabled = _sending || _attaching;
                        final k = cssPx(context);
                        return Semantics(
                          button: true,
                          expanded: open,
                          enabled: !disabled,
                          label: '添加附件',
                          excludeSemantics: true,
                          child: _DraftActionFrame(
                            onTap: disabled ? null : toggle,
                            builder: (color) => Row(
                              mainAxisSize: MainAxisSize.min,
                              spacing: 6 * k,
                              children: [
                                if (_attaching)
                                  Spinner(size: 14 * k, color: color)
                                else
                                  TapIconView(TapIcon.paperclip, size: 14 * k, color: color),
                                Text(
                                  '添加附件',
                                  style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: color),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                      builder: (context, levels) {
                        final touch = UiScale.touchOf(context);
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (touch)
                              DropItem(
                                icon: TapIcon.camera,
                                label: '拍照上传',
                                onTap: () => levels.choose(() => unawaited(_pickAttachments(true))),
                              ),
                            DropItem(
                              icon: TapIcon.imagePlus,
                              label: '上传图片',
                              onTap: () => levels.choose(() => unawaited(_pickAttachments(true))),
                            ),
                            DropItem(
                              icon: TapIcon.paperclip,
                              label: '上传文件',
                              onTap: () => levels.choose(() => unawaited(_pickAttachments(false))),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                _MoreToggle(
                  open: _more,
                  chosen: _more ? '' : chosen.join(' · '),
                  onTap: () {
                    final opening = !_more;
                    setState(() => _more = opening);
                    if (opening && mobile) {
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        final ctx = _moreKey.currentContext;
                        if (ctx != null && ctx.mounted) {
                          unawaited(
                            Scrollable.ensureVisible(
                              ctx,
                              duration: const Duration(milliseconds: 220),
                              curve: tapEase,
                              alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
                            ),
                          );
                        }
                      });
                    }
                  },
                ),
                if (!now.plain &&
                    !now.remoteExecution &&
                    project != null &&
                    now.planRepo &&
                    space?.capabilities['githubIssues'] == true)
                  _DraftAction(
                    icon: TapIcon.circleDot,
                    label: '从 Issue 开始',
                    onTap: () => unawaited(_pickFromIssue(now)),
                  ),
                if (!_more &&
                    now.worktreeOn &&
                    !now.remoteExecution &&
                    project != null &&
                    now.planReady &&
                    space?.capabilities['worktreeSetup'] == true)
                  _DraftAction(
                    icon: TapIcon.slidersHorizontal,
                    label: switch (worktreeSetupSummary(
                      _worktreeSetups[_keyOf(space!, 'wtsetup:${project.id}')]?.config,
                    )) {
                      final summary? => '环境准备（$summary）',
                      null => '环境准备',
                    },
                    onTap: () => unawaited(_openWorktreeSetup(space, project)),
                  ),
                // 那台有歷史對話的功能才有（網頁端的 here.capabilities.history）。
                if (space?.capabilities['history'] == true)
                  _DraftAction(
                    icon: TapIcon.history,
                    label: '历史对话',
                    onTap: widget.onHistory ?? () => widget.onMissing('历史对话'),
                  ),
                if (widget.onNewTeam != null)
                  _DraftAction(icon: TapIcon.messagesSquare, label: '新建团队协作', onTap: widget.onNewTeam!),
              ],
            ),
          ),
          if (_more)
            KeyedSubtree(
              key: _moreKey,
              child: Padding(padding: const EdgeInsets.only(top: 10), child: _morePanel(c, now)),
            ),
          if (!mobile && recentList != null)
            Padding(
              padding: EdgeInsets.only(top: 28 * px),
              child: recentList,
            ),
        ],
      ),
    );
    // 首頁也是一個會話區（`.session.draft-view` 的 --session-bg；主題包可以是漸層或圖檔）。
    // 僅保留中央主吉祥物，不再在輸入卡右上角重複繪製第二隻像素小圖。
    return SessionDrop(
      enabled: !now.plain && !_sending,
      top: !mobile && widget.tabs != null ? 46 * px : 0,
      onFiles: _dropFiles,
      child: NotchPage(
        bar: !mobile && widget.tabs != null ? 46 * px : 0,
        paint: ThemePaints.of(context).session,
        color: c.sessionBg,
        child: SafeArea(
          bottom: false,
          child: Padding(
            padding: EdgeInsets.only(bottom: keyboard),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.tabs case final tabs? when !mobile)
                  TabRow(tabs: tabs)
                else
                  _Header(
                    waiting: widget.waiting,
                    onMenu: widget.onMenu,
                    onMenuLongPress: widget.onMenuLongPress,
                    updates: widget.updates,
                  ),
                // 首次發送取得共享副本或遠端池化執行時於對話頂部顯示進度橫條。
                if (_sending && (replica != null || now.remoteExecution))
                  _ReplicaAcquiringBar(
                    serverName: replica != null
                        ? (replica.serverName.isNotEmpty ? replica.serverName : '来源执行内核')
                        : (space?.remote?.name ?? space?.server.name ?? '远程内核'),
                    alreadyCloned: replica?.isCloned ?? false,
                    remoteExecution: now.remoteExecution,
                    transfer: _transfer,
                  ),
                Expanded(
                  child: DraftSurface(
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      // 背景失焦不建立整頁點按語意，避免網頁引擎延後交付拖動事件。
                      excludeFromSemantics: true,
                      onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
                      child: LayoutBuilder(
                        builder: (context, box) => mobile
                            ? SingleChildScrollView(
                                padding: EdgeInsets.fromLTRB(6, 0, 6, bottom),
                                child: _HeroFill(
                                  minHeight: math.max(0.0, box.maxHeight - bottom),
                                  hero: _hero(c, agent),
                                  main: main,
                                ),
                              )
                            : _desktopBody(box, _hero(c, agent, desktop: true), main),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 電腦版（`.draft`：內距 24 24 12vh）：招呼與輸入卡最寬 720、在畫面中間偏上（上下的 auto margin，內容比畫面高時從
  /// 頂端排起、捲得到輸入卡），中間隔 24。
  Widget _desktopBody(BoxConstraints box, Widget hero, Widget main) {
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final top = 24 * px;
    final bottom = MediaQuery.sizeOf(context).height * 0.12;
    final width = math.max(0.0, math.min(720 * px, box.maxWidth - 48 * px));
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(24 * px, top, 24 * px, bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: math.max(0.0, box.maxHeight - top - bottom)),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(width: width, child: hero),
            SizedBox(height: 24 * px),
            SizedBox(width: width, child: main),
          ],
        ),
      ),
    );
  }

  /// 標題區（`.draft-hero`）：CLI 的吉祥物（換 CLI 時輕輕縮放進來）與打招呼。太矮（鍵盤打開、「更多选项」展開）時裁掉，
  /// 不畫到輸入卡上。電腦版（[desktop]）不裁：吉祥物 112×70，招呼 24。
  Widget _hero(TapColors c, String? agent, {bool desktop = false}) {
    if (desktop) return _desktopHero(c, agent);
    // 像素小圖關掉時畫 CLI 的圖示（`.draft-mark` 原本的內容）。
    final mascot = agent == null || !ViewPrefs.mascotsOf(context) ? null : cliOf(agent)?.mascot;
    final greetingSize = TapSizes.greetingSize * 21 / 24 * 13 / 14;
    return ClipRect(
      child: Center(
        child: SingleChildScrollView(
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _MarkIn(
                key: ValueKey(agent ?? ''),
                child: mascot != null
                    ? MascotView(Mascot.named(mascot), pose: MascotPose.hello, width: 88, height: 55)
                    : SizedBox(
                        width: 44,
                        height: 44,
                        child: Center(
                          child: agent == null
                              ? TapIconView(TapIcon.bot, size: 30, stroke: 1.5, color: c.fg)
                              : AgentIcon(agent, size: 30),
                        ),
                      ),
              ),
              const SizedBox(height: 8),
              // 主題可以把問候畫成漸層字（--greeting-paint，見 ui/theme_surface.dart）。
              GreetingText(
                '$_hello，想做点什么？',
                textAlign: TextAlign.center,
                // 手機是 `calc(var(--greeting-size) * 21 / 24 * var(--scale))`（官方 19.5），行高 1.3、字距 -0.01em。
                style: TapText.sans(
                  greetingSize,
                  height: greetingSize * 1.3,
                  weight: FontWeight.w600,
                  color: c.greetingFg,
                  letterSpacing: -greetingSize / 100,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _desktopHero(TapColors c, String? agent) {
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final mascot = agent == null || !ViewPrefs.mascotsOf(context) ? null : cliOf(agent)?.mascot;
    // 招呼：`--greeting-size`（官方 24，主題可以改）乘介面縮放，行高 1.3、字距 -0.01em。
    final size = TapSizes.greetingSize * 13 / 14;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _MarkIn(
          key: ValueKey(agent ?? ''),
          child: mascot != null
              ? MascotView(Mascot.named(mascot), pose: MascotPose.hello, width: 112 * px, height: 70 * px)
              : SizedBox(
                  width: 44 * px,
                  height: 44 * px,
                  // 圖示是 30 個 CSS 像素（`<AgentIcon size={30} />`），跟外框一起乘。
                  child: Center(
                    child: agent == null
                        ? TapIconView(TapIcon.bot, size: 30 * px, stroke: 1.5, color: c.fg)
                        : AgentIcon(agent, size: 30 * px),
                  ),
                ),
        ),
        SizedBox(height: 8 * px),
        GreetingText(
          '$_hello，想做点什么？',
          textAlign: TextAlign.center,
          style: TapText.sans(
            size,
            height: size * 1.3,
            weight: FontWeight.w600,
            color: c.greetingFg,
            letterSpacing: -size / 100,
          ),
        ),
      ],
    );
  }

  /// 輸入卡（`.composer.draft-composer`）：多方案時上方一排方案標籤；第一句話；底下兩行，第一行項目、CLI、配置、審批模式
  /// 與「＋ 方案」（多方案時 CLI 前面寫正在設定哪一個），第二行靠右是模型、思考強度與送出。
  Widget _composer(TapColors c, _Now now) {
    _syncCommands(now);
    final shadows = TapTheme.of(context).shadows;
    final focused = _focus.hasFocus;
    final style = TapText.sans(13, height: 20.15, color: c.fg);
    // 跟會話的輸入卡一樣：滑鼠操作時寫出怎麼送出，觸控不寫（網頁端照 coarsePointer 分）。
    final hint = UiScale.touchOf(context)
        ? ''
        : '（${sendHint(enterSends: ViewPrefs.of(context).enterSends, mac: ViewPrefs.mac)}）';
    final maxHeight = (MediaQuery.sizeOf(context).height * 0.32).clamp(0.0, 168.0);
    final project = now.project;
    final replica = now.replica;
    final space = now.space;
    final agent = now.agent;
    final plain = now.plain;
    final shell = now.shell;
    final name = agent == null ? 'CLI' : _nameOf(agent, space);
    final setup = _setup;
    final choices = now.choices;
    final menus = now.menus;
    final planned = now.planned;
    final ready = (project != null || replica != null) && agent != null && !_sending && now.worktreeProblem == null;
    final text = widget.text.text.trim();
    final canSend = ready && (plain || text.isNotEmpty || now.resumeOn);

    // 每個接好的 CLI 一份模型清單（用到才讀）：這一頁的 CLI，多方案時加上各方案與統籌的。
    bool usesAgent(String which) =>
        agent == which ||
        (planned &&
            ([for (var index = 1; index < setup.plans; index++) setup.planAgent(index, agent, choices)]
                    .contains(which) ||
                (setup.lead && setup.planAgent(planLead, agent, choices) == which)));
    if (space != null) {
      for (final cli in clis) {
        if (usesAgent(cli.id)) _ensureModels(space, cli.id);
      }
    }

    // 下方那一排：單一會話時是這個會話的；多方案時是選中的那一個方案（或統籌）的。
    final editing = setup.editing(planned);
    final editAgent = setup.planAgent(editing, agent, choices) ?? '';
    final editProfile = setup.planProfile(editing, agent, choices, now.book);
    final editStart = setup.planStart(editing, agent, choices);
    void pickStart(StartPatch patch) => setState(() {
      setup.pickPlanStart(editing, patch, agent, choices);
      if (editing == 0 && editAgent.isNotEmpty) {
        _cfg.cliPrefs[editAgent] = (profile: setup.profile, mode: setup.start.mode, effort: setup.start.effort);
      }
    });
    final startable = cliOf(editAgent)?.options != null;

    final mobile = UiScale.mobileOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final k = cssPx(context);
    final projectChip = _ProjectPicker(
      workspace: _workspace,
      selected: project,
      selectedReplica: replica,
      sharedReplicas: _selectableSharedReplicas(),
      tight: mobile,
      disabled: _sending,
      onSelect: (id) {
        setState(() => _setProject(id));
        widget.onPick?.call(projectId: id);
      },
      onSelectReplica: (picked) => setState(() => _setReplica(picked)),
      onAddProject: _addProject,
    );
    final localSpace = _workspace.hostSpace;
    final execRelays = [
      for (final s in _workspace.relays)
        if (s.remote != null && s.remote!.state != 'pairing') s,
    ];
    final relayBackendIds = {
      for (final s in execRelays)
        if (s.remote?.backendId case final bid? when bid.isNotEmpty) bid,
    };
    final relayUrls = {
      for (final s in execRelays)
        if (s.remote?.url case final u? when u.trim().isNotEmpty) normalizePoolServerUrl(u),
    };
    final activeDirectId = _workspace.servers.active?.id;
    final localBackendId = localSpace?.info?.backendId;
    final savedDirects = <Server>[
      for (final srv in _workspace.servers.list)
        if (srv.id != activeDirectId &&
            srv.id != localBackendId &&
            !srv.usesBridgedRoute &&
            srv.address.trim().isNotEmpty &&
            !isLoopbackAddress(srv.address) &&
            !relayBackendIds.contains(srv.id) &&
            !relayUrls.contains(normalizePoolServerUrl(srv.address)))
          srv,
    ];
    final showExecPicker =
        replica == null &&
        project != null &&
        (project.server == null || project.server!.isEmpty) &&
        localSpace?.capabilities['kernelPool'] == true &&
        (execRelays.isNotEmpty || savedDirects.isNotEmpty);
    final execChip = !showExecPicker
        ? null
        : _ExecutionLocationPicker(
            relays: execRelays,
            savedDirects: savedDirects,
            selectedServerId: now.executionServerId,
            localShare: now.localShare,
            peers: _localPeers,
            tight: mobile,
            disabled: _sending,
            onSelect: (serverId) => unawaited(_selectExecutionServer(serverId, project)),
            onManageAuthorize: () => unawaited(_openAuthorizeForProject(project)),
            onOpenGuide: _openPoolGuide,
          );
    void pickAgent(String id) {
      setState(() => _agent = id);
      widget.onPick?.call(agent: id);
    }

    // 膠囊上的 CLI 圖示是 14 個 CSS 像素（`<AgentIcon size={14} />`，電腦上乘 desktopPx，跟其他膠囊的圖示一樣大）。
    final glyph = 14 * cssPx(context);
    // 多方案時方案的 CLI：只能選看得出忙閒、能排隊的 CLI。方案 A 換 CLI 就是換這一頁的 CLI。
    final cliChip = planned
        ? OptionMenu(
            label: 'CLI',
            icon: TapIcon.bot,
            glyph: AgentIcon(editAgent, size: glyph),
            text: _nameOf(editAgent, space),
            tight: mobile,
            value: editAgent,
            options: [
              for (final id in choices)
                OptionItem(value: id, label: _nameOf(id, space), description: _noteOf(id, space)),
            ],
            disabled: _sending,
            onSelect: (id) => editing == 0 ? pickAgent(id) : setState(() => setup.pickPlanAgent(editing, id)),
          )
        : OptionMenu(
            label: 'CLI',
            icon: TapIcon.bot,
            glyph: agent == null ? null : AgentIcon(agent, size: glyph),
            text: name,
            tight: mobile,
            value: agent,
            options: [
              for (final id in now.usable)
                OptionItem(value: id, label: _nameOf(id, space), description: _noteOf(id, space)),
            ],
            disabled: _sending || now.usable.isEmpty,
            onSelect: pickAgent,
          );
    final modeOptions = startable ? menus.modeOptions(editAgent, editProfile) : const <OptionItem>[];
    final modeShort = startable ? menus.modeText(editAgent, editStart.mode, short: true, id: editProfile) : '';
    final modeDanger = modeOptions.any((opt) => opt.value == editStart.mode && opt.danger != null);
    final modeChip = !startable
        ? null
        : OptionMenu(
            label: '审批模式',
            icon: TapIcon.shieldCheck,
            text: modeShort,
            danger: modeDanger,
            look: ChipLook.mode,
            value: editStart.mode,
            options: modeOptions,
            disabled: _sending,
            onSelect: (mode) => pickStart(StartPatch(mode: mode)),
          );
    // 底行左側：項目、方案標記（多方案時）、CLI、審批模式；手機上審批模式僅顯示 32px 盾牌圖示，
    // 讓出空間優先完整顯示項目與 CLI 名稱，名稱過長時才按比例截斷且不換成兩行。
    // 選了遠端時「执行位置」多留一些，看得到是哪一台；CLI 有自己的圖示，先縮它。
    final remotePicked = mobile && now.executionServerId != null;
    final picks = <(Widget, bool, double)>[
      (projectChip, true, mobile ? 56 * k : 0),
      if (execChip != null) (execChip, true, mobile ? (remotePicked ? 84 : 48) * k : 0),
      if (planned) (_Editing(editing == planLead ? '统筹' : '方案 ${planLetters[editing]}'), false, 0),
      (cliChip, true, (remotePicked ? 44 : (mobile ? 64 : 84)) * k),
      if (modeChip != null) (modeChip, !mobile, 0),
    ];
    final pickRow = _ShrinkRow(
      gap: mobile ? 2 : 6,
      shrinks: [for (final (_, shrink, _) in picks) shrink],
      minWidths: [for (final (_, _, minW) in picks) minW],
      children: [for (final (pick, _, _) in picks) pick],
    );

    // 模型與思考強度（送出鍵左邊）：「默认」照那一組配置，沒設的照 CLI 自己的。
    Widget? modelPair;
    if (startable) {
      final toggle = menus.speedToggle(editAgent, editStart);
      final accent = cliOf(editAgent)?.pixelAccent;
      modelPair = OptionPair(
        model: OptionMenu(
          label: '模型',
          text: menus.modelText(editAgent, editStart.model, editProfile),
          after: menus.fastShown(editAgent, editStart) ? const FastModeIndicator() : null,
          look: ChipLook.model,
          compact: true,
          value: editStart.model,
          options: menus.modelOptions(editAgent, editProfile),
          toggles: [
            OptionToggle(
              label: '快速模式',
              checked: toggle.checked,
              stay: true,
              disabled: toggle.disabled,
              title: toggle.title,
              onChange: (on) => pickStart(toggle.change(on)),
            ),
          ],
          footer: ContextWindowMenuFooter(
            value: editStart.contextWindow,
            disabled: _sending,
            onChanged: (limit) => pickStart(
              limit == null ? const StartPatch(clearContextWindow: true) : StartPatch(contextWindow: limit),
            ),
          ),
          actions: [
            OptionAction(
              label: '自定义模型…',
              icon: TapIcon.plus,
              run: () => unawaited(_openCustomModelSheet(editAgent, editStart, menus, space, pickStart)),
            ),
          ],
          disabled: _sending,
          onSelect: (model) => pickStart(menus.withModel(editAgent, editStart, model)),
        ),
        effort: OptionMenu(
          label: '思考强度',
          text: menus.effortText(editAgent, editStart, editProfile),
          look: ChipLook.effort,
          value: editStart.effort,
          options: menus.effortOptions(editAgent, editStart.model, editProfile),
          slider: OptionSlider(
            low: '更快',
            high: '更强',
            reset: 'auto',
            accent: SliderAccent(color: accent?.$1 ?? c.brand, strong: accent?.$2 ?? c.brand),
          ),
          disabled: _sending,
          onSelect: (effort) => pickStart(StartPatch(effort: effort)),
        ),
      );
    }

    final sendLabel = planned
        ? '发送并开始 ${setup.plans} 个方案'
        : text.isNotEmpty
        ? '发送并开始会话'
        : '开始会话';
    final placeholder = (planned ? '给 ${setup.plans} 个方案的第一句话…' : '第一句话…') + hint;
    final pills = mobile && !plain ? pillsOf(widget.text.text) : const <Pill>[];
    if (!plain) {
      _field.pillBuilder = (pill, index, selected) => ComposerPill(
        pill: pill,
        selected: selected,
        image: pill.image ? _cfg.stagedUploads[pill.path]?.bytes : null,
        onOpen: (rect) => showComposerPillMenu(
          context,
          pill: pill,
          anchor: rect,
          onAnnotate: pill.image && _cfg.stagedUploads.containsKey(pill.path) ? () => _markupPill(pill) : null,
          onRemove: () => removePillFromController(widget.text, pill),
        ),
      );
    } else {
      _field.pillBuilder = null;
    }

    // 單行高頻底行：左邊項目、CLI 與審批模式，右邊模型、思考強度與送出鈕。
    final sendRow = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (modelPair != null) ...[Flexible(child: modelPair), const SizedBox(width: 2)],
        if (plain)
          TapButton(
            label: shell ? '打开终端' : '打开 $name',
            small: true,
            primary: true,
            busy: _sending,
            iconSize: 15,
            onPressed: ready ? _send : null,
          )
        else
          _Send(label: sendLabel, busy: _sending, onTap: canSend ? _send : null),
      ],
    );
    // `.composer`：電腦 var(--radius-xl)，手機 calc(var(--radius-lg) * 14 / 12)；聚焦時的光圈照同一個圓角。
    final radius = BorderRadius.circular(mobile ? TapSizes.radiusLg * 14 / 12 : TapSizes.radiusXl * px);
    // 主題的掛勾樣式（`[data-part="composer"]`，聚焦的狀態）：框、圓角、陰影照它；光圈照同一個圓角。
    Widget card(PartStyle part) => AnimatedContainer(
      duration: TapMotion.normal,
      // 底照 --composer-bg（主題包可以是漸層、圖檔或半透明，見 ui/theme_surface.dart）。
      decoration: PartSurface(
        part,
        paint: ThemePaints.of(context).composer,
        color: c.composerBg,
        radius: radius,
        border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.composerBorder),
        shadows: [
          if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3),
          ...shadows.composerShadow,
        ],
        inset: shadows.composerInset,
        current: c.fg,
        scale: px,
      ).decoration(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (planned) _planTabs(c, now, editing),
          if (mobile && !plain && pills.isNotEmpty)
            ComposerAttachmentBar(
              pills: pills,
              thumbOf: (path) => _cfg.stagedUploads[path]?.bytes,
              onTap: (pill, rect) {
                if (pill.image && _cfg.stagedUploads.containsKey(pill.path)) {
                  _markupPill(pill);
                } else {
                  showComposerPillMenu(
                    context,
                    pill: pill,
                    anchor: rect,
                    onRemove: () => removePillFromController(widget.text, pill),
                  );
                }
              },
              onRemove: (pill) => removePillFromController(widget.text, pill),
            ),
          if (plain)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 4),
              child: Text(
                shell ? '终端不用写第一句话，在项目目录里直接打开。' : '$name 在项目目录里直接打开，打开后在终端里操作。',
                style: TapText.sans(12.5357, height: 18.8036, color: c.mutedFg),
              ),
            )
          else
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _focus.requestFocus,
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: mobile ? 33.43 : 72 * 13 / 14, maxHeight: maxHeight),
                child: Semantics(
                  label: '第一句话',
                  textField: true,
                  child: Focus(
                    canRequestFocus: false,
                    skipTraversal: true,
                    onKeyEvent: _enterKey,
                    child: Actions(
                      actions: {
                        CopySelectionTextIntent: CallbackAction<CopySelectionTextIntent>(
                          onInvoke: (intent) {
                            copyPillFieldSelection(field: _field, cut: intent.collapseSelection, canCut: !_sending);
                            return null;
                          },
                        ),
                        PasteTextIntent: PasteFilesAction(
                          canPaste: () => !_sending && !plain,
                          onPasteFiles: _pasteFiles,
                          isMounted: () => mounted,
                        ),
                      },
                      child: CupertinoTextField(
                        cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                        controller: _field,
                        focusNode: _focus,
                        // 滑鼠操作時一打開就能打字（網頁端的 autoFocus={!coarsePointer()}）；觸控不搶焦點、不叫出鍵盤。
                        autofocus: !UiScale.touchOf(context),
                        decoration: null,
                        padding: mobile
                            ? const EdgeInsets.fromLTRB(12, 9, 12, 2)
                            : EdgeInsets.fromLTRB(14 * px, 12 * px, 14 * px, 4 * px),
                        // 電腦版的輸入框比一行字高：字從上面排起（textarea 的樣子），不上下置中。
                        textAlignVertical: mobile ? null : TextAlignVertical.top,
                        style: style,
                        // 不寫 CLI 的名稱：Safari 把提示裡帶「Code」的欄位當成驗證碼欄位（見會話輸入卡的提示）。
                        placeholder: placeholder,
                        placeholderStyle: style.copyWith(color: c.mutedFg),
                        cursorColor: c.brand,
                        minLines: 1,
                        maxLines: null,
                        keyboardType: TextInputType.multiline,
                        textInputAction: _sendKey ? TextInputAction.send : TextInputAction.newline,
                        // 按了「发送」不收起鍵盤（預設會讓輸入框失去焦點）。
                        onEditingComplete: _sendKey ? () {} : null,
                        onSubmitted: _sendKey
                            ? (_) {
                                final list = _commandSuggestions;
                                if (list.isEmpty) {
                                  unawaited(_send());
                                } else {
                                  _pickCommand(list[_commandSelected.clamp(0, list.length - 1)]);
                                }
                              }
                            : null,
                        inputFormatters: [
                          PillBackspaceGuard(_codes),
                          PillTextFormatter(_codes),
                          DraftLimitFormatter(_codes, 50000, onOverflow: _onDraftOverflow),
                        ],
                        contextMenuBuilder: (context, state) => buildPillFieldContextMenu(
                          context,
                          state,
                          field: _field,
                          canEdit: !_sending,
                          acceptPasteFiles: !plain && !_sending,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          // 插件的位置：寫了字時輸入框下方（例如繁體轉換的同步預覽；網頁端的 `text.trim() && <ComposerSlot name="preview">`）。
          if (!plain && text.isNotEmpty)
            for (final addon in _addons) ?addon.preview(context),
          if (mobile && planned)
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  pickRow,
                  const SizedBox(height: 4),
                  SplitRow(start: const SizedBox.shrink(), end: sendRow),
                ],
              ),
            )
          else if (mobile)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 5, 6),
              // 手機單行底行：盾牌 32px 框與模型左內距已自帶視覺間距，優先讓左側（項目、CLI、32px 盾牌）完整顯示，
              // 同時為右側保留最小寬度（112px）以保住模型入口、思考強度與發送鍵。
              child: _DraftFooterRow(start: pickRow, end: sendRow, gap: 0, minEndWidth: 112),
            )
          else
            Padding(
              padding: EdgeInsets.fromLTRB(8 * px, 2 * px, 8 * px, 8 * px),
              // 右邊照自己的寬（太窄時最多一半），左邊的選項拿剩下的（`.draft-picks` 的 flex: 1）。
              child: LayoutBuilder(
                builder: (context, row) => Row(
                  children: [
                    Expanded(child: pickRow),
                    SizedBox(width: 6 * px),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: math.max(0.0, (row.maxWidth - 6 * px) / 2)),
                      child: sendRow,
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
    // 插件的提示浮在輸入卡右上方（另一層，跟著輸入卡的位置）。
    return KeyboardBarScope(
      active: focused && !plain && !_sending,
      actions: _keyboardBarActions(
        hasSlash: _commands.isNotEmpty,
        enterSends: ViewPrefs.of(context).enterSends,
        canSend: canSend,
        placeholder: placeholder,
        sendLabel: sendLabel,
      ),
      child: LayoutBuilder(
        builder: (context, box) => OverlayPortal(
          controller: _notes,
          overlayChildBuilder: (context) => _noteLayer(context, box.maxWidth, plain),
          child: FloatPortal(
            controller: _commandMenu,
            onPop: () {
              if (_commandMenu.isShowing) _commandMenu.hide();
              setState(() => _dismissedCommand = widget.text.text);
            },
            overlayChildBuilder: (context) => _commandLayer(context, box.maxWidth),
            child: CompositedTransformTarget(
              link: _noteLink,
              // 聚焦時主題的光圈（--composer-ring）沿著邊框淡入。
              child: ThemePart(
                part: 'composer',
                states: {if (focused) 'focused'},
                effects: false,
                builder: (context, part) => ComposerRing(
                  focused: focused,
                  borderRadius: part.hasRadius ? part.radiusOver(radius, scale: px) : radius,
                  child: card(part),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _commandLayer(BuildContext context, double width) {
    final colors = TapTheme.colorsOf(context);
    final shadows = TapTheme.of(context).shadows;
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final media = MediaQuery.of(context);
    // 扣除頂部安全區、頂欄與軟體鍵盤高度，避免斜線指令浮層頂出螢幕上緣。
    final avail = math.max(96.0, media.size.height - media.padding.top - media.viewInsets.bottom - 160 * px);
    final maxHeight = math.min(16 * 13.0, math.min(media.size.height * 0.4, avail));
    return CompositedTransformFollower(
      link: _noteLink,
      targetAnchor: Alignment.topLeft,
      followerAnchor: Alignment.bottomLeft,
      offset: Offset(px, -5 * px),
      child: Align(
        alignment: Alignment.bottomLeft,
        child: TextFieldTapRegion(
          child: Container(
            width: math.max(0.0, width - 2 * px),
            constraints: BoxConstraints(maxHeight: maxHeight),
            padding: EdgeInsets.all(4 * px),
            decoration: BoxDecoration(
              color: colors.bg,
              border: Border.all(color: colors.border, width: px),
              borderRadius: BorderRadius.circular(TapSizes.radiusLg * px),
              boxShadow: shadows.shadowOverlay,
            ).withInset(shadows.overlayInset),
            child: SingleChildScrollView(
              child: SlashSuggestionRows(
                commands: _commandSuggestions,
                picked: _commandSelected,
                px: px,
                onPick: _pickCommand,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 插件的提示（`.zhtw-note-anchor`，跟會話的輸入卡一樣）：絕對定位在輸入卡的框裡面，右緣往內 8、底邊在上緣往上 8
  /// （框 1：對外框是 9、7），最寬到輸入卡寬減 16。
  Widget _noteLayer(BuildContext context, double width, bool plain) {
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final notes = plain ? const <Widget>[] : [for (final addon in _addons) ?addon.note(context)];
    if (notes.isEmpty) return const SizedBox.shrink();
    return CompositedTransformFollower(
      link: _noteLink,
      targetAnchor: Alignment.topRight,
      followerAnchor: Alignment.bottomRight,
      offset: Offset(-9 * px, -7 * px),
      child: Align(
        alignment: Alignment.bottomRight,
        child: TextFieldTapRegion(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: math.max(0.0, width - 2 * px - 16 * px)),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: notes),
          ),
        ),
      ),
    );
  }

  /// 輸入卡上方一排方案標籤（`.draft-plan-tabs`）：方案 A、B、C 與統籌，點一個就在下方那一排設定它；B、C 與統籌可以
  /// 移除，沒有統籌時可以加上。放不下時這一排左右捲動。
  Widget _planTabs(TapColors c, _Now now, int editing) {
    final setup = _setup;
    final agent = now.agent;
    final choices = now.choices;
    final menus = now.menus;
    // 手機上一排放不下：沒選中的方案只留字母與 CLI 圖示（完整的設定寫在無障礙名稱，選中的那一顆照常寫）。
    final narrow = MediaQuery.sizeOf(context).width <= 520;
    _PlanTab tab(int index) {
      final which = setup.planAgent(index, agent, choices) ?? '';
      final options = setup.planStart(index, agent, choices);
      final profile = setup.planProfile(index, agent, choices, now.book);
      final lead = index == planLead;
      final selected = editing == index;
      return _PlanTab(
        letter: lead ? '统筹' : planLetters[index],
        agent: which,
        label: narrow && !selected ? null : menus.planLabel(which, options, profile),
        name: '${lead ? '统筹' : '方案 ${planLetters[index]}'}：${menus.setupText(which, options, profile)}',
        selected: selected,
        disabled: _sending,
        onTap: () => setState(() => setup.selected = index),
        removeLabel: index == 0 ? null : (lead ? '移除统筹' : '移除方案 ${planLetters[index]}'),
        onRemove: () => setState(lead ? setup.removeLead : () => setup.removePlan(index)),
      );
    }

    final px = cssPx(context);
    return Container(
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: c.border, width: px),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.fromLTRB(8, 8, 8, 6) * px,
        child: Row(
          spacing: 6 * px,
          children: [
            for (var index = 0; index < setup.plans; index++) tab(index),
            if (setup.plans < planLetters.length)
              _PlanAdd(label: '添加方案', disabled: _sending, onTap: () => _addPlan(now)),
            if (setup.lead)
              tab(planLead)
            else
              _PlanAdd(label: '统筹', text: '统筹', disabled: _sending, onTap: () => setState(setup.addLead)),
          ],
        ),
      ),
    );
  }

  /// 「更多选项」展開的一塊（`.draft-more`）：低頻啟動選項（配置、審批模式、思考強度、+ 方案、插件動作）以及
  /// 继续最近的对话、在新的 worktree 里、启动参数。
  Widget _morePanel(TapColors c, _Now now) {
    final agent = now.agent;
    final project = now.project;
    final bases = now.bases;
    final name = agent == null ? 'CLI' : _nameOf(agent, now.space);
    final worktreeOn = now.worktreeOn;
    final setup = _setup;
    final choices = now.choices;
    final menus = now.menus;
    final planned = now.planned;
    final editing = setup.editing(planned);
    final editAgent = setup.planAgent(editing, agent, choices) ?? '';
    final editProfile = setup.planProfile(editing, agent, choices, now.book);
    void rememberCliPrefs() {
      if (editing == 0 && editAgent.isNotEmpty) {
        _cfg.cliPrefs[editAgent] = (profile: setup.profile, mode: setup.start.mode, effort: setup.start.effort);
      }
    }

    final profiles = editAgent.isEmpty ? null : menus.profileMenu(editAgent, editProfile);
    final canPlan = !now.plain && agent != null && tracksState(agent) && now.planRepo;
    final secondaryChips = <Widget>[
      if (profiles != null)
        OptionMenu(
          label: '配置',
          icon: TapIcon.layers,
          text: profiles.current?.name ?? '默认',
          look: ChipLook.inline,
          value: profiles.current?.id,
          options: profiles.options,
          disabled: _sending,
          onSelect: (id) => setState(() {
            setup.pickPlanProfile(editing, id, agent, choices);
            rememberCliPrefs();
          }),
        ),
      if (canPlan && !planned)
        _PlanStart(ready: now.planReady, onTap: now.planReady && !_sending ? () => _addPlan(now) : null),
      if (!now.plain)
        for (final addon in _addons) ?addon.action(context),
    ];
    final k = cssPx(context);
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: MediaQuery.maybeDisableAnimationsOf(context) ?? false ? Duration.zero : TapMotion.fast,
      curve: tapEase,
      builder: (context, value, child) => Opacity(opacity: value, child: child),
      child: Container(
        padding: EdgeInsets.fromLTRB(14 * k, 10 * k, 14 * k, 12 * k),
        decoration: BoxDecoration(
          color: c.surface,
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6 * k,
          children: [
            if (secondaryChips.isNotEmpty) ...[
              Wrap(
                spacing: 8 * k,
                runSpacing: 6 * k,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: secondaryChips,
              ),
              Container(
                height: k,
                margin: EdgeInsets.symmetric(vertical: 2 * k),
                color: c.border,
              ),
            ],
            if (!now.remoteExecution && agent != null && resumes(agent))
              SwitchRow(
                title: '继续最近的对话',
                note: worktreeOn ? '新的 worktree 里还没有对话可以接着' : '由 $name 恢复这个项目最近一次对话，第一句话可以不写',
                value: now.resumeOn,
                dim: worktreeOn,
                onChanged: worktreeOn ? null : (on) => setState(() => _continueLast = on),
              ),
            if (!now.remoteExecution && project != null && bases != null && bases.repo)
              WorktreeFields(
                key: ValueKey(project.id),
                bases: bases,
                on: worktreeOn,
                name: _worktreeName,
                base: _worktreeBase,
                plans: now.planned ? _setup.plans : 1,
                onSetup: now.space?.capabilities['worktreeSetup'] == true
                    ? () => unawaited(_openWorktreeSetup(now.space!, project))
                    : null,
                setupSummary: now.space == null
                    ? null
                    : worktreeSetupSummary(_worktreeSetups[_keyOf(now.space!, 'wtsetup:${project.id}')]?.config),
                onToggle: (on) => setState(() {
                  _worktreeOn = on;
                  if (on && _worktreeName.text.isEmpty) _worktreeName.text = widget.suggestName();
                }),
                onBase: (base) => setState(() => _worktreeBase = base),
                onSubmit: () => unawaited(_send()),
              ),
            LabeledField(
              label: '启动参数（原生 CLI 参数，一行一个）',
              controller: _extra,
              mono: true,
              lines: 2,
              placeholder: '可留空',
              // `.draft-more .draft-extra textarea` 另外有 margin-top: 6，加上標籤的 gap 6。
              gap: 12,
            ),
            if (now.worktreeProblem case final problem?) _Error(problem),
          ],
        ),
      ),
    );
  }
}

/// 新會話頁標題列下面到底部的那一塊（網頁端的 `.draft`，掛勾 draft）：主題的底（Stripe 风格的格線與淡光、视差滚动的星空）
/// 照這一塊的大小鋪在內容底下，不跟著內容捲動（網頁端捲動的是 .draft 自己，背景是 background-attachment: scroll）。官方的
/// 「默认」與主題沒寫到時什麼都不畫。
class DraftSurface extends StatelessWidget {
  const DraftSurface({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => ThemePart(
    part: 'draft',
    builder: (context, style) => DecoratedBox(
      decoration: style.isEmpty
          ? const BoxDecoration()
          : PartSurface(
              style,
              color: const Color(0x00000000),
              scale: UiScale.touchOf(context) ? 1.0 : desktopPx,
            ).decoration(context),
      child: child,
    ),
  );
}

/// 手機版的 `.draft`：標題區（`.draft-hero`，flex: 1、min-height: 0）撐滿下面那一塊（輸入卡、選項、更多选项）上面剩下的
/// 高度；內容比畫面高（「更多选项」展開、鍵盤打開）時標題區縮成 0，整頁捲動（`.draft` 的 overflow-y: auto）。
class _HeroFill extends MultiChildRenderObjectWidget {
  _HeroFill({required this.minHeight, required Widget hero, required Widget main}) : super(children: [hero, main]);

  /// 至少多高（看得到的高度）。
  final double minHeight;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderHeroFill(minHeight);

  @override
  void updateRenderObject(BuildContext context, _RenderHeroFill renderObject) => renderObject.minHeight = minHeight;
}

class _FillParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderHeroFill extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _FillParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _FillParentData> {
  _RenderHeroFill(this._minHeight);

  double _minHeight;
  set minHeight(double value) {
    if (value == _minHeight) return;
    _minHeight = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _FillParentData) child.parentData = _FillParentData();
  }

  @override
  void performLayout() {
    final width = constraints.maxWidth;
    final hero = firstChild!;
    final main = childAfter(hero)!;
    main.layout(BoxConstraints.tightFor(width: width), parentUsesSize: true);
    final room = math.max(0.0, _minHeight - main.size.height);
    hero.layout(BoxConstraints.tight(Size(width, room)));
    (hero.parentData! as _FillParentData).offset = Offset.zero;
    (main.parentData! as _FillParentData).offset = Offset(0, room);
    size = constraints.constrain(Size(width, room + main.size.height));
  }

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}

/// 手機單行新會話底行：優先把空間分給左側（項目、CLI、32px 盾牌），同時為右側保留最小寬度以保住發送鍵與思考強度。
class _DraftFooterRow extends MultiChildRenderObjectWidget {
  _DraftFooterRow({required Widget start, required Widget end, required this.gap, required this.minEndWidth})
    : super(children: [start, end]);

  final double gap;
  final double minEndWidth;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderDraftFooterRow(gap, minEndWidth);

  @override
  void updateRenderObject(BuildContext context, _RenderDraftFooterRow renderObject) => renderObject
    ..gap = gap
    ..minEndWidth = minEndWidth;
}

class _DraftFooterParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderDraftFooterRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _DraftFooterParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _DraftFooterParentData> {
  _RenderDraftFooterRow(this._gap, this._minEndWidth);

  double _gap;
  set gap(double value) {
    if (value == _gap) return;
    _gap = value;
    markNeedsLayout();
  }

  double _minEndWidth;
  set minEndWidth(double value) {
    if (value == _minEndWidth) return;
    _minEndWidth = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _DraftFooterParentData) child.parentData = _DraftFooterParentData();
  }

  (double, double) _widths(double max) {
    final start = firstChild!;
    final end = childAfter(start)!;
    final a = start.getMaxIntrinsicWidth(double.infinity);
    final b = end.getMaxIntrinsicWidth(double.infinity);
    final room = math.max(0.0, max - _gap);
    if (a + b <= room) return (a, b);
    final endFloor = math.min(b, math.min(room, math.max(end.getMinIntrinsicWidth(double.infinity), _minEndWidth)));
    final startW = math.min(a, math.max(0.0, room - endFloor));
    return (startW, math.max(0.0, room - startW));
  }

  @override
  double computeMinIntrinsicWidth(double height) => 0;

  @override
  double computeMaxIntrinsicWidth(double height) {
    final start = firstChild;
    if (start == null) return 0;
    final end = childAfter(start);
    return start.getMaxIntrinsicWidth(height) + (end == null ? 0 : _gap + end.getMaxIntrinsicWidth(height));
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    final start = firstChild;
    if (start == null) return 0;
    final end = childAfter(start);
    return math.max(start.getMinIntrinsicHeight(double.infinity), end?.getMinIntrinsicHeight(double.infinity) ?? 0);
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    final start = firstChild;
    if (start == null) return 0;
    final end = childAfter(start);
    return math.max(start.getMaxIntrinsicHeight(double.infinity), end?.getMaxIntrinsicHeight(double.infinity) ?? 0);
  }

  @override
  void performLayout() {
    final start = firstChild!;
    final end = childAfter(start)!;
    final width = constraints.maxWidth;
    final (startW, endW) = _widths(width);
    start.layout(BoxConstraints(maxWidth: startW), parentUsesSize: true);
    end.layout(BoxConstraints(maxWidth: endW), parentUsesSize: true);
    final height = math.max(start.size.height, end.size.height);
    (start.parentData! as _DraftFooterParentData).offset = Offset(0, (height - start.size.height) / 2);
    (end.parentData! as _DraftFooterParentData).offset = Offset(
      math.max(0.0, width - end.size.width),
      (height - end.size.height) / 2,
    );
    size = constraints.constrain(Size(width, height));
  }

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}

/// 一排選項（`.draft-picks`，不換行）：放不下時照 CSS 的 flex-shrink，能縮的（膠囊，min-width: 0）照原本的寬度按比例縮，
/// 不能縮的（「方案 B」、「＋ 方案」）照原本的寬度；上下置中。
class _ShrinkRow extends MultiChildRenderObjectWidget {
  const _ShrinkRow({required this.gap, required this.shrinks, this.minWidths = const [], required super.children});

  final double gap;

  /// 每一個能不能縮。
  final List<bool> shrinks;

  /// 每一個優先保留的最小寬度（防 CLI 與長項目名同時被雙截斷）。
  final List<double> minWidths;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderShrinkRow(gap, shrinks, minWidths);

  @override
  void updateRenderObject(BuildContext context, _RenderShrinkRow renderObject) => renderObject
    ..gap = gap
    ..shrinks = shrinks
    ..minWidths = minWidths;
}

class _ShrinkParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderShrinkRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _ShrinkParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _ShrinkParentData> {
  _RenderShrinkRow(this._gap, this._shrinks, this._minWidths);

  double _gap;
  set gap(double value) {
    if (value == _gap) return;
    _gap = value;
    markNeedsLayout();
  }

  List<bool> _shrinks;
  set shrinks(List<bool> value) {
    if (listEquals(value, _shrinks)) return;
    _shrinks = value;
    markNeedsLayout();
  }

  List<double> _minWidths;
  set minWidths(List<double> value) {
    if (listEquals(value, _minWidths)) return;
    _minWidths = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _ShrinkParentData) child.parentData = _ShrinkParentData();
  }

  bool _shrinkAt(int index) => index < _shrinks.length && _shrinks[index];
  double _minAt(int index) => index < _minWidths.length ? _minWidths[index] : 0.0;

  /// 每一個分到多寬：先從高於最小寬的餘量（slack）按比例縮減，保護 CLI 等短膠囊不被長項目名擠爆。
  List<double> _widths(double max) {
    final children = getChildrenAsList();
    final widths = [for (final child in children) child.getMaxIntrinsicWidth(double.infinity)];
    final room = max - _gap * math.max(0, children.length - 1);
    final total = widths.fold(0.0, (sum, width) => sum + width);
    if (total <= room) return widths;
    final mins = [for (var i = 0; i < widths.length; i++) _shrinkAt(i) ? math.min(widths[i], _minAt(i)) : widths[i]];
    final slacks = [for (var i = 0; i < widths.length; i++) _shrinkAt(i) ? math.max(0.0, widths[i] - mins[i]) : 0.0];
    final totalSlack = slacks.fold(0.0, (sum, s) => sum + s);
    final over = total - room;
    if (totalSlack >= over && totalSlack > 0) {
      return [
        for (var i = 0; i < widths.length; i++) _shrinkAt(i) ? widths[i] - over * slacks[i] / totalSlack : widths[i],
      ];
    }
    final remaining = over - totalSlack;
    var shrinkableMins = 0.0;
    for (var i = 0; i < mins.length; i++) {
      if (_shrinkAt(i)) shrinkableMins += mins[i];
    }
    if (shrinkableMins <= 0) return mins;
    return [
      for (var i = 0; i < mins.length; i++)
        _shrinkAt(i) ? math.max(0.0, mins[i] - remaining * mins[i] / shrinkableMins) : mins[i],
    ];
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    final children = getChildrenAsList();
    var width = _gap * math.max(0, children.length - 1);
    for (var index = 0; index < children.length; index++) {
      if (!_shrinkAt(index)) width += children[index].getMaxIntrinsicWidth(height);
    }
    return width;
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final children = getChildrenAsList();
    return children.fold(
      _gap * math.max(0, children.length - 1),
      (sum, child) => sum + child.getMaxIntrinsicWidth(height),
    );
  }

  @override
  double computeMinIntrinsicHeight(double width) =>
      getChildrenAsList().fold(0.0, (most, child) => math.max(most, child.getMinIntrinsicHeight(double.infinity)));

  @override
  double computeMaxIntrinsicHeight(double width) =>
      getChildrenAsList().fold(0.0, (most, child) => math.max(most, child.getMaxIntrinsicHeight(double.infinity)));

  @override
  void performLayout() {
    final children = getChildrenAsList();
    final widths = _widths(constraints.maxWidth);
    var height = 0.0;
    for (var index = 0; index < children.length; index++) {
      children[index].layout(BoxConstraints(maxWidth: widths[index]), parentUsesSize: true);
      height = math.max(height, children[index].size.height);
    }
    var x = 0.0;
    for (final child in children) {
      (child.parentData! as _ShrinkParentData).offset = Offset(x, (height - child.size.height) / 2);
      x += child.size.width + _gap;
    }
    size = constraints.constrain(Size(constraints.maxWidth, height));
  }

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}

/// 換 CLI 時圖示輕輕縮放進來（`.draft-mark` 的 draft-mark-in：180ms，從 0.82 倍、透明開始）。減少動態效果時不播。
class _MarkIn extends StatefulWidget {
  const _MarkIn({super.key, required this.child});

  final Widget child;

  @override
  State<_MarkIn> createState() => _MarkInState();
}

class _MarkInState extends State<_MarkIn> with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(vsync: this, duration: TapMotion.normal);
  late final _curve = CurvedAnimation(parent: _controller, curve: tapEase);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_controller.isAnimating || _controller.value == 1) return;
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _controller.value = 1;
    } else {
      _controller.forward();
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _curve,
    child: ScaleTransition(scale: Tween(begin: 0.82, end: 1.0).animate(_curve), child: widget.child),
  );
}

/// 頂部列（`header.topbar`）：選單鈕（三條線，角標與「可以更新」的小點跟會話的頂欄一樣，見 session/topbar.dart 的
/// MenuButton）與「新会话」。
class _Header extends StatelessWidget {
  const _Header({required this.waiting, required this.onMenu, this.onMenuLongPress, this.updates});

  final int waiting;

  /// 打開會話欄（手機）；電腦版是 null。
  final VoidCallback? onMenu;
  final VoidCallback? onMenuLongPress;

  /// 本機的更新摘要（手機上選單鈕的小點）。
  final UpdateFeed? updates;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 主題的掛勾樣式：頂部列（`[data-part="topbar"]`）的底與框、「新会话」（`[data-part="topbar-title"]`）的字。
    return ThemePart(
      part: 'topbar',
      effects: false,
      builder: (context, part) {
        final border = Border(bottom: BorderSide(color: c.border));
        final title = PartScope.resolve(context, [const PartNode('topbar-title')]);
        final leftInset = MainTopBarInset.of(context);
        final leftPad = leftInset > 0 ? math.max(2.0, leftInset) : 2.0;
        return TopbarPullOpenDetector(
          enabled: onMenu != null,
          child: Container(
            height: 44,
            decoration: part.isEmpty
                ? BoxDecoration(border: border)
                : PartSurface(
                    part,
                    color: const Color(0x00000000),
                    border: border,
                    current: c.fg,
                    scale: UiScale.touchOf(context) ? 1.0 : desktopPx,
                  ).decoration(context),
            child: WindowDragStack(
              child: Padding(
                padding: EdgeInsets.fromLTRB(leftPad, 0, 2, 0),
                child: Row(
                  children: [
                    if (onMenu case final onMenu?)
                      MenuButton(
                        icon: TapIcon.menu,
                        size: 19,
                        waiting: waiting,
                        updates: updates,
                        onTap: onMenu,
                        onLongPress: onMenuLongPress,
                      ),
                    // 按鈕與標題隔 2（`.topbar` 的 column-gap），標題自己左邊再留 2（`.topbar-title` 的 padding）：網頁端量到 x=37.6。
                    const SizedBox(width: 2 + 2),
                    Expanded(
                      child: IgnorePointer(
                        ignoring: WindowChrome.isMacOS,
                        child: Text(
                          PartText.text(title, '新会话'),
                          style: PartText.style(
                            title,
                            TapText.sans(12.5357, height: 16.2964, weight: FontWeight.w600, color: c.fg),
                          ),
                        ),
                      ),
                    ),
                    if (onMenu != null) const MobileTabCountButton(),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 送出鍵（`.send-button`）：開始會話。
class _Send extends StatelessWidget {
  const _Send({required this.label, required this.busy, this.onTap});

  final String label;
  final bool busy;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = onTap != null;
    return FocusTap(
      onTap: onTap,
      radius: 999,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: label,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedOpacity(
            duration: TapMotion.fast,
            opacity: enabled || busy ? 1 : 0.35,
            // 主題的掛勾樣式（`[data-part="send-button"]`）：底、圓角、陰影、圖示的顏色、按下的縮放。
            child: ThemePart(
              part: 'send-button',
              disabled: !enabled,
              builder: (context, style) {
                // 手機版一個觸控高，電腦版 32（`.send-button`）。
                final side = UiScale.mobileOf(context) ? 31.6 : 32 * (UiScale.touchOf(context) ? 1.0 : desktopPx);
                final ink = style.textColor(inherited: c.brandFg) ?? c.brandFg;
                return Container(
                  width: side,
                  height: side,
                  decoration: PartSurface(
                    style,
                    color: c.brandFill,
                    shape: BoxShape.circle,
                    current: c.brandFg,
                    scale: UiScale.touchOf(context) ? 1.0 : desktopPx,
                    box: Size.square(side),
                  ).decoration(context),
                  alignment: Alignment.center,
                  child: busy
                      ? Spinner(size: 17, color: ink)
                      : TapIconView(TapIcon.arrowUp, size: 18, stroke: 2, color: ink),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// 多方案時下方那一排最前面：正在設定的是哪一個方案（`.draft-editing`：品牌色、粗一點）。
class _Editing extends StatelessWidget {
  const _Editing(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 0, 2, 0) * cssPx(context),
    child: Text(
      text,
      maxLines: 1,
      softWrap: false,
      style: TapText.sans(
        12 * _u,
        height: 12 * _u * 1.5,
        weight: FontWeight.w600,
        color: TapTheme.colorsOf(context).brand,
      ),
    ),
  );
}

/// 觸控時至少 36 高（`@media (pointer: coarse)`），滑鼠是 28（`calc(28 * var(--u))`）。
double _tabHeight(BuildContext context) => UiScale.touchOf(context) ? 36 : 28 * _u;

/// 輸入卡下面那一排文字按鈕（「更多选项」「历史对话」）的高（`--hit`）：觸控照以前量的 31.6（34u），滑鼠 32 個 CSS 像素。
double _actionHeight(BuildContext context) => UiScale.touchOf(context) ? 31.6 : hitOf(context);

/// 單一會話時下方那一排最後的「＋ 方案」（`.draft-plan-start-button`）：跟其他選項同一種行內按鈕；倉庫還沒有提交時
/// 停用（淡到 0.5），說明在提示。
class _PlanStart extends StatefulWidget {
  const _PlanStart({required this.ready, required this.onTap});

  /// 倉庫有提交（加得了方案）。
  final bool ready;
  final VoidCallback? onTap;

  @override
  State<_PlanStart> createState() => _PlanStartState();
}

class _PlanStartState extends State<_PlanStart> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = widget.onTap != null;
    final hover = _hover && enabled && !UiScale.touchOf(context);
    final px = cssPx(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * px,
      unit: px,
      child: Semantics(
        button: true,
        container: true,
        enabled: enabled,
        label: '添加方案',
        hint: widget.ready ? '添加方案：同一句话交给多个方案分别完成，各用独立的 worktree，完成后比较' : '仓库尚无提交，提交一次后才能添加方案',
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Opacity(
              opacity: enabled ? 1 : 0.5,
              child: Container(
                height: _tabHeight(context),
                padding: EdgeInsets.symmetric(horizontal: 8 * px),
                decoration: BoxDecoration(
                  color: hover ? c.muted : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4 * px,
                  children: [
                    TapIconView(TapIcon.plus, size: 14 * px, color: hover ? c.fg : c.fg2),
                    Text(
                      '方案',
                      maxLines: 1,
                      softWrap: false,
                      style: TapText.sans(12.5 * _u, height: 12.5 * _u * 1.5, color: hover ? c.fg : c.fg2),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一個方案標籤（`.draft-plan-tab`）：字母、CLI 圖示、模型（沒選模型寫 CLI 名稱）；選中的那一顆品牌色邊框與淡底，下方
/// 那一排就是它的設定。B、C 與統籌右邊一個小 ×。
class _PlanTab extends StatefulWidget {
  const _PlanTab({
    required this.letter,
    required this.agent,
    required this.label,
    required this.name,
    required this.selected,
    required this.disabled,
    required this.onTap,
    required this.removeLabel,
    required this.onRemove,
  });

  /// 「A」或「统筹」。
  final String letter;
  final String agent;

  /// 模型或 CLI 名稱；null 是不寫（手機上沒選中的）。
  final String? label;

  /// 無障礙的名稱：完整的設定（「方案 A：Claude Code · Opus」）。
  final String name;
  final bool selected;
  final bool disabled;
  final VoidCallback onTap;

  /// 移除鍵的名稱；null 是沒有移除鍵（方案 A）。
  final String? removeLabel;
  final VoidCallback onRemove;

  @override
  State<_PlanTab> createState() => _PlanTabState();
}

class _PlanTabState extends State<_PlanTab> {
  var _hover = false;
  var _removeHover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = cssPx(context);
    final height = _tabHeight(context);
    final selected = widget.selected;
    final remove = widget.removeLabel;
    final font = TapText.sans(12.5 * _u, height: 12.5 * _u * 1.5, color: selected ? c.fg : c.fg2);
    final border = selected ? mix(c.brand, 0.55, c.border) : (_hover && !touch ? c.borderStrong : c.border);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: TapMotion.fast,
        decoration: BoxDecoration(
          color: selected ? mix(c.brand, 0.08, c.bg) : c.bg,
          border: Border.all(color: border, width: px),
          borderRadius: BorderRadius.circular(TapSizes.radiusPill),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 鍵盤：方案標籤與移除鍵各是一顆按鈕（`.draft-plan-tab > button`），都停；外框是圓的（--radius-pill）。
            FocusTap(
              onTap: widget.onTap,
              radius: TapSizes.radiusPill,
              unit: px,
              child: Semantics(
                button: true,
                container: true,
                selected: selected,
                label: widget.name,
                excludeSemantics: true,
                onTap: widget.onTap,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onTap,
                  child: Container(
                    height: height,
                    // 有移除鍵時右邊少 6（移除鍵的 margin-left: -6，疊在這一顆上）。
                    padding: EdgeInsets.fromLTRB(10, 0, remove == null ? 10 : 4, 0) * px,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 5 * px,
                      children: [
                        Text(
                          widget.letter,
                          style: font.copyWith(color: c.fg, fontWeight: tapWeight(FontWeight.w600)),
                        ),
                        AgentIcon(widget.agent, size: 13 * px),
                        if (widget.label case final label?) Text(label, maxLines: 1, softWrap: false, style: font),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (remove != null)
              FocusTap(
                onTap: widget.disabled ? null : widget.onRemove,
                radius: TapSizes.radiusPill,
                unit: px,
                child: Semantics(
                  button: true,
                  container: true,
                  enabled: !widget.disabled,
                  label: remove,
                  excludeSemantics: true,
                  onTap: widget.disabled ? null : widget.onRemove,
                  child: MouseRegion(
                    onEnter: (_) => setState(() => _removeHover = true),
                    onExit: (_) => setState(() => _removeHover = false),
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: widget.disabled ? null : widget.onRemove,
                      child: Container(
                        height: height,
                        padding: const EdgeInsets.fromLTRB(4, 0, 8, 0) * px,
                        alignment: Alignment.center,
                        child: TapIconView(
                          TapIcon.x,
                          size: 12 * px,
                          stroke: 2,
                          color: _removeHover && !widget.disabled && !touch ? c.fg : c.mutedFg,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 「＋」（添加方案）與「＋ 统筹」（`.draft-plan-add`）：虛線框的圓角按鈕。
class _PlanAdd extends StatefulWidget {
  const _PlanAdd({required this.label, required this.disabled, required this.onTap, this.text});

  /// 無障礙的名稱。
  final String label;

  /// 加號後面的字（「统筹」）；只有加號時是 null。
  final String? text;
  final bool disabled;
  final VoidCallback onTap;

  @override
  State<_PlanAdd> createState() => _PlanAddState();
}

class _PlanAddState extends State<_PlanAdd> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final hover = _hover && !widget.disabled && !UiScale.touchOf(context);
    final color = hover ? c.fg : c.mutedFg;
    final px = cssPx(context);
    // 外框跟著膠囊的圓角（`.draft-plan-add`：--radius-pill）。
    return FocusTap(
      onTap: widget.disabled ? null : widget.onTap,
      radius: TapSizes.radiusPill,
      unit: px,
      child: Semantics(
        button: true,
        container: true,
        enabled: !widget.disabled,
        label: widget.label,
        hint: widget.text == null ? null : '各方案完成后，由统筹会话比较改动并合并出最终版本',
        excludeSemantics: true,
        onTap: widget.disabled ? null : widget.onTap,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.disabled ? null : widget.onTap,
            child: CustomPaint(
              painter: _DashedPill(hover ? mix(c.brand, 0.45, c.border) : c.border, px),
              child: Container(
                constraints: BoxConstraints(minWidth: 28 * _u, minHeight: _tabHeight(context)),
                // 左右 8，加上 1px 的虛線框（畫在裡面）。
                padding: EdgeInsets.symmetric(horizontal: 9 * px),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  spacing: 4 * px,
                  children: [
                    TapIconView(TapIcon.plus, size: 13 * px, stroke: 2, color: color),
                    if (widget.text case final text?)
                      Text(
                        text,
                        style: TapText.sans(12.5 * _u, height: 12.5 * _u * 1.5, color: color),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 1px 的虛線圓角框（`border: 1px dashed`，跟 Chromium 一樣畫 3、空 3）；`px` 是一個 CSS 像素（電腦上 desktopPx）。
class _DashedPill extends CustomPainter {
  const _DashedPill(this.color, this.px);

  final Color color;
  final double px;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(0.5 * px);
    final outline = Path()..addRRect(RRect.fromRectAndRadius(rect, Radius.circular(rect.height / 2)));
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = px;
    for (final metric in outline.computeMetrics()) {
      for (var at = 0.0; at < metric.length; at += 6 * px) {
        canvas.drawPath(metric.extractPath(at, math.min(at + 3 * px, metric.length)), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedPill old) => old.color != color || old.px != px;
}

/// 「更多选项」（`.draft-more-toggle`）：收起時旁邊用品牌色寫出選了什麼（最多 18 個字寬，放不下的截掉），右邊的小箭頭
/// 展開時轉上去。
class _MoreToggle extends StatelessWidget {
  const _MoreToggle({required this.open, required this.chosen, required this.onTap});

  final bool open;

  /// 選了什麼（展開時、沒選時是空的）。
  final String chosen;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    const size = 13 * _u;
    return Semantics(
      button: true,
      expanded: open,
      label: '更多选项',
      value: chosen.isEmpty ? null : chosen,
      excludeSemantics: true,
      child: _DraftActionFrame(
        onTap: onTap,
        builder: (color) {
          final style = TapText.sans(size, height: size * 1.5, weight: FontWeight.w500, color: color);
          return Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6 * px,
            children: [
              TapIconView(TapIcon.settings2, size: 14 * px, color: color),
              Text('更多选项', style: style),
              // 選了什麼照舊是品牌色（`.draft-more-toggle em`），按著也一樣。
              if (chosen.isNotEmpty)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 18 * size),
                  child: Text(
                    chosen,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: style.copyWith(color: c.brand),
                  ),
                ),
              AnimatedRotation(
                turns: open ? 0.5 : 0,
                duration: TapMotion.fast,
                curve: tapEase,
                child: TapIconView(TapIcon.chevronDown, size: 13 * px, stroke: 2, color: color),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 輸入卡下面的文字按鈕（`.draft-actions .text-button`）：說明灰，圖示 14。
class _DraftAction extends StatelessWidget {
  const _DraftAction({required this.icon, required this.label, required this.onTap});

  final TapIcon icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final px = cssPx(context);
    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: _DraftActionFrame(
        onTap: onTap,
        builder: (color) => Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6 * px,
          children: [
            TapIconView(icon, size: 14 * px, color: color),
            Text(
              label,
              style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: color),
            ),
          ],
        ),
      ),
    );
  }
}

/// 輸入卡下面那一排文字按鈕的外框（「更多选项」「历史对话」）：高 `--hit`、左右 8、圓角 7。按著（觸控也算）與滑鼠滑過時
/// 是品牌色薄染的底（共用的 `.text-button:active`），字與圖示從說明灰換成 --fg（`.draft-actions .text-button:active`）；
/// 以前按著完全沒有回饋。
class _DraftActionFrame extends StatefulWidget {
  const _DraftActionFrame({required this.onTap, required this.builder});

  final VoidCallback? onTap;

  /// 照字與圖示的顏色排出裡面那一排。
  final Widget Function(Color color) builder;

  @override
  State<_DraftActionFrame> createState() => _DraftActionFrameState();
}

class _DraftActionFrameState extends State<_DraftActionFrame> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    final enabled = widget.onTap != null;
    final lit = enabled && (_down || (_over && !UiScale.touchOf(context)));
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * 7 / 8 * px,
      unit: px,
      onPress: enabled ? (down) => setState(() => _down = down) : null,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _over = true),
        onExit: (_) => setState(() => _over = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: enabled ? () => setState(() => _down = false) : null,
          onTapUp: enabled ? (_) => setState(() => _down = false) : null,
          onTap: widget.onTap,
          child: Container(
            height: _actionHeight(context),
            padding: EdgeInsets.symmetric(horizontal: 8 * px),
            decoration: BoxDecoration(
              color: lit ? c.brandSoft : null,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * px),
            ),
            child: widget.builder(lit ? c.fg : c.mutedFg),
          ),
        ),
      ),
    );
  }
}

/// 「接着之前的对话」（`.draft-recent`）：這個項目在 CLI 裡最近的對話，一列一則，點了接著做；正在打開的那一列轉圈，
/// 這時別的列按不下。
class _Recents extends StatelessWidget {
  const _Recents({required this.items, required this.resuming, required this.disabled, required this.onResume});

  final List<HistoryItem> items;
  final String? resuming;
  final bool disabled;
  final ValueChanged<HistoryItem> onResume;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final now = clock.now().millisecondsSinceEpoch;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 4) * cssPx(context),
          child: Semantics(
            header: true,
            child: Text(
              '接着之前的对话',
              style: TapText.sans(12 * _u, height: 12 * _u * 1.5, weight: FontWeight.w500, color: c.mutedFg),
            ),
          ),
        ),
        for (final item in items)
          _RecentRow(
            item: item,
            time: relativeTime(item.updatedAt, now),
            busy: resuming == '${item.agent}:${item.agentSessionId}',
            enabled: !disabled,
            onTap: () => onResume(item),
          ),
      ],
    );
  }
}

/// 一則最近的對話：CLI 的圖示、標題（放不下的截掉）、多久以前（正在打開時換成轉圈）。
class _RecentRow extends StatefulWidget {
  const _RecentRow({
    required this.item,
    required this.time,
    required this.busy,
    required this.enabled,
    required this.onTap,
  });

  final HistoryItem item;
  final String time;
  final bool busy;
  final bool enabled;
  final VoidCallback onTap;

  @override
  State<_RecentRow> createState() => _RecentRowState();
}

class _RecentRowState extends State<_RecentRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final title = recentTitle(widget.item);
    final hover = _hover && widget.enabled && !UiScale.touchOf(context);
    final px = cssPx(context);
    return FocusTap(
      onTap: widget.enabled ? widget.onTap : null,
      radius: TapSizes.radiusSm * px,
      unit: px,
      child: Semantics(
        button: true,
        container: true,
        enabled: widget.enabled,
        label: title,
        value: widget.busy ? '正在打开' : widget.time,
        excludeSemantics: true,
        onTap: widget.enabled ? widget.onTap : null,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.enabled ? widget.onTap : null,
            child: Container(
              constraints: BoxConstraints(minHeight: rowOf(context)),
              padding: EdgeInsets.symmetric(horizontal: 10 * px),
              decoration: BoxDecoration(
                color: hover ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
              ),
              child: Row(
                spacing: 10 * px,
                children: [
                  AgentIcon(widget.item.agent, size: 15 * px),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(13.5 * _u, height: 13.5 * _u * 1.5, color: hover ? c.fg : c.fg2),
                    ),
                  ),
                  if (widget.busy)
                    Spinner(size: 14 * px, color: c.mutedFg)
                  else
                    Text(
                      widget.time,
                      style: TapText.sans(
                        12 * _u,
                        height: 12 * _u * 1.5,
                        color: c.mutedFg,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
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

/// 一行說明加一個文字按鈕（`.draft-note`）。
class _Note extends StatelessWidget {
  const _Note({required this.text, required this.action, required this.onAction});

  final String text;
  final String action;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 10, 6, 0),
      child: Row(
        children: [
          Text(text, style: TapText.sans(12.0714, color: c.mutedFg)),
          TapTextButton(label: action, onPressed: onAction),
        ],
      ),
    );
  }
}

/// 狀態提示（Worktree 環境準備等待中或後台繼續建立提示，非錯誤）。
class _StatusNote extends StatelessWidget {
  const _StatusNote(this.text, {this.busy = false});

  final String text;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 10, 6, 0),
      child: Semantics(
        liveRegion: true,
        child: Row(
          spacing: 8 * k,
          children: [
            if (busy) Spinner(size: 13 * k, color: c.brand),
            Expanded(
              child: Text(text, style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
            ),
          ],
        ),
      ),
    );
  }
}

/// 錯誤（`.draft-error`）。
class _Error extends StatelessWidget {
  const _Error(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 10, 6, 0),
      child: Semantics(
        liveRegion: true,
        child: Text(text, style: TapText.sans(12.0714, height: 18.1071, color: c.destructive)),
      ),
    );
  }
}

/// 支援關鍵字搜尋並依伺服器分組的項目選擇器（本機在前，中轉伺服器與共享副本接在後面）。
class _ProjectPicker extends StatelessWidget {
  const _ProjectPicker({
    required this.workspace,
    required this.selected,
    this.selectedReplica,
    this.sharedReplicas = const [],
    this.tight = false,
    required this.disabled,
    required this.onSelect,
    this.onSelectReplica,
    required this.onAddProject,
  });

  final Workspace workspace;
  final Project? selected;
  final PoolReplica? selectedReplica;
  final List<({PoolReplica replica, String effectiveState})> sharedReplicas;
  final bool tight;
  final bool disabled;
  final ValueChanged<String> onSelect;
  final ValueChanged<PoolReplica>? onSelectReplica;
  final VoidCallback onAddProject;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final label = selectedReplica?.name ?? selected?.name ?? '选择项目目录';
    return DropMenu(
      up: true,
      left: true,
      rootForm: true,
      maxWidth: 320,
      maxHeight: 360,
      anchor: (open, toggle) => OptionChip(
        text: label,
        label: '项目目录：$label',
        tight: tight,
        leading: TapIconView(
          selectedReplica != null ? TapIcon.folderTree : TapIcon.folder,
          size: 14 * k,
          color: c.mutedFg,
        ),
        open: open,
        expanded: open,
        onTap: disabled ? null : toggle,
      ),
      builder: (context, levels) => _ProjectPickerMenu(
        workspace: workspace,
        selectedId: selected?.id,
        selectedReplica: selectedReplica,
        sharedReplicas: sharedReplicas,
        levels: levels,
        onSelect: onSelect,
        onSelectReplica: onSelectReplica,
        onAddProject: onAddProject,
      ),
    );
  }
}

class _ProjectPickerMenu extends StatefulWidget {
  const _ProjectPickerMenu({
    required this.workspace,
    required this.selectedId,
    this.selectedReplica,
    this.sharedReplicas = const [],
    required this.levels,
    required this.onSelect,
    this.onSelectReplica,
    required this.onAddProject,
  });

  final Workspace workspace;
  final String? selectedId;
  final PoolReplica? selectedReplica;
  final List<({PoolReplica replica, String effectiveState})> sharedReplicas;
  final DropLevels levels;
  final ValueChanged<String> onSelect;
  final ValueChanged<PoolReplica>? onSelectReplica;
  final VoidCallback onAddProject;

  @override
  State<_ProjectPickerMenu> createState() => _ProjectPickerMenuState();
}

class _ProjectPickerMenuState extends State<_ProjectPickerMenu> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  var _query = '';

  @override
  void initState() {
    super.initState();
    _search.addListener(() {
      if (_query != _search.text) setState(() => _query = _search.text);
    });
  }

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final workspace = widget.workspace;
    final local = workspace.spaces.firstOrNull;
    final q = _query.trim().toLowerCase();

    String normPath(String p) {
      final t = p.trim();
      return t.length > 1 ? t.replaceFirst(RegExp(r'/+$'), '') : t;
    }

    // 已列在「来自其他执行内核的共享文件夹」裡的副本目錄，不重複列在「本机项目」中。
    final replicaPaths = <String>{
      for (final item in widget.sharedReplicas)
        if (item.replica.path.trim().isNotEmpty) normPath(item.replica.path),
    };
    final selectedProjectPath = widget.selectedReplica == null
        ? workspace.projects.where((p) => p.id == widget.selectedId).map((p) => normPath(p.path)).firstOrNull
        : null;

    // 依伺服器分組：本機在前，中轉伺服器依空間順序接在後面。
    final groups = <({String label, bool local, List<Project> items})>[];
    for (final space in workspace.spaces) {
      final isLocal = space == local;
      final serverLabel = isLocal
          ? '本机'
          : (space.remote?.name.isNotEmpty == true
                ? space.remote!.name
                : (space.server.name.isNotEmpty ? space.server.name : '其他服务器'));
      final matched = [
        for (final project in space.projects)
          if (!(isLocal && replicaPaths.contains(normPath(project.path))) &&
              (q.isEmpty ||
                  project.name.toLowerCase().contains(q) ||
                  project.path.toLowerCase().contains(q) ||
                  serverLabel.toLowerCase().contains(q)))
            project,
      ];
      if (matched.isNotEmpty) groups.add((label: serverLabel, local: isLocal, items: matched));
    }
    final matchedReplicas = [
      for (final item in widget.sharedReplicas)
        if (q.isEmpty ||
            item.replica.name.toLowerCase().contains(q) ||
            item.replica.serverName.toLowerCase().contains(q))
          item,
    ];
    final totalProjects = workspace.projects.length;
    final totalChoices = totalProjects + widget.sharedReplicas.length;
    final showSearch = totalChoices > 1;
    final hasShared = widget.sharedReplicas.isNotEmpty;
    final showGroupHeaders = workspace.spaces.length > 1 || hasShared;

    final media = MediaQuery.of(context);
    final keyboardAvail = math.max(
      96.0,
      media.size.height - media.viewInsets.bottom - media.padding.top - (showSearch ? 210 * k : 170 * k),
    );
    final listMaxHeight = math.min(240 * k, keyboardAvail);

    bool isReplicaSelected(PoolReplica item) {
      final sel = widget.selectedReplica;
      if (sel != null) {
        if (sel.id.isNotEmpty && item.id.isNotEmpty) return sel.id == item.id;
        return sel.serverId == item.serverId && sel.folderId == item.folderId;
      }
      return selectedProjectPath != null && item.path.trim().isNotEmpty && normPath(item.path) == selectedProjectPath;
    }

    Widget buildList() => ConstrainedBox(
      constraints: BoxConstraints(maxHeight: listMaxHeight),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (gi, group) in groups.indexed) ...[
              if (showGroupHeaders)
                Padding(
                  padding: EdgeInsets.fromLTRB(8 * k, gi == 0 ? 4 * k : 8 * k, 8 * k, 2 * k),
                  child: Row(
                    spacing: 5 * k,
                    children: [
                      TapIconView(group.local ? TapIcon.laptop : TapIcon.server, size: 11 * k, color: c.mutedFg),
                      Text(
                        group.local && hasShared ? '本机项目' : group.label,
                        style: TapText.sans(10.6786, height: 16, weight: FontWeight.w500, color: c.mutedFg),
                      ),
                    ],
                  ),
                ),
              for (final project in group.items)
                _ProjectOptionRow(
                  project: project,
                  selected: widget.selectedReplica == null && project.id == widget.selectedId,
                  onTap: () => widget.levels.choose(() => widget.onSelect(project.id)),
                ),
            ],
            if (matchedReplicas.isNotEmpty) ...[
              if (groups.isNotEmpty)
                Container(
                  height: k,
                  margin: EdgeInsets.symmetric(vertical: 4 * k),
                  color: c.border,
                ),
              Padding(
                padding: EdgeInsets.fromLTRB(8 * k, 4 * k, 8 * k, 2 * k),
                child: Row(
                  spacing: 5 * k,
                  children: [
                    TapIconView(TapIcon.folderTree, size: 11 * k, color: c.mutedFg),
                    Text(
                      '来自其他执行内核的共享文件夹',
                      style: TapText.sans(10.6786, height: 16, weight: FontWeight.w500, color: c.mutedFg),
                    ),
                  ],
                ),
              ),
              for (final item in matchedReplicas)
                _ReplicaOptionRow(
                  replica: item.replica,
                  effectiveState: item.effectiveState,
                  selected: isReplicaSelected(item.replica),
                  onTap: () => widget.levels.choose(() => widget.onSelectReplica?.call(item.replica)),
                ),
            ],
          ],
        ),
      ),
    );

    return SizedBox(
      width: 260 * k,
      child: LayoutBuilder(
        builder: (context, constraints) => Padding(
          padding: EdgeInsets.all(6 * k),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (showSearch) ...[
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _searchFocus.requestFocus,
                  child: Container(
                    height: 32 * k,
                    padding: EdgeInsets.symmetric(horizontal: 8 * k),
                    decoration: BoxDecoration(
                      color: c.surface,
                      border: Border.all(color: c.border, width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                    ),
                    child: Row(
                      spacing: 6 * k,
                      children: [
                        TapIconView(TapIcon.search, size: 13 * k, color: c.mutedFg),
                        Expanded(
                          child: Semantics(
                            label: '搜索项目',
                            textField: true,
                            child: CupertinoTextField(
                              cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                              controller: _search,
                              focusNode: _searchFocus,
                              placeholder: '搜索项目…',
                              padding: EdgeInsets.zero,
                              decoration: null,
                              cursorColor: c.brand,
                              style: TapText.sans(11.6071, height: 17.4107, color: c.fg),
                              placeholderStyle: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                            ),
                          ),
                        ),
                        if (_query.isNotEmpty)
                          FocusTap(
                            onTap: _search.clear,
                            radius: TapSizes.radiusXs * k,
                            unit: k,
                            child: Semantics(
                              // 自成節點：不然按鈕標記與名稱會併進包著放大鏡與輸入欄的那一層，有字時整個搜尋框變成「清除」按鈕，
                              // 網頁版因角色改變換一個新元素並搬動輸入欄，正在輸入的欄位隨即失焦。
                              container: true,
                              button: true,
                              label: '清除搜索关键词',
                              excludeSemantics: true,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: _search.clear,
                                child: Padding(
                                  padding: EdgeInsets.all(2 * k),
                                  child: TapIconView(TapIcon.x, size: 12 * k, color: c.mutedFg),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                SizedBox(height: 4 * k),
              ],
              if (groups.isEmpty && matchedReplicas.isEmpty)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 12 * k),
                  child: Text(
                    totalChoices == 0 ? '尚未添加项目' : '未找到匹配的项目',
                    style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                  ),
                )
              else if (constraints.maxHeight.isFinite)
                Flexible(child: buildList())
              else
                buildList(),
              Container(
                height: k,
                margin: EdgeInsets.symmetric(vertical: 4 * k),
                color: c.border,
              ),
              _ProjectAddRow(onTap: () => widget.levels.choose(widget.onAddProject)),
            ],
          ),
        ),
      ),
    );
  }
}

class _ProjectOptionRow extends StatefulWidget {
  const _ProjectOptionRow({required this.project, required this.selected, required this.onTap});

  final Project project;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_ProjectOptionRow> createState() => _ProjectOptionRowState();
}

class _ProjectOptionRowState extends State<_ProjectOptionRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final path = shortPath(widget.project.path);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        selected: widget.selected,
        label: widget.project.name,
        hint: path,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
              decoration: BoxDecoration(
                color: _hover ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 1 * k,
                      children: [
                        Text(
                          widget.project.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(
                            12.0714,
                            height: 17.5,
                            weight: widget.selected ? FontWeight.w600 : FontWeight.w500,
                            letterSpacing: noSpacing,
                            color: widget.selected ? c.brand : c.fg,
                          ),
                        ),
                        if (path.isNotEmpty)
                          Text(
                            path,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.mono(10.2143, height: 14.5, color: c.mutedFg),
                          ),
                      ],
                    ),
                  ),
                  if (widget.selected) TapIconView(TapIcon.check, size: 14 * k, color: c.brand),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ProjectAddRow extends StatefulWidget {
  const _ProjectAddRow({required this.onTap});

  final VoidCallback onTap;

  @override
  State<_ProjectAddRow> createState() => _ProjectAddRowState();
}

class _ProjectAddRowState extends State<_ProjectAddRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: '添加项目…',
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 7 * k),
              decoration: BoxDecoration(
                color: _hover ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  TapIconView(TapIcon.folderPlus, size: 14 * k, color: c.brand),
                  Text(
                    '添加项目…',
                    style: TapText.sans(
                      12.0714,
                      height: 17.5,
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
    );
  }
}

class _CustomModelSheet extends StatefulWidget {
  const _CustomModelSheet({required this.initial});

  final String initial;

  @override
  State<_CustomModelSheet> createState() => _CustomModelSheetState();
}

class _CustomModelSheetState extends State<_CustomModelSheet> {
  late final _controller = TextEditingController(text: widget.initial);
  final _focus = FocusNode();
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _controller.text.trim();
    if (value.isEmpty) {
      setState(() => _error = '请输入模型名称');
      return;
    }
    if (value.contains('\n') || value.contains('\r')) {
      setState(() => _error = '模型名称不能包含换行');
      return;
    }
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.all(16 * k),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12 * k,
        children: [
          Text(
            '输入任意模型标识后将立即用于本次新会话，并自动加入该 CLI 的自定义模型列表。',
            style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
          ),
          Semantics(
            label: '自定义模型名称',
            child: FieldBox(
              controller: _controller,
              focus: _focus,
              mono: true,
              autofocus: true,
              placeholder: '例如 claude-opus-5-5 或 gpt-6.1-sol',
              onSubmitted: (_) => _submit(),
            ),
          ),
          if (_error != null)
            Semantics(
              liveRegion: true,
              child: Text(_error!, style: TapText.sans(11.6071, height: 17.4107, color: c.destructive)),
            ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8 * k,
            children: [
              TapButton(label: '取消', small: true, onPressed: () => Navigator.of(context).pop()),
              TapButton(label: '确定', small: true, primary: true, onPressed: _submit),
            ],
          ),
        ],
      ),
    );
  }
}

/// 項目選擇器裡「来自其他执行内核的共享文件夹」的一列。
class _ReplicaOptionRow extends StatefulWidget {
  const _ReplicaOptionRow({
    required this.replica,
    required this.effectiveState,
    required this.selected,
    required this.onTap,
  });

  final PoolReplica replica;
  final String effectiveState;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_ReplicaOptionRow> createState() => _ReplicaOptionRowState();
}

class _ReplicaOptionRowState extends State<_ReplicaOptionRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final server = widget.replica.serverName.isNotEmpty ? widget.replica.serverName : '来源执行内核';
    final status = poolReplicaStateLabel(widget.effectiveState, serverName: server);
    final sub = '来自 $server · $status';
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        selected: widget.selected,
        label: '${widget.replica.name}，$sub',
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
              decoration: BoxDecoration(
                color: _hover ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 1 * k,
                      children: [
                        Text(
                          widget.replica.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(
                            12.0714,
                            height: 17.5,
                            weight: widget.selected ? FontWeight.w600 : FontWeight.w500,
                            letterSpacing: noSpacing,
                            color: widget.selected ? c.brand : c.fg,
                          ),
                        ),
                        Text(
                          sub,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(10.2143, height: 14.5, color: c.mutedFg),
                        ),
                      ],
                    ),
                  ),
                  if (widget.selected) TapIconView(TapIcon.check, size: 14 * k, color: c.brand),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 首次送出取得共享資料夾或遠端池化執行時顯示在對話頂部的進度條。
class _ReplicaAcquiringBar extends StatelessWidget {
  const _ReplicaAcquiringBar({
    required this.serverName,
    required this.alreadyCloned,
    this.remoteExecution = false,
    this.transfer,
  });

  final String serverName;
  final bool alreadyCloned;
  final bool remoteExecution;
  final PoolTransfer? transfer;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final label = remoteExecution
        ? '正在将本地项目同步至「$serverName」并启动会话…'
        : (alreadyCloned ? '正在打开共享文件夹会话…' : '正在从「$serverName」获取共享文件夹…');
    final mobile = UiScale.mobileOf(context);
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 8 * k),
        decoration: BoxDecoration(
          color: c.muted,
          border: Border(
            bottom: BorderSide(color: c.border, width: k),
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          spacing: 8 * k,
          children: [
            Spinner(size: 13 * k, color: c.brand),
            // 手機一行放不下兩段：有進度時只寫進度。
            Flexible(
              child: ListenableBuilder(
                listenable: transfer ?? const AlwaysStoppedAnimation(0),
                builder: (context, _) {
                  final progress = transfer?.value;
                  final brief = mobile && progress != null && progress.phase != 'preparing';
                  return Semantics(
                    container: true,
                    liveRegion: true,
                    child: Text(
                      brief ? progress.label : label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(
                        12.0714,
                        height: 18.0,
                        color: c.fg,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  );
                },
              ),
            ),
            if (transfer case final transfer?)
              ListenableBuilder(
                listenable: transfer,
                builder: (context, _) => Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 8 * k,
                  children: [
                    if (transfer.value case final progress? when !mobile && progress.phase != 'preparing')
                      Text(
                        progress.label,
                        maxLines: 1,
                        style: TapText.sans(
                          12.0714,
                          height: 18.0,
                          color: c.fg2,
                        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                      ),
                    if (transfer.cancellable || transfer.cancelling)
                      TapButton(
                        label: transfer.cancelling ? '正在取消…' : '取消',
                        small: true,
                        onPressed: transfer.cancelling ? null : () => unawaited(transfer.cancel()),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 首次送出取得共享資料夾失敗時顯示在輸入卡上方的原因與「重试」橫條（保留輸入草稿）。
class _ReplicaErrorBanner extends StatelessWidget {
  const _ReplicaErrorBanner({required this.message, required this.busy, required this.onRetry});

  final String message;
  final bool busy;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      liveRegion: true,
      child: Container(
        margin: EdgeInsets.only(bottom: 8 * k),
        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 9 * k),
        decoration: BoxDecoration(
          color: mix(c.destructive, 0.08, c.panelBg),
          border: Border.all(color: mix(c.destructive, 0.35, c.border), width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: 8 * k,
          children: [
            TapIconView(TapIcon.circleAlert, size: 15 * k, color: c.destructive),
            Expanded(
              child: Text(message, style: TapText.sans(12.0714, height: 18.0, color: c.destructive)),
            ),
            TapButton(label: '重试', small: true, onPressed: busy ? null : onRetry),
          ],
        ),
      ),
    );
  }
}

/// 選了尚未授權的遠端執行位置、關閉面板後留在輸入卡上方的快捷授權提示列。
class _RemoteAuthorizePromptBar extends StatelessWidget {
  const _RemoteAuthorizePromptBar({required this.serverName, required this.onAuthorize});

  final String serverName;
  final VoidCallback onAuthorize;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      margin: EdgeInsets.only(bottom: 8 * k),
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
      decoration: BoxDecoration(
        color: c.brandSoft,
        border: Border.all(color: mix(c.brand, 0.30, c.border), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Row(
        spacing: 8 * k,
        children: [
          TapIconView(TapIcon.server, size: 14 * k, color: c.brand),
          Expanded(
            child: Text('尚未授权「$serverName」执行此本地项目', style: TapText.sans(11.6071, height: 17.5, color: c.fg2)),
          ),
          TapButton(label: '授权此项目…', primary: true, small: true, onPressed: onAuthorize),
        ],
      ),
    );
  }
}

/// 本地專案的「執行位置」選擇膠囊（預設「本机」，可切換至已新增的遠端執行內核並顯示已授權／未授權狀態）。
class _ExecutionLocationPicker extends StatelessWidget {
  const _ExecutionLocationPicker({
    required this.relays,
    this.savedDirects = const [],
    required this.selectedServerId,
    required this.localShare,
    required this.peers,
    this.tight = false,
    required this.disabled,
    required this.onSelect,
    required this.onManageAuthorize,
    required this.onOpenGuide,
  });

  final List<ServerSpace> relays;
  final List<Server> savedDirects;
  final String? selectedServerId;
  final PoolShare? localShare;
  final List<PoolPeer> peers;
  final bool tight;
  final bool disabled;
  final ValueChanged<String?> onSelect;
  final VoidCallback onManageAuthorize;
  final VoidCallback onOpenGuide;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final selectedRelay = selectedServerId == null
        ? null
        : relays.where((r) => (r.relay ?? r.server.id) == selectedServerId).firstOrNull;
    final label = selectedRelay == null
        ? '本机'
        : (selectedRelay.remote?.name.isNotEmpty == true ? selectedRelay.remote!.name : selectedRelay.server.name);
    final anyAuthorized =
        localShare != null &&
        localShare!.peers.isNotEmpty &&
        (relays.isEmpty ||
            relays.any((space) {
              final serverId = space.relay ?? space.server.id;
              return isServerAuthorizedOnShare(
                localShare,
                serverId: serverId,
                backendId: space.remote?.backendId,
                peers: peers,
              );
            }));

    return DropMenu(
      up: true,
      left: true,
      maxWidth: 280,
      maxHeight: 360,
      anchor: (open, toggle) => OptionChip(
        text: label,
        label: '执行位置：$label',
        tight: tight,
        leading: TapIconView(
          selectedRelay == null ? TapIcon.laptop : TapIcon.server,
          size: 14 * k,
          color: selectedRelay == null ? c.mutedFg : c.brand,
        ),
        open: open,
        expanded: open,
        onTap: disabled ? null : toggle,
      ),
      builder: (context, levels) => SizedBox(
        width: 248 * k,
        child: Padding(
          padding: EdgeInsets.all(6 * k),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _ExecutionOptionRow(
                  icon: TapIcon.laptop,
                  title: '本机',
                  subtitle: '在本地项目目录直接执行',
                  selected: selectedRelay == null,
                  enabled: true,
                  onTap: () => levels.choose(() => onSelect(null)),
                ),
                Container(
                  height: k,
                  margin: EdgeInsets.symmetric(vertical: 4 * k),
                  color: c.border,
                ),
                if (!anyAuthorized)
                  Padding(
                    padding: EdgeInsets.fromLTRB(8 * k, 2 * k, 8 * k, 4 * k),
                    child: Text(poolExecutionHint, style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
                  ),
                Padding(
                  padding: EdgeInsets.fromLTRB(8 * k, 2 * k, 8 * k, 2 * k),
                  child: Text(
                    '远程执行内核',
                    style: TapText.sans(10.6786, height: 16.0, weight: FontWeight.w500, color: c.mutedFg),
                  ),
                ),
                for (final space in relays)
                  Builder(
                    builder: (_) {
                      final remote = space.remote;
                      final serverId = space.relay ?? space.server.id;
                      final name = remote?.name.isNotEmpty == true ? remote!.name : space.server.name;
                      final matchedPeer = peers
                          .where(
                            (p) =>
                                p.serverId == serverId ||
                                (remote?.backendId != null && p.backendId == remote!.backendId),
                          )
                          .firstOrNull;
                      final supportsReverse =
                          (remote?.kernelPoolReverse ?? false) ||
                          (matchedPeer?.reverseCapable ?? false) ||
                          space.capabilities['kernelPoolReverse'] == true;
                      final authorized = isServerAuthorizedOnShare(
                        localShare,
                        serverId: serverId,
                        backendId: remote?.backendId,
                        peers: peers,
                      );
                      final status = remote?.state == 'online'
                          ? '已连接'
                          : isIdleDisconnected(remote)
                          ? '闲置待唤醒'
                          : '连接已断开';
                      final badge = !supportsReverse && !(matchedPeer?.deviceValid ?? false)
                          ? '需升级内核'
                          : (authorized ? '已授权' : '未授权');
                      return _ExecutionOptionRow(
                        icon: TapIcon.server,
                        title: name,
                        subtitle: '$status · $badge',
                        badgeText: badge,
                        badgeAuthorized: authorized,
                        selected: selectedServerId == serverId,
                        enabled: supportsReverse || (matchedPeer?.deviceValid ?? false) || authorized,
                        onTap: () => levels.choose(() => onSelect(serverId)),
                      );
                    },
                  ),
                for (final direct in savedDirects)
                  _ExecutionOptionRow(
                    icon: TapIcon.server,
                    title: direct.name.isNotEmpty ? direct.name : direct.displayAddress,
                    subtitle: '此设备直连 · 点击建立本机通道并授权',
                    badgeText: '待授权',
                    badgeAuthorized: false,
                    selected: false,
                    enabled: true,
                    onTap: () => levels.choose(onManageAuthorize),
                  ),
                Container(
                  height: k,
                  margin: EdgeInsets.symmetric(vertical: 4 * k),
                  color: c.border,
                ),
                _ExecutionOptionRow(
                  icon: TapIcon.shieldCheck,
                  title: '远程执行授权…',
                  subtitle: '管理本机外连的远程内核授权',
                  selected: false,
                  enabled: true,
                  onTap: () => levels.choose(onManageAuthorize),
                ),
                _ExecutionOptionRow(
                  icon: TapIcon.info,
                  title: poolGuideActionLabel,
                  subtitle: '首次设置、日常步骤与常见提示',
                  selected: false,
                  enabled: true,
                  onTap: () => levels.choose(onOpenGuide),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ExecutionOptionRow extends StatefulWidget {
  const _ExecutionOptionRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    this.badgeText,
    this.badgeAuthorized = false,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final TapIcon icon;
  final String title;
  final String subtitle;
  final String? badgeText;
  final bool badgeAuthorized;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  State<_ExecutionOptionRow> createState() => _ExecutionOptionRowState();
}

class _ExecutionOptionRowState extends State<_ExecutionOptionRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: widget.enabled ? widget.onTap : null,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        selected: widget.selected,
        enabled: widget.enabled,
        label: widget.title,
        hint: widget.subtitle,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.enabled ? widget.onTap : null,
            child: Opacity(
              opacity: widget.enabled ? 1.0 : 0.5,
              child: Container(
                padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
                decoration: BoxDecoration(
                  color: _hover && widget.enabled ? c.muted : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: Row(
                  spacing: 8 * k,
                  children: [
                    TapIconView(widget.icon, size: 14 * k, color: widget.selected ? c.brand : c.mutedFg),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 1 * k,
                        children: [
                          Row(
                            spacing: 6 * k,
                            children: [
                              Flexible(
                                child: Text(
                                  widget.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(
                                    12.0714,
                                    height: 17.5,
                                    weight: widget.selected ? FontWeight.w600 : FontWeight.w500,
                                    letterSpacing: noSpacing,
                                    color: widget.selected ? c.brand : c.fg,
                                  ),
                                ),
                              ),
                              if (widget.badgeText != null)
                                Text(
                                  widget.badgeText!,
                                  style: TapText.sans(
                                    10.2143,
                                    height: 14.5,
                                    weight: FontWeight.w500,
                                    letterSpacing: noSpacing,
                                    color: widget.badgeAuthorized ? c.success : c.mutedFg,
                                  ),
                                ),
                            ],
                          ),
                          Text(
                            widget.subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(10.2143, height: 14.5, color: c.mutedFg),
                          ),
                        ],
                      ),
                    ),
                    if (widget.selected) TapIconView(TapIcon.check, size: 14 * k, color: c.brand),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
