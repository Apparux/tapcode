// 團隊頁的後備：團隊頁平常就是團隊模式的統籌會話頁（pages/team/team_lead.dart、session_screen.dart 的
// teamLead），這一頁只在統籌還沒啟動（`pending:`，送出第一則需求後換成統籌的會話頁）與舊的後端（沒有成員回覆的投影）時用。
// 一則一則排的時間線、動態篩選條、就地失敗恢復、右側／底部檢查器、團隊設定與會話輸入卡。
// 手機上鍵盤升起時整頁讓出鍵盤的高（App 沒有全域讓位，照會話頁、新會話首頁的做法），輸入卡直接復用會話頁的 Composer
// （外觀、按鈕、回車與組字、草稿、輸入歷史、@ 成員浮出清單與插件槽都照會話頁）。
// 時間線正文改用對話模式的 MarkdownView，字級與欄寬照對話頁的 ChatText 與 ChatColumn。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../api/api.dart' show Api, ApiError;
import '../../api/models.dart' show Project;
import '../../cli/index.dart' show cliOf;
import '../../logic/composer.dart' show folderUploadNotice, noteUploadPath, prependDraft, prependDraftValue, remember;
import '../../logic/git.dart' show GitStatus;
import '../../logic/limits.dart' show Pace, pacesOf;
import '../../logic/status_overview.dart' show waitingSessions;
import '../../logic/team.dart';
import '../../logic/team_session.dart' show TeamUpload, retargetUploads, teamSessionIndex;
import '../../logic/view_prefs.dart' show chatColumn, columnInset;
import '../../platform/paste_files.dart' show PastedFile;
import '../../platform/window_chrome.dart';
import '../../plugins/composer_addons.dart';
import '../../state/client_update.dart';
import '../../state/git_feed.dart';
import '../../state/git_runner.dart';
import '../../state/notice_feeds.dart' show UpdateFeed, updateFeedOf;
import '../../state/prefs.dart';
import '../../state/teams.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/controls.dart';
import '../../ui/drop_menu.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/notch_frame.dart' show NotchPage;
import '../../ui/jump_button.dart';
import '../../ui/keyboard_bar.dart' show KeyboardLift;
import '../../ui/member_avatar.dart' show MemberColorDot;
import '../../ui/sheet.dart';
import '../../ui/status_popover.dart';
import '../../ui/toast.dart';
import '../../ui/ui_scale.dart';
import '../../ui/view_prefs.dart';
import '../session/branch_menu.dart';
import '../session/chat_pane.dart';
import '../session/composer.dart' show Composer, ComposerMentionItem;
import '../session/drop_hint.dart' show DropUpload, SessionDrop, dropUploadOfPasted;
import '../session/git_menus.dart';
import '../session/more_panel.dart';
import '../session/status_row.dart';
import '../session/topbar.dart' show MenuButton;
import 'team_event_card.dart';
import 'team_inspector.dart';
import 'team_leader_leave_sheet.dart';
import 'team_ops.dart';
import 'team_sheets.dart';
import 'team_verify.dart';
import 'team_watchdog.dart';
import 'team_member_avatar.dart';
import 'team_member_status.dart';
import 'team_tap.dart';

class TeamScreen extends StatefulWidget {
  const TeamScreen({
    super.key,
    required this.teamId,
    required this.space,
    required this.onOpenSession,
    required this.onArchived,
    this.prefs,
    this.onMenu,
    this.waiting,
    this.updates,
    this.tabs,
    this.onMissing,
    this.plugins,
  });

  final String teamId;
  final ServerSpace space;
  final ValueChanged<String> onOpenSession;
  final VoidCallback onArchived;

  /// 草稿保存（Prefs.drafts）；沒給時（元件測試）只在記憶體裡留著。
  final Prefs? prefs;
  final VoidCallback? onMenu;

  /// 手機左上角選單鈕顯示的待處理會話角標（省略時依 [ServerSpace] 自動計算）。
  final int? waiting;

  /// 手機左上角選單鈕顯示的更新小點（省略時在已連線本機伺服器上自動取得）。
  final UpdateFeed? updates;
  final Widget? tabs;

  /// 應用裡還沒有的功能（插件用：說一聲，請使用者到網頁端）。
  final ValueChanged<String>? onMissing;

  /// 輸入卡與審批卡欄位上的插件（測試用；沒給時照 [composerPlugins]，跟會話頁一樣接上繁體轉換）。
  final List<ComposerPlugin>? plugins;

  @override
  State<TeamScreen> createState() => _TeamScreenState();
}

class _TeamScreenState extends State<TeamScreen> with WidgetsBindingObserver {
  late TeamController _controller;
  late TeamOps _ops;

  TeamOps _opsFor(TeamController controller) => TeamOps(
    controller: controller,
    space: widget.space,
    contextOf: () => context,
    onOpenSession: widget.onOpenSession,
    onArchived: widget.onArchived,
    onMissing: widget.onMissing,
    plugins: widget.plugins,
    onMerged: () => unawaited(_git?.refresh()),
  );
  final _prompt = TextEditingController();
  final _promptFocus = FocusNode();
  final _scroll = ScrollController();

  TeamFeedFilter _filter = TeamFeedFilter.all;
  var _inspectorOpen = false;
  var _inspectorTab = TeamInspectorTab.tasks;
  StatusPart? _statusOpen;

  /// 專案目錄的 git 狀態（不依賴某個會話）；若有根目錄的成員會話亦一併接收即時推送並供分支選單寫入。
  GitFeed? _git;
  String? _gitProjectId;
  GitRunner? _gitRunner;

  /// 往上翻閱、離時間線最底超過 48 時出現「回到最新」；[read] 記錄當時最新事件的序號，之後來了更大的序號時亮未讀點。
  final _away = ValueNotifier<({bool away, int? read})>((away: false, read: null));
  int? _latestSeq;
  var _jumpSyncQueued = false;

  /// 從時間線點進「验证」分頁的那一筆。
  String? _focusVerifyJob;
  Timer? _watchdogTimer;
  Duration? _watchdogTick;
  var _tickerEnabled = true;
  var _inBackground = isWatchdogLifecycleBackground();
  final _approvalKeys = <String, GlobalKey>{};

  GlobalKey _approvalKeyOf(String id) =>
      _approvalKeys.putIfAbsent(id, () => GlobalKey(debugLabel: 'team-screen-approval:$id'));

  /// 輸入卡上的插件（繁體轉換）：照目前收件人的 CLI 與會話建，收件人改變時重建。
  List<ComposerAddon> _addons = const [];
  (String, String?, Api, TextEditingController)? _composerAddonsFor;

  /// 送出前鎖定的收件人與狀態：語言轉換插件改寫草稿裡的 `@成员` 時不換掉插件、不弄丟原收件人。
  var _preparingSend = false;
  ({TeamMember? target, bool mentioned})? _sendingTarget;

  /// 這一頁貼上或拖入上傳過的檔案（送出前照收件人改寫引用）與縮圖快取。
  var _uploading = false;
  final _uploadQueue = <({List<DropUpload> files, bool focus})>[];
  final _teamUploads = <TeamUpload>[];
  final _uploaded = <String, Uint8List>{};

  String get _draftKey => 'team:${widget.teamId}';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ClientUpdate.instance.holdWhile(this, () => _uploading);
    _controller = TeamController(space: widget.space, teamId: widget.teamId)..addListener(_onUpdate);
    _ops = _opsFor(_controller);
    widget.space.quota.addListener(_onQuotaChanged);
    _restoreDraft();
    _prompt.addListener(_onPromptChanged);
    // 焦點一進輸入卡就把底部的安全區換成 6（在鍵盤升起之前移好，照會話頁）。
    _promptFocus.addListener(_onUpdate);
    _scroll.addListener(_syncJumpState);
    _syncAddons();
    _syncGit(_controller.summary);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextTicker = TickerMode.valuesOf(context).enabled;
    final becameVisible = !_tickerEnabled && nextTicker;
    _tickerEnabled = nextTicker;
    _syncWatchdogTimer();
    if (becameVisible && teamWatchdogSupported(widget.space.capabilities) && mounted) {
      setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nextBg = isWatchdogLifecycleBackground(state);
    if (nextBg == _inBackground) return;
    _inBackground = nextBg;
    _syncWatchdogTimer();
    if (!nextBg && _tickerEnabled && teamWatchdogSupported(widget.space.capabilities) && mounted) {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(covariant TeamScreen old) {
    super.didUpdateWidget(old);
    if (old.space != widget.space) {
      old.space.quota.removeListener(_onQuotaChanged);
      widget.space.quota.addListener(_onQuotaChanged);
    }
    if (old.teamId != widget.teamId || old.space != widget.space) {
      _controller
        ..removeListener(_onUpdate)
        ..dispose();
      _controller = TeamController(space: widget.space, teamId: widget.teamId)..addListener(_onUpdate);
      _ops = _opsFor(_controller);
      _filter = TeamFeedFilter.all;
      _inspectorTab = TeamInspectorTab.tasks;
      _statusOpen = null;
      _latestSeq = null;
      _away.value = (away: false, read: null);
      _focusVerifyJob = null;
      _approvalKeys.clear();
      _restoreDraft();
      _dropAddons();
      _syncAddons();
      _dropGit();
      _syncGit(_controller.summary);
    } else if (old.plugins != widget.plugins) {
      _dropAddons();
      _syncAddons();
    }
    _syncWatchdogTimer();
  }

  Duration? _desiredWatchdogTick() {
    if (!teamWatchdogSupported(widget.space.capabilities) || !_tickerEnabled || _inBackground) return null;
    final summary = _controller.summary;
    if (summary == null) return null;
    final wd = summary.watchdog;
    if (wd != null && wd.pendingLeaderNotices > 0 && (wd.leaderBlockReason?.isNotEmpty ?? false)) {
      if (wd.leaderBlockReason == 'busy' && wd.oldestPendingAt != null && wd.oldestPendingAt! > 0) {
        final waited = clock.now().millisecondsSinceEpoch - wd.oldestPendingAt!;
        if (waited < 10000) return const Duration(seconds: 2);
      }
      if (wd.oldestPendingAt != null && wd.oldestPendingAt! > 0) {
        return const Duration(seconds: 15);
      }
    }
    for (final member in summary.members) {
      final kind = member.attention?.kind;
      if (kind == 'noProgress' || kind == 'notStarted') return const Duration(seconds: 15);
    }
    final taskById = <String, TeamTask>{for (final t in _controller.tasks) t.id: t};
    for (final att in unresolvedWatchdogAttentions(_controller.events, taskById, watchdogEnabled: true)) {
      if (att.kind == 'noProgress' || att.kind == 'notStarted') return const Duration(seconds: 15);
    }
    return null;
  }

  void _syncWatchdogTimer() {
    final next = _desiredWatchdogTick();
    if (next == _watchdogTick) return;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _watchdogTick = next;
    if (next != null) {
      _watchdogTimer = Timer.periodic(next, (_) {
        _inBackground = isWatchdogLifecycleBackground();
        _syncWatchdogTimer();
        if (!mounted || !_tickerEnabled || _inBackground) return;
        setState(() {});
      });
    }
  }

  @override
  void dispose() {
    ClientUpdate.instance.release(this);
    WidgetsBinding.instance.removeObserver(this);
    _watchdogTimer?.cancel();
    widget.space.quota.removeListener(_onQuotaChanged);
    _dropAddons();
    _dropGit();
    _controller
      ..removeListener(_onUpdate)
      ..dispose();
    _prompt.removeListener(_onPromptChanged);
    _prompt.dispose();
    _promptFocus
      ..removeListener(_onUpdate)
      ..dispose();
    _scroll
      ..removeListener(_syncJumpState)
      ..dispose();
    _away.dispose();
    super.dispose();
  }

  void _onQuotaChanged() {
    if (mounted) setState(() {});
  }

  void _restoreDraft() {
    final saved = widget.prefs?.drafts.text(_draftKey) ?? '';
    _lastPromptText = saved;
    _prompt.value = saved.isEmpty
        ? TextEditingValue.empty
        : TextEditingValue(
            text: saved,
            selection: TextSelection.collapsed(offset: saved.length),
          );
  }

  void _onUpdate() {
    _syncAddons();
    _syncGit(_controller.summary);
    _syncWatchdogTimer();
    if (mounted) setState(() {});
  }

  void _onGitChanged() {
    if (mounted) setState(() {});
  }

  /// 找一個在專案根目錄（非 worktree）且已啟動的成員會話，供分支選單操作與檔案預覽使用。
  String? _projectDirSessionId(TeamSummary? summary) {
    if (summary == null) return null;
    final leader = summary.connectedLeaderMember;
    if (leader != null && !leader.useWorktree && !leader.isStandby && leader.sessionId.isNotEmpty) {
      return leader.sessionId;
    }
    for (final member in summary.members) {
      if (!member.useWorktree && !member.isStandby && member.sessionId.isNotEmpty) {
        return member.sessionId;
      }
    }
    return null;
  }

  /// 同步專案目錄的 git 狀態讀取與分支選單執行器（讀 `/projects/{id}/git`，不依賴某個會話）。
  void _syncGit(TeamSummary? summary) {
    final projectId = summary?.projectId;
    if (projectId == null || projectId.isEmpty) {
      _dropGit();
      return;
    }
    final dirSessionId = _projectDirSessionId(summary);
    if (_git == null || _gitProjectId != projectId) {
      _dropGit();
      _gitProjectId = projectId;
      _git = GitFeed.project(widget.space, projectId, session: dirSessionId)..addListener(_onGitChanged);
    } else {
      _git!.attachSession(dirSessionId);
    }
    if (dirSessionId == null) {
      _gitRunner?.dispose();
      _gitRunner = null;
    } else if (_gitRunner == null || _gitRunner!.session != dirSessionId || _gitRunner!.space != widget.space) {
      _gitRunner?.dispose();
      _gitRunner = GitRunner(widget.space, dirSessionId, _git);
    } else {
      _gitRunner!.feed = _git;
    }
  }

  void _dropGit() {
    _git
      ?..removeListener(_onGitChanged)
      ..dispose();
    _git = null;
    _gitProjectId = null;
    _gitRunner?.dispose();
    _gitRunner = null;
  }

  void _toggleStatus(StatusPart part) => setState(() => _statusOpen = _statusOpen == part ? null : part);

  /// 點狀態列「改动」打開團隊檢查器的「分支改动」分頁並載入最新分支改動。
  void _openBranchChanges(TeamSummary summary) {
    if (_statusOpen != null) setState(() => _statusOpen = null);
    if (UiScale.mobileOf(context)) {
      unawaited(_openMobileInspector(summary, initialTab: TeamInspectorTab.changes));
      return;
    }
    setState(() {
      _inspectorTab = TeamInspectorTab.changes;
      _inspectorOpen = true;
    });
    if (_controller.changes == null && !_controller.loadingChanges) {
      unawaited(_controller.loadChanges());
    }
  }

  /// 點狀態列「更多」裡的「文件」打開專案目錄的檔案瀏覽面板。
  Future<void> _openProjectFiles(TeamSummary summary, Project? project, String? dirSessionId) async {
    await showSheet<void>(
      context,
      title: '文件',
      wide: true,
      height: 640,
      builder: (_) => TeamFilesSheet(
        space: widget.space,
        session: dirSessionId ?? '',
        projectId: summary.projectId,
        projectName: project?.name,
      ),
    );
  }

  GitMenus _teamGitMenus(TeamSummary summary, String sessionId, GitRunner runner) => GitMenus(
    space: widget.space,
    session: sessionId,
    runner: runner,
    working: summary.members.any((member) => !member.useWorktree && member.isWorking),
    agent: summary.connectedLeaderMember?.agent ?? 'claude',
    onChanges: ({compose = false}) => _openBranchChanges(summary),
    context: () => context,
    look: GitItemLook.menu,
  );

  /// 輸入卡下方的專案狀態列：照會話頁顯示專案的分支（非 git 倉庫時顯示資料夾）、改動與「更多」裡的檔案；
  /// 會話專屬項目（上下文圈、直接鍵入、終端大小、整體狀況等）不顯示。
  Widget _statusRow(TeamSummary summary, Project? project, String? dirSessionId, double k) {
    // 重新讀取或換專案根目錄會話的空檔沿用上一次確定的，分支不閃成資料夾。
    final rawGit = _git?.known;
    final git = rawGit == null ? null : GitStatus.fromJson(rawGit);
    final workPath = project?.path;
    final runner = _gitRunner;
    final canBranchMenu = git != null && git.repo && dirSessionId != null && runner != null;
    final branchTitle = git?.branch ?? (git?.head != null && git!.head!.isNotEmpty ? git.head! : '');
    return StatusRow(
      git: git,
      projectName: project?.name,
      projectPath: workPath,
      more: const StatusMoreInfo(files: true),
      open: _statusOpen,
      onFolder: () => _toggleStatus(StatusPart.folder),
      onBranch: canBranchMenu ? null : () => _toggleStatus(StatusPart.branch),
      branchMenu: canBranchMenu
          ? (anchor) => DropMenu(
              up: true,
              back: '分支',
              maxWidth: UiScale.touchOf(context) ? 260 : 300,
              maxHeight: UiScale.touchOf(context) ? 420 : 520,
              anchor: anchor,
              builder: (context, levels) => SizedBox(
                width: (UiScale.touchOf(context) ? 250 : 290) * k,
                child: BranchMenu(
                  menus: _teamGitMenus(summary, dirSessionId, runner),
                  levels: levels,
                  status: git,
                  sheet: false,
                ),
              ),
            )
          : null,
      onChanges: () => _openBranchChanges(summary),
      onMore: () => _toggleStatus(StatusPart.more),
      wrap: (part, button) => switch (part) {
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
              if (workPath != null && workPath.isNotEmpty)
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
        StatusPart.branch => StatusPopover(
          name: '当前分支',
          open: _statusOpen == part,
          onClose: () => setState(() => _statusOpen = null),
          builder: (context, close) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const PopHead('当前分支'),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 2, 8, 8),
                child: Text(
                  branchTitle.isNotEmpty ? branchTitle : (workPath ?? ''),
                  style: TapText.mono(11.1429, height: 16.7143, color: TapTheme.colorsOf(context).fg),
                ),
              ),
              if (workPath != null && workPath.isNotEmpty)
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
        StatusPart.more => StatusPopover(
          name: '更多状态',
          width: 320,
          open: _statusOpen == part,
          onClose: () => setState(() => _statusOpen = null),
          builder: (context, close) => MorePanel(
            directory: workPath,
            onFiles: () => unawaited(_openProjectFiles(summary, project, dirSessionId)),
            devices: const [],
            self: null,
            mine: true,
            onSwitch: () {},
            onKick: (_) {},
            onClose: close,
            onMissing: (name) {
              close();
              widget.onMissing?.call(name);
            },
          ),
          child: button,
        ),
        _ => button,
      },
    );
  }

  ({TeamMember? target, bool mentioned}) _currentTarget([String? text]) {
    final summary = _controller.summary;
    if (summary == null) return (target: null, mentioned: false);
    return resolveTeamTargetForSummary(text ?? _prompt.text, summary);
  }

  /// 照收件人的 CLI 與會話同步輸入卡插件（沒有 @ 時用統籌的 CLI，@ 了某位成員時用那位成員的 CLI）。
  void _syncAddons({TeamMember? target}) {
    if (_preparingSend) return;
    final member = target ?? _currentTarget().target;
    if (member == null) return;
    final sessionId = member.sessionId.isEmpty ? null : member.sessionId;
    final key = (member.agent, sessionId, widget.space.api, _prompt);
    if (_composerAddonsFor == key) return;
    _dropAddons();
    _composerAddonsFor = key;
    _addons = [
      for (final plugin in widget.plugins ?? composerPlugins)
        plugin(
          ComposerContext(
            agent: member.agent,
            controller: _prompt,
            focusNode: _promptFocus,
            sessionId: sessionId,
            api: widget.space.api,
            onMissing: widget.onMissing,
          ),
        ),
    ];
  }

  void _dropAddons() {
    for (final addon in _addons) {
      addon.dispose();
    }
    _addons = const [];
    _composerAddonsFor = null;
  }

  /// 送出途中的原文快照：清空輸入框期間存檔保留原文，避免使用者切走（TeamScreen 不保持掛載）後送出失敗遺失草稿。
  String? _pendingSend;

  /// 最近一次輸入框內容（頁面卸載釋放 _prompt 後供 _onSendSettled 維護本機草稿存檔）。
  var _lastPromptText = '';

  void _onPromptChanged() {
    _lastPromptText = _prompt.text;
    final pending = _pendingSend;
    final stored = pending == null ? _prompt.text : prependDraft(pending, _prompt.text);
    widget.prefs?.drafts.change(_draftKey, stored);
    _syncAddons();
    if (mounted) setState(() {});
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
        _prompt.value = prependDraftValue(_prompt.value, original);
      } else {
        drafts?.change(_draftKey, _prompt.text);
      }
      return;
    }
    if (drafts == null) return;
    final expected = pending == null ? '' : prependDraft(pending, _lastPromptText);
    final saved = drafts.text(_draftKey);
    if (!sent) {
      if (saved == expected) {
        drafts.change(_draftKey, prependDraft(original, _lastPromptText));
      } else if (!saved.contains(original)) {
        drafts.change(_draftKey, prependDraft(original, saved));
      }
    } else if (pending != null && saved == expected) {
      drafts.change(_draftKey, _lastPromptText);
    }
  }

  /// 送出前：先照原文決定收件人並確保插件對齊該成員的 CLI，再交給 Composer 跑 `prepareSendWith`。
  List<ComposerAddon> _beforeSend(String original) {
    final resolved = _currentTarget(original);
    _sendingTarget = resolved;
    _syncAddons(target: resolved.target);
    _preparingSend = true;
    return _addons;
  }

  void _afterSend() {
    _preparingSend = false;
    _sendingTarget = null;
    if (!mounted) return;
    _syncAddons();
    setState(() {});
  }

  void _setFilter(TeamFeedFilter next) {
    if (_filter == next) return;
    setState(() => _filter = next);
    _away.value = (away: false, read: null);
    _scheduleJumpSync();
  }

  /// 依目前捲動位置更新「回到最新」按鈕的顯示與已讀序號（正向清單：距底超過 48 視為往上翻閱）。
  void _syncJumpState() {
    if (!_scroll.hasClients) {
      if (_away.value.away) _away.value = (away: false, read: _latestSeq);
      return;
    }
    final pos = _scroll.position;
    if (!pos.hasContentDimensions || !pos.hasViewportDimension) return;
    final away = pos.extentAfter > 48;
    final cur = _away.value;
    if (!away) {
      if (cur.away || cur.read != _latestSeq) {
        _away.value = (away: false, read: _latestSeq);
      }
      return;
    }
    if (!cur.away) {
      // 剛離開最底時：初次載入（read == null）以當下最新序號為準，不亮點；
      // 若原本已在底部看過舊序號，則保留該序號（自己往上捲時等於 _latestSeq 不亮點，被新動態撐開時則亮點）。
      _away.value = (away: true, read: cur.read ?? _latestSeq);
    }
  }

  void _scheduleJumpSync() {
    if (_jumpSyncQueued) return;
    _jumpSyncQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _jumpSyncQueued = false;
      if (mounted) _syncJumpState();
    });
  }

  /// 平滑捲動至時間線最底並清除新動態未讀點；正向長清單動態展開時補捲一次確保落底。
  Future<void> _scrollToLatest() async {
    _away.value = (away: _away.value.away, read: _latestSeq);
    if (!_scroll.hasClients) return;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (!mounted || !_scroll.hasClients) return;
      final target = _scroll.position.maxScrollExtent;
      if (_scroll.position.extentAfter <= 1) break;
      await _scroll.animateTo(
        target,
        duration: Duration(milliseconds: attempt == 0 ? 180 : 120),
        curve: Curves.easeOut,
      );
      if (!mounted || !_scroll.hasClients) return;
      // 動畫結束後若是卡片剛建出使 maxScrollExtent 變長，補捲到位；否則（已到底或使用者中途拉走）即停止。
      if (_scroll.position.maxScrollExtent <= target + 1) break;
    }
    if (mounted) _syncJumpState();
  }

  /// 找一個可上傳檔案的會話 ID 與是否位於獨立工作樹：
  /// 優先用已啟動的非 worktree 成員或同專案根目錄既有會話（檔案存進專案根目錄 `.tap-code/uploads/`）；
  /// 僅有工作樹成員運行時退回該成員會話，此時上傳引用一律記為絕對路徑，避免送給非工作樹收件人時改寫成相對該工作樹的路徑而讀不到。
  ({String sessionId, bool inWorktree})? _uploadTarget(TeamSummary? summary) {
    final dirId = _projectDirSessionId(summary);
    if (dirId != null) return (sessionId: dirId, inWorktree: false);
    if (summary == null) return null;
    for (final session in widget.space.sessions) {
      final memberInWorktree = summary.members.any((m) => m.sessionId == session.id && m.useWorktree);
      if (session.projectId == summary.projectId && session.worktree == null && !memberInWorktree) {
        return (sessionId: session.id, inWorktree: false);
      }
    }
    for (final member in summary.members) {
      if (!member.isStandby && member.sessionId.isNotEmpty && !member.sessionId.startsWith('pending:')) {
        return (sessionId: member.sessionId, inWorktree: member.useWorktree);
      }
    }
    return null;
  }

  void _pasteFiles(List<PastedFile> files) {
    if (files.isEmpty) return;
    unawaited(_enqueueUploads([for (final file in files) dropUploadOfPasted(file)]));
  }

  void _dropFiles(List<DropUpload> files) {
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

  Future<void> _uploadBatch(List<DropUpload> files, {bool focus = true}) async {
    final hasFolders = files.any((file) => file.isDirectory);
    final regular = [
      for (final file in files)
        if (!file.isDirectory) file,
    ];
    if (regular.isEmpty) {
      if (hasFolders && mounted) showToast(context, folderUploadNotice(hasRegularFiles: false));
      return;
    }
    final summary = _controller.summary;
    final uploadTarget = _uploadTarget(summary);
    if (uploadTarget == null) {
      if (mounted) showToast(context, '请先发送消息启动团队会话，再上传文件');
      return;
    }
    String? lastError;
    final refs = <String>[];
    final target = _currentTarget().target ?? summary?.connectedLeaderMember;
    final useAbsolute = uploadTarget.inWorktree || target?.useWorktree == true;
    final adapter = cliOf(target?.agent ?? 'claude');
    for (final file in regular) {
      try {
        final bytes = await file.read();
        final saved = await widget.space.api.uploadPaths(uploadTarget.sessionId, file.name, bytes, type: file.type);
        if (uploadTarget.inWorktree) {
          if (saved.path.isEmpty) {
            throw const ApiError('请先发送消息启动统筹会话，再上传文件', 400);
          }
          noteUploadPath(saved.path);
          _keepUpload(saved.path, bytes);
          if (saved.relative.isNotEmpty) _keepUpload(saved.relative, bytes);
          _teamUploads.add((relative: saved.path, absolute: saved.path));
          refs.add(adapter?.fileRef(saved.path) ?? saved.path);
          continue;
        }
        if (saved.path.isNotEmpty) {
          noteUploadPath(saved.path);
          _keepUpload(saved.path, bytes);
        }
        _keepUpload(saved.relative, bytes);
        _teamUploads.add((relative: saved.relative, absolute: saved.path));
        final path = useAbsolute && saved.path.isNotEmpty ? saved.path : saved.relative;
        refs.add(adapter?.fileRef(path) ?? path);
      } on ApiError catch (error) {
        lastError = '${file.name.isEmpty ? '文件' : file.name}：${error.message}';
        if (mounted) showToast(context, lastError);
      } catch (error) {
        lastError = '${file.name.isEmpty ? '文件' : file.name}：$error';
        if (mounted) showToast(context, lastError);
      }
    }
    if (!mounted) return;
    if (hasFolders) {
      showToast(context, folderUploadNotice(hasRegularFiles: true, lastError: lastError));
    }
    if (refs.isNotEmpty) {
      final current = _prompt.text;
      final glue = current.isNotEmpty && !RegExp(r'\s$').hasMatch(current) ? ' ' : '';
      final next = '$current$glue${refs.join(' ')} ';
      _prompt.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
      if (focus) _promptFocus.requestFocus();
    }
  }

  void _keepUpload(String path, Uint8List bytes) {
    _uploaded.remove(path);
    _uploaded[path] = bytes;
    while (_uploaded.length > 8) {
      _uploaded.remove(_uploaded.keys.first);
    }
  }

  Future<Uint8List> _uploadBytes(String path) async {
    final kept = _uploaded[path];
    if (kept != null) return kept;
    final uploadTarget = _uploadTarget(_controller.summary);
    if (uploadTarget == null) throw const ApiError('无法读取图片预览', 404);
    final link = await widget.space.api.post<Map<String, dynamic>>(
      '/sessions/${Uri.encodeComponent(uploadTarget.sessionId)}/preview',
      {'path': path},
    );
    final url = link['url'] as String;
    return widget.space.api.bytes(url.startsWith('/api/v1/') ? url.substring('/api/v1'.length) : url);
  }

  Future<bool> _send(String text, bool enter) async {
    var trimmed = text.trim();
    if (trimmed.isEmpty || _controller.sending) return false;
    final resolved = _sendingTarget ?? _currentTarget(text);
    final target = resolved.target;
    if (target != null && _teamUploads.isNotEmpty) {
      trimmed = retargetUploads(trimmed, _teamUploads, agent: target.agent, worktree: target.useWorktree);
    }
    final blocked = inactiveLeaderSendError(resolved.target, _controller.summary, mentioned: resolved.mentioned);
    if (blocked != null) {
      if (mounted) showToast(context, blocked);
      return false;
    }
    _setFilter(TeamFeedFilter.all);
    try {
      final result = await _controller.sendMessage(
        trimmed,
        targetSessionId: resolved.mentioned ? resolved.target?.sessionId : null,
      );
      if (!mounted) return true;
      final history = widget.space.composerHistory(_draftKey);
      history.value = remember(history.value, trimmed);
      if (result.queued) {
        showToast(context, '已加入 ${result.targetName} 的会话队列');
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_scrollToLatest());
      });
      return true;
    } catch (failure) {
      if (mounted) showToast(context, teamFailure(failure, '发送'));
      return false;
    }
  }

  /// 手機端以推入的一頁展示檢查器（任务、成员、验证、分支改动）。
  Future<void> _openMobileInspector(TeamSummary summary, {TeamInspectorTab initialTab = TeamInspectorTab.tasks}) async {
    if (initialTab == TeamInspectorTab.changes && _controller.changes == null && !_controller.loadingChanges) {
      unawaited(_controller.loadChanges());
    }
    var sheetTab = initialTab;
    await showSheet<void>(
      context,
      title: '团队',
      width: 480,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) => ListenableBuilder(
          listenable: Listenable.merge([_controller, widget.space.quota]),
          builder: (sheetCtx, _) => _withQuota(
            _inspector(
              _controller.summary ?? summary,
              quota: pacesOf(widget.space.quota.value),
              embedded: true,
              tab: sheetTab,
              onTabChanged: (next) => setSheetState(() => sheetTab = next),
              onClose: () => Navigator.of(sheetCtx).pop(),
              onOpenSession: (id) {
                Navigator.of(sheetCtx).pop();
                widget.onOpenSession(id);
              },
              onWakeMember: (member, {openAfter = false}) {
                if (openAfter && sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                unawaited(_ops.wakeMember(member, openAfter: openAfter));
              },
            ),
          ),
        ),
      ),
    );
  }

  /// 右側（手機是推入的一頁）的任務與成員、分支改動。
  Widget _inspector(
    TeamSummary summary, {
    required List<Pace> quota,
    bool embedded = false,
    TeamInspectorTab? tab,
    ValueChanged<TeamInspectorTab>? onTabChanged,
    required VoidCallback onClose,
    required ValueChanged<String> onOpenSession,
    required void Function(TeamMember member, {bool openAfter}) onWakeMember,
  }) => TeamInspector(
    summary: summary,
    quota: quota,
    tasks: _controller.tasks,
    changes: _controller.changes,
    changesError: _controller.changesError,
    loadingChanges: _controller.loadingChanges,
    merging: _controller.merging,
    wakingMembers: _controller.wakingMembers,
    taskActions: _controller.taskActions,
    canCancel: teamCancelSupported(widget.space.capabilities, _controller.tasks, _controller.events),
    embedded: embedded,
    tab: tab ?? _inspectorTab,
    onTabChanged: onTabChanged ?? (next) => setState(() => _inspectorTab = next),
    onClose: onClose,
    onOpenSession: onOpenSession,
    onWakeMember: onWakeMember,
    onRetryTask: (id) => unawaited(_ops.retryTask(id)),
    onStopTask: (id) => unawaited(_ops.stopTask(id)),
    onCancelTask: (id) => unawaited(_ops.cancelTask(id)),
    onAddMember: () => unawaited(_ops.openAddMemberSheet(_controller.summary ?? summary)),
    onRemoveMember: (member) => _ops.removeMember(member, rethrowError: true),
    onLoadChanges: () => unawaited(_controller.loadChanges()),
    onMergeBranches: (ids, commitDirty) => unawaited(_ops.mergeBranches(ids, commitDirty: commitDirty)),
    controller: _controller,
    fieldAddonsFor: _ops.addonsFor,
    onOpenProcess: (member) => _ops.openMemberProcess(member, quota: quota),
    canReview: widget.space.capabilities['teamReviews'] == true,
    onRequestReviews: ({member}) => _ops.requestReviews(summary, member: member),
    canVacation: widget.space.capabilities['teamVacation'] == true,
    canRename: widget.space.capabilities['teamMemberRename'] == true,
    onSetVacation: (member, {until}) => _ops.setMemberVacation(member, until: until),
    onEndVacation: _ops.endMemberVacation,
    canLeaderLeave: _ops.canLeaderLeave,
    onOpenLeaderLeave: isEffectiveLeaderSessionEnded(summary, sessions: widget.space.sessions)
        ? null
        : () => unawaited(_ops.openLeaderLeaveSheet(summary)),
    onOpenLeaderReturn: isEffectiveLeaderSessionEnded(summary, sessions: widget.space.sessions)
        ? null
        : () => unawaited(_ops.openLeaderReturnSheet(summary)),
    onOpenLeaderHandoffDetail: (termId) => unawaited(_ops.openLeaderHandoffDetail(termId)),
    onUpdateLeaderLeaveUntil: (vac, {required until, expectedRevision, requestId}) =>
        _ops.updateLeaderLeaveUntil(vac, until: until, expectedRevision: expectedRevision, requestId: requestId),
    canVerify: widget.space.capabilities['teamVerify'] == true,
    canWatchdog: teamWatchdogSupported(widget.space.capabilities),
    onWatchdogLastReply: (att) => unawaited(_ops.openWatchdogLastReply(att)),
    onWatchdogResend: _ops.watchdogResend,
    onWatchdogRemind: (att) => unawaited(_ops.watchdogRemind(att)),
    onWatchdogReassign: _ops.openWatchdogReassign,
    onWatchdogApproval: (att) => _focusApprovalOnFeed(att.approvalId),
    focusVerifyJob: _focusVerifyJob,
  );

  void _focusApprovalOnFeed(String? approvalId) {
    _setFilter(TeamFeedFilter.action);
    if (approvalId == null || approvalId.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final key = _approvalKeyOf(approvalId);
      if (key.currentContext case final ctx?) {
        unawaited(Scrollable.ensureVisible(ctx, duration: const Duration(milliseconds: 280), curve: Curves.easeOut));
      }
    });
  }

  /// 從時間線的驗證小卡打開「验证」分頁的那一筆（電腦打開右側欄，手機推入檢查器）。
  void _openVerifyJob(String jobId) {
    setState(() => _focusVerifyJob = jobId);
    final summary = _controller.summary;
    if (summary == null) return;
    if (UiScale.mobileOf(context)) {
      unawaited(_openMobileInspector(summary, initialTab: TeamInspectorTab.verify));
      return;
    }
    setState(() {
      _inspectorTab = TeamInspectorTab.verify;
      _inspectorOpen = true;
    });
    if (_controller.verify == null && !_controller.loadingVerify) unawaited(_controller.loadVerify());
  }

  /// 時間線還沒有東西時的那一句：讀取中、讀取失敗、真的還沒有動態分開寫（以前都寫「在下方发送首个需求…」）。
  Widget _emptyFeed(TapColors c, double k) {
    final failed = !_controller.loaded && _controller.error != null;
    final loading = !_controller.loaded && !failed;
    final text = failed
        ? '未能读取团队动态：${_controller.error}'
        : loading
        ? '正在加载动态…'
        : _filter == TeamFeedFilter.all
        ? '在下方发送第一条需求，统筹会按需启动成员并拆分任务。'
        : '当前筛选条件下暂无动态。';
    return Center(
      child: Padding(
        padding: EdgeInsets.all(24 * k),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 10 * k,
          children: [
            Text(
              text,
              textAlign: TextAlign.center,
              style: TapText.sans(12.5, color: failed ? c.destructive : c.mutedFg),
            ),
            if (failed)
              TapButton(
                label: '重试',
                small: true,
                busy: _controller.loading,
                onPressed: _controller.loading ? null : () => unawaited(_controller.refresh()),
              )
            else if (!loading && _filter != TeamFeedFilter.all)
              TapButton(label: '查看全部动态', small: true, onPressed: () => _setFilter(TeamFeedFilter.all)),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => _withQuota(_buildTeam(context));

  Widget _withQuota(Widget child) => TeamMemberQuotaScope(api: widget.space.api, space: widget.space, child: child);

  Widget _buildTeam(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final touch = UiScale.touchOf(context);
    final summary = _controller.summary;
    if (summary == null) {
      final failed = _controller.error != null && !_controller.loading;
      return Container(
        color: c.sessionBg,
        alignment: Alignment.center,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 10 * k,
          children: [
            Text(
              failed ? '未能读取团队：${_controller.error}' : '正在加载团队…',
              textAlign: TextAlign.center,
              style: TapText.sans(13, color: failed ? c.destructive : c.mutedFg),
            ),
            if (failed) TapButton(label: '重试', small: true, onPressed: () => unawaited(_controller.refresh())),
          ],
        ),
      );
    }

    _syncAddons();
    _syncGit(summary);
    final quota = pacesOf(widget.space.quota.value);
    final project = widget.space.projects.where((p) => p.id == summary.projectId).firstOrNull;
    final projectName = project?.name ?? '项目';
    final dirSessionId = _projectDirSessionId(summary);
    final canWatchdog = teamWatchdogSupported(widget.space.capabilities);
    final taskById = <String, TeamTask>{for (final task in _controller.tasks) task.id: task};
    // 同一個驗證工作、任務進度或看守事故的多則事件只留最新的一則。
    final deduped = latestTaskProgressOnly(latestVerifyOnly(_controller.events));
    final baseEvents = canWatchdog
        ? latestWatchdogOnly(deduped)
        : [
            for (final ev in deduped)
              if (!ev.isWatchdog) ev,
          ];
    final filteredEvents = [
      ...filterTeamEvents(baseEvents, _filter, summary, tasks: taskById, watchdogEnabled: canWatchdog),
    ];
    // 任務帶未解除 `attention` 但其 `team_watchdog` 事件在尚未載入的更早分頁時，「待处理」篩選補入合成展示項以對齊數字。
    if (canWatchdog && _controller.loaded && _filter == TeamFeedFilter.action) {
      final shownIncidents = <String>{
        for (final ev in filteredEvents)
          if (ev.isWatchdog && ev.incidentId != null) ev.incidentId!,
      };
      final openApprovals = <String>{
        for (final ev in _controller.events)
          if (ev.kind == 'approval' && !ev.approvalResolved && ev.approvalId != null) ev.approvalId!,
      };
      var synthSeq = -1;
      for (final task in _controller.tasks) {
        if (task.status == 'done' || task.status == 'cancelled') continue;
        final att = task.attention;
        if (att == null || att.id.isEmpty || shownIncidents.contains(att.id)) continue;
        if (att.kind == 'awaitingApproval' && openApprovals.contains(att.approvalId)) continue;
        shownIncidents.add(att.id);
        filteredEvents.add(
          TeamEvent(
            seq: synthSeq--,
            teamId: summary.id,
            kind: 'team_watchdog',
            sessionId: (att.sessionId?.isNotEmpty ?? false) ? att.sessionId : task.assigneeSessionId,
            taskId: task.id,
            createdAt: task.updatedAt,
            payload: {
              'incidentId': att.id,
              'attemptId': att.attemptId,
              'change': 'opened',
              'kind': att.kind,
              'taskCode': task.code,
              'taskTitle': task.title,
              'attention': att.toJson(),
              if (task.noticeRounds != null)
                'noticeRounds': {
                  'used': task.noticeRounds!.used,
                  'limit': task.noticeRounds!.limit,
                  'cycleId': task.noticeRounds!.cycleId,
                  'pausedByLimit': task.noticeRounds!.pausedByLimit,
                },
            },
          ),
        );
      }
    }
    // 「待处理」的數目用後端算好的；舊版執行內核沒有時照清單的規則算，還沒讀到時間線時用摘要的數字。
    final alerts = _controller.loaded && summary.stats.pendingItems == null
        ? teamPendingCount(_controller.events, taskById, summary: summary, watchdogEnabled: canWatchdog)
        : summary.alertCountFor(watchdogEnabled: canWatchdog);
    final nowMs = clock.now().millisecondsSinceEpoch;
    final leaderBanner = canWatchdog ? leaderWatchdogBannerInfo(summary.watchdog, now: nowMs) : null;
    final leaderMember = summary.connectedLeaderMember;
    final progress = _controller.loaded
        ? teamTaskProgress(_controller.tasks)
        : (done: summary.stats.doneTasks, total: summary.stats.totalTasks);
    final canCancel = teamCancelSupported(widget.space.capabilities, _controller.tasks, _controller.events);
    // 時間線頂端「加载更早的动态」那一項（有更早的事件時）。
    final older = _controller.hasOlder ? 1 : 0;
    Key itemKeyOf(TeamEvent event) => event.isWatchdog && (event.incidentId?.isNotEmpty ?? false)
        ? ValueKey<String>('wd:${event.incidentId}')
        : ValueKey<int>(event.seq);
    final keyIndex = <Key, int>{for (var i = 0; i < filteredEvents.length; i++) itemKeyOf(filteredEvents[i]): i};
    final latestCards = latestTaskCards(filteredEvents, taskById);
    final activeApprovalIds = <String>{};
    if (canWatchdog) {
      for (final ev in filteredEvents) {
        if (ev.kind == 'approval' && ev.approvalId != null && ev.approvalId!.isNotEmpty) {
          activeApprovalIds.add(ev.approvalId!);
        }
      }
    }
    if (_approvalKeys.isNotEmpty) {
      _approvalKeys.removeWhere((id, _) => !activeApprovalIds.contains(id));
    }
    final assignedApprovalKeys = <String>{};
    // 「回到最新」的未讀點照清單上看得到的最新事件。
    final realSeqs = [
      for (final ev in filteredEvents)
        if (ev.seq >= 0) ev.seq,
    ];
    final latestSeq = realSeqs.isEmpty ? null : realSeqs.last;
    final hasFeed = filteredEvents.isNotEmpty;
    _latestSeq = latestSeq;
    _scheduleJumpSync();
    final targetInfo = _currentTarget();
    final targetMember = targetInfo.target;
    final targetAgent = targetMember?.agent ?? 'claude';
    final showTargetBadge = targetMember != null && (targetInfo.mentioned || _prompt.text.trim().isNotEmpty);

    // 鍵盤升起時整頁讓出鍵盤的高（App 沒有全域讓位）：輸入卡貼著鍵盤，時間線跟著變矮；焦點在輸入卡時底部的安全區換成 6
    // （在鍵盤升起之前移好，照會話頁）。
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final safeBottom = MediaQuery.viewPaddingOf(context).bottom;
    final dockInset = mobile ? 6.0 : 16 * k;

    /// 時間線上原本的小卡（舊的後端的時間線、「N 条动态」展開後、找不到成員的卡片）。
    Widget cardOf(TeamEvent event, {required bool showTaskActions}) {
      if (event.kind == 'verify') return TeamVerifyLine(job: event.verifyJob, onOpen: _openVerifyJob);
      if (canWatchdog && event.isWatchdog) {
        final task = event.taskId == null ? null : taskById[event.taskId];
        final att = resolveWatchdogEventAttention(event, task);
        final tid = (att != null && att.taskId.isNotEmpty) ? att.taskId : event.taskId;
        final incId = (att != null && att.id.isNotEmpty) ? att.id : event.incidentId;
        return TeamWatchdogEventCard(
          event: event,
          summary: summary,
          quota: quota,
          task: task,
          taskAction: tid == null ? null : _controller.taskActions[tid],
          loadingLastReply: incId != null && _controller.loadingLastReplies.contains(incId),
          errorText: incId == null ? null : _controller.watchdogErrors[incId],
          nextRequestId: _controller.nextWatchdogRequestId,
          onOpenSession: widget.onOpenSession,
          onViewLastReply: (a) => unawaited(_ops.openWatchdogLastReply(a)),
          onResend: _ops.watchdogResend,
          onRemind: (a) => unawaited(_ops.watchdogRemind(a)),
          onReassign: _ops.openWatchdogReassign,
          onViewApproval: (a) => _focusApprovalOnFeed(a.approvalId),
          onCancelTask: canCancel && tid != null ? (id) => unawaited(_ops.cancelTask(id)) : null,
        );
      }
      final member = event.sessionId == null ? null : summary.memberBySession(event.sessionId!);
      final approvalSession = member?.sessionId ?? event.sessionId;
      final cardWidget = TeamEventCard(
        event: event,
        summary: summary,
        quota: quota,
        task: event.taskId == null ? null : taskById[event.taskId],
        showTaskActions: showTaskActions,
        approving: event.approvalId == null ? null : _controller.decidingApprovals[event.approvalId],
        taskAction: event.taskId == null ? null : _controller.taskActions[event.taskId],
        agent: approvalSession == null ? (member?.agent ?? '') : _ops.agentOf(approvalSession),
        fieldAddons: approvalSession == null ? null : _ops.addonsFor(approvalSession),
        screenAnswerable: _ops.canAnswerScreen,
        onOpenSession: widget.onOpenSession,
        onDecideApproval: approvalSession == null || event.approvalId == null
            ? null
            : (decision, {message, answers, option, persist = false}) => unawaited(
                _ops.decideApproval(
                  event,
                  approvalSession,
                  decision,
                  message: message,
                  answers: answers,
                  option: option,
                  persist: persist,
                ),
              ),
        onRetryTask: (taskId) => unawaited(_ops.retryTask(taskId)),
        onStopTask: (taskId) => unawaited(_ops.stopTask(taskId)),
        onCancelTask: canCancel ? (taskId) => unawaited(_ops.cancelTask(taskId)) : null,
        onReassignTask: _ops.openReassign,
      );
      final apId = event.kind == 'approval' ? event.approvalId : null;
      if (canWatchdog && apId != null && apId.isNotEmpty && assignedApprovalKeys.add(apId)) {
        return KeyedSubtree(key: _approvalKeyOf(apId), child: cardWidget);
      }
      return cardWidget;
    }

    Widget buildStage(BuildContext context, double stageWidth) {
      final column = chatColumn(stageWidth, ViewPrefs.of(context).chatWidth, px: touch ? 1 : desktopPx);
      final side = mobile ? 12.0 : columnInset(stageWidth, column, least: 18 * k);
      final paneWidth = (math.min(column, stageWidth - side * 2) - 40 * k) / (touch ? 1 : desktopPx);
      Widget olderButton() => SelectionContainer.disabled(
        key: const ValueKey<String>('older'),
        child: Center(
          child: TapTextButton(
            label: _controller.loadingOlder ? '正在加载…' : '加载更早的动态',
            onPressed: _controller.loadingOlder ? null : () => unawaited(_ops.loadOlder()),
          ),
        ),
      );
      final feed = filteredEvents.isEmpty
          ? _emptyFeed(c, k)
          : ChatPane(
              // 審批卡的按鈕照對話區的寬換排法（approval.dart 的 ApprovalActions：窄的兩個一列，寬的照字寬排一列）。
              width: paneWidth,
              child: SelectionArea(
                child: ListView.separated(
                  controller: _scroll,
                  padding: EdgeInsets.fromLTRB(side, 16 * k, side, 20 * k),
                  itemCount: filteredEvents.length + older,
                  separatorBuilder: (_, _) => SizedBox(height: 12 * k),
                  // 每一項照事件的序號（看守事件照穩定的 incidentId）給 key、清單變動時照 key 找回位置：
                  // 審批卡打到一半的字、看守卡展開的「确认重新发送」與 requestId 在事件更新時都不遺失。
                  findItemIndexCallback: (key) {
                    if (key == const ValueKey<String>('older')) return older > 0 ? 0 : null;
                    final at = keyIndex[key];
                    return at == null ? null : at + older;
                  },
                  itemBuilder: (context, index) {
                    if (index < older) return olderButton();
                    final event = filteredEvents[index - older];
                    return Center(
                      key: itemKeyOf(event),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: column),
                        child: cardOf(
                          event,
                          showTaskActions: event.taskId != null && latestCards[event.taskId] == event.seq,
                        ),
                      ),
                    );
                  },
                ),
              ),
            );

      return ChatText.fromPrefs(
        context,
        child: ChatColumn(
          width: column,
          child: Column(
            children: [
              Expanded(
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Positioned.fill(
                      child: NotificationListener<ScrollMetricsNotification>(
                        // 只看時間線本身（depth 0）：氣泡裡回覆自己的捲動不影響「回到最新」。
                        onNotification: (note) {
                          if (note.depth == 0) _scheduleJumpSync();
                          return false;
                        },
                        child: feed,
                      ),
                    ),
                    // 「回到最新」：位置與尺寸照對話頁（電腦離右 26、離底 12；手機離右 16、離底 10），在輸入卡上方。
                    Positioned(
                      right: (mobile ? 16 : 26) * k,
                      bottom: (mobile ? 10 : 12) * k,
                      child: ValueListenableBuilder<({bool away, int? read})>(
                        valueListenable: _away,
                        builder: (context, reading, _) => JumpButton(
                          shown: hasFeed && reading.away,
                          unread:
                              reading.away && latestSeq != null && reading.read != null && latestSeq > reading.read!,
                          onTap: () => unawaited(_scrollToLatest()),
                          px: k,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              KeyboardLift(
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: column + dockInset * 2),
                    child: Padding(
                      padding: mobile
                          // 與會話頁一致：不看焦點，只在鍵盤真的彈出時收掉底部安全區，避免 Android 返回鍵收鍵盤後焦點仍在導致貼到底部導覽列下。
                          ? EdgeInsets.fromLTRB(6, 6, 6, math.max(6, safeBottom - keyboard))
                          : EdgeInsets.fromLTRB(16 * k, 10 * k, 16 * k, 10 * k),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Composer(
                            agent: targetAgent,
                            controller: _prompt,
                            focusNode: _promptFocus,
                            canInput: true,
                            blocked: '',
                            busy: _uploading,
                            working: false,
                            pending: false,
                            showAdd: false,
                            placeholder: teamComposerPlaceholder(
                              targetMember,
                              mentioned: targetInfo.mentioned,
                              summary: summary,
                            ),
                            inputLabel: '发给团队',
                            mentionItems: (query) => [
                              for (final member in matchMentionMembers(summary.members, query))
                                () {
                                  final primaryOff = isPrimaryLeaderOnVacation(member, summary);
                                  final dimmed = member.isOnVacation || primaryOff;
                                  return ComposerMentionItem(
                                    insert: member.displayName,
                                    label: member.displayName,
                                    title: member.displayName,
                                    hint: primaryOff ? '休假中' : (member.isOnVacation ? '休假' : memberStateLabel(member)),
                                    leading: Opacity(
                                      opacity: dimmed ? 0.55 : 1.0,
                                      child: TeamMemberAvatar(member: member, team: summary, size: 18 * cssPx(context)),
                                    ),
                                    afterTitle: TeamMemberStatusInline(
                                      member: member,
                                      quota: quota,
                                      interactive: false,
                                    ),
                                  );
                                }(),
                            ],
                            aside: targetInfo.mentioned && targetMember != null
                                ? isPrimaryLeaderOnVacation(targetMember, summary)
                                      ? TeamVacationMentionBanner(
                                          member: targetMember,
                                          message: teamPrimaryLeaderVacationMentionHint,
                                        )
                                      : targetMember.isOnVacation
                                      ? TeamVacationMentionBanner(member: targetMember)
                                      : null
                                : null,
                            lead: showTargetBadge
                                ? TeamTargetBadge(member: targetMember, mentioned: targetInfo.mentioned)
                                : null,
                            history: widget.space.composerHistory(_draftKey),
                            addons: _addons,
                            addonsInMenu: false,
                            onPasteFiles: _pasteFiles,
                            pillImage: _uploadBytes,
                            onBeforeSend: _beforeSend,
                            onAfterSend: _afterSend,
                            onSendStarted: _onSendStarted,
                            onSendSettled: _onSendSettled,
                            onSend: _send,
                            onInterrupt: () {},
                          ),
                          _statusRow(summary, project, dirSessionId, k),
                        ],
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

    final screen = NotchPage(
      bar: !mobile && widget.tabs != null ? 46 * k : 0,
      color: c.sessionBg,
      child: Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.tabs case final tabs?)
              WindowDragStack(
                child: switch (MainTopBarInset.of(context)) {
                  final inset when inset > 0 => Padding(
                    padding: EdgeInsets.only(left: inset),
                    child: tabs,
                  ),
                  _ => tabs,
                },
              ),
            _TeamTopBar(
              summary: summary,
              projectName: projectName,
              alerts: alerts,
              progress: progress,
              mobile: mobile,
              isWindowTop: mobile || widget.tabs == null,
              inspectorOpen: _inspectorOpen,
              waiting:
                  widget.waiting ??
                  waitingSessions(
                    widget.space.sessions,
                    teamIndex: teamSessionIndex(widget.space.sessions, widget.space.teams),
                  ).length,
              updates:
                  widget.updates ??
                  (mobile && widget.space.relay == null && widget.space.info != null
                      ? updateFeedOf(widget.space.api, backendId: widget.space.server.id)
                      : null),
              onMenu: widget.onMenu,
              onToggleInspector: () {
                if (mobile) {
                  unawaited(_openMobileInspector(summary));
                } else {
                  setState(() => _inspectorOpen = !_inspectorOpen);
                }
              },
              onManage: () => _ops.openManageSheet(summary),
              onJumpAction: () => _setFilter(TeamFeedFilter.action),
              onOpenVerify: widget.space.capabilities['teamVerify'] == true
                  ? () {
                      if (mobile) {
                        unawaited(_openMobileInspector(summary, initialTab: TeamInspectorTab.verify));
                      } else {
                        setState(() {
                          _inspectorTab = TeamInspectorTab.verify;
                          _inspectorOpen = true;
                        });
                        if (_controller.verify == null) unawaited(_controller.loadVerify());
                      }
                    }
                  : null,
            ),
            _TeamFilterBar(summary: summary, alerts: alerts, active: _filter, onSelect: _setFilter),
            if (_ops.canLeaderLeave && (summary.leaderVacation != null || summary.allRegularMembersOnVacation))
              Padding(
                padding: EdgeInsets.fromLTRB(mobile ? 12 : 18 * k, 8 * k, mobile ? 12 : 18 * k, 0),
                child: TeamLeaderLeaveBanner(
                  summary: summary,
                  termDetail: _controller.leaderTermDetail,
                  canLeaderLeave: _ops.canLeaderLeave,
                  onOpenReturn: isEffectiveLeaderSessionEnded(summary, sessions: widget.space.sessions)
                      ? null
                      : () => unawaited(_ops.openLeaderReturnSheet(summary)),
                  onOpenDetail: (termId) => unawaited(_ops.openLeaderHandoffDetail(termId)),
                  onOpenSession: widget.onOpenSession,
                ),
              ),
            if (leaderBanner != null)
              Padding(
                padding: EdgeInsets.fromLTRB(mobile ? 12 : 18 * k, 8 * k, mobile ? 12 : 18 * k, 0),
                child: TeamLeaderWatchdogBanner(
                  info: leaderBanner,
                  wakingLeader: leaderMember != null && _controller.wakingMembers.contains(leaderMember.sessionId),
                  onWakeLeader: leaderMember != null ? () => unawaited(_ops.wakeMember(leaderMember)) : null,
                  onInspectMembers: () {
                    if (mobile) {
                      unawaited(_openMobileInspector(summary, initialTab: TeamInspectorTab.members));
                    } else {
                      setState(() {
                        _inspectorTab = TeamInspectorTab.members;
                        _inspectorOpen = true;
                      });
                    }
                  },
                  onInspectQueue:
                      leaderMember != null && !leaderMember.isStandby && !leaderMember.sessionId.startsWith('pending:')
                      ? () => widget.onOpenSession(leaderMember.sessionId)
                      : null,
                ),
              ),
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: LayoutBuilder(builder: (context, box) => buildStage(context, box.maxWidth))),
                  if (_inspectorOpen && !mobile)
                    _inspector(
                      summary,
                      quota: quota,
                      onClose: () => setState(() => _inspectorOpen = false),
                      onOpenSession: widget.onOpenSession,
                      onWakeMember: (member, {openAfter = false}) =>
                          unawaited(_ops.wakeMember(member, openAfter: openAfter)),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return SessionDrop(
      enabled: _tickerEnabled,
      top: !mobile && widget.tabs != null ? 46 * k : 0,
      onFiles: _dropFiles,
      child: screen,
    );
  }
}

class _TeamTopBar extends StatelessWidget {
  const _TeamTopBar({
    required this.summary,
    required this.projectName,
    required this.alerts,
    required this.progress,
    required this.mobile,
    this.isWindowTop = false,
    required this.inspectorOpen,
    required this.onToggleInspector,
    required this.onManage,
    required this.onJumpAction,
    this.onOpenVerify,
    this.onMenu,
    this.waiting = 0,
    this.updates,
  });

  final TeamSummary summary;
  final String projectName;

  /// 「待处理」的數目（跟篩選的清單一致，見 logic/team.dart 的 teamActionCount）。
  final int alerts;

  /// 「任务 x/y」：不算已取消的任務（teamTaskProgress）。
  final ({int done, int total}) progress;
  final bool mobile;
  final bool isWindowTop;
  final bool inspectorOpen;
  final VoidCallback onToggleInspector;
  final VoidCallback onManage;
  final VoidCallback onJumpAction;

  /// 點「验证 N 项进行中」打開「验证」分頁；後端沒有驗證佇列時是 null，不放。
  final VoidCallback? onOpenVerify;
  final VoidCallback? onMenu;
  final int waiting;
  final UpdateFeed? updates;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final st = summary.stats;
    // 手機上的圖示鍵觸控範圍 44 見方，上下的留白跟著縮，頂欄的高不變。
    final hit = mobile ? 44.0 : null;
    final edge = mobile ? 0.0 : 8 * k;
    final leftInset = isWindowTop ? MainTopBarInset.of(context) : 0.0;
    final baseLeft = mobile ? 2.0 : 16 * k;
    final leftPad = leftInset > 0 ? (mobile ? math.max(baseLeft, leftInset) : leftInset + 8 * k) : baseLeft;
    final row = Padding(
      padding: EdgeInsets.fromLTRB(
        leftPad,
        mobile ? MediaQuery.paddingOf(context).top : 8 * k,
        mobile ? 2 : 14 * k,
        edge,
      ),
      child: Row(
        spacing: mobile ? 4 : 8 * k,
        children: [
          if (mobile && onMenu != null)
            MenuButton(icon: TapIcon.menu, waiting: waiting, updates: updates, onTap: onMenu!)
          else if (mobile)
            const SizedBox(width: 6),
          IgnorePointer(
            ignoring: isWindowTop && WindowChrome.isMacOS,
            child: TapIconView(TapIcon.messagesSquare, size: 16, color: c.brand),
          ),
          Expanded(
            child: Row(
              spacing: mobile ? 4 : 8 * k,
              children: [
                Flexible(
                  child: IgnorePointer(
                    ignoring: isWindowTop && WindowChrome.isMacOS,
                    child: Text(
                      summary.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(13.5, height: 19.0, weight: FontWeight.w600, color: c.fg),
                    ),
                  ),
                ),
                if (!mobile) ...[
                  Container(
                    padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1.5 * k),
                    decoration: BoxDecoration(
                      color: c.surface,
                      border: Border.all(color: c.border, width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                    ),
                    child: Text(projectName, style: TapText.mono(10.5, height: 15.0, color: c.fg2)),
                  ),
                  Text(
                    '${st.runningMembers} 人工作中 · 任务 ${progress.done}/${progress.total}',
                    style: TapText.sans(11.6, height: 17.0, color: c.mutedFg),
                  ),
                ],
                if (verifySummaryText(st) case final verifying? when onOpenVerify != null)
                  TeamTap(
                    label: verifying,
                    onTap: onOpenVerify,
                    radius: TapSizes.radiusSm * k,
                    child: Container(
                      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 2 * k),
                      decoration: BoxDecoration(
                        color: c.brandSoft,
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      child: Text(
                        mobile ? '验证 ${st.verifyRunning + st.verifyQueued}' : verifying,
                        style: TapText.sans(11.0, height: 15.5, weight: FontWeight.w600, color: c.brand),
                      ),
                    ),
                  ),
                if (alerts > 0)
                  TeamTap(
                    label: '$alerts 项待处理',
                    onTap: onJumpAction,
                    radius: TapSizes.radiusSm * k,
                    child: Container(
                      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 2 * k),
                      decoration: BoxDecoration(
                        color: mix(c.warning, 0.14, c.bg),
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      child: Text(
                        mobile ? '$alerts 待处理' : '$alerts 项待处理',
                        style: TapText.sans(11.0, height: 15.5, weight: FontWeight.w600, color: c.warning),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          TeamTap(
            label: '团队设置',
            onTap: onManage,
            minSize: hit,
            radius: TapSizes.radiusSm * k,
            child: Padding(
              padding: EdgeInsets.all(5 * k),
              child: TapIconView(TapIcon.slidersHorizontal, size: 15, color: c.fg2),
            ),
          ),
          TeamTap(
            label: '切换检查器',
            onTap: onToggleInspector,
            minSize: hit,
            selected: mobile ? null : inspectorOpen,
            radius: TapSizes.radiusSm * k,
            child: Container(
              padding: EdgeInsets.all(5 * k),
              decoration: BoxDecoration(
                color: !mobile && inspectorOpen ? c.brandSoft : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: TapIconView(TapIcon.panelRight, size: 15, color: !mobile && inspectorOpen ? c.brand : c.fg2),
            ),
          ),
        ],
      ),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: c.bg,
        border: Border(
          bottom: BorderSide(color: c.border, width: k),
        ),
      ),
      child: isWindowTop ? WindowDragStack(child: row) : row,
    );
  }
}

class _TeamFilterBar extends StatelessWidget {
  const _TeamFilterBar({required this.summary, required this.alerts, required this.active, required this.onSelect});

  final TeamSummary summary;

  /// 「待处理」的數目（跟頁頂一致）。
  final int alerts;
  final TeamFeedFilter active;
  final ValueChanged<TeamFeedFilter> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    Widget pill(String label, TeamFeedFilter filter, {bool warn = false, TeamMember? member}) {
      final selected = active == filter;
      return TeamTap(
        label: label,
        onTap: () => onSelect(filter),
        selected: selected,
        radius: TapSizes.radiusPill,
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 4 * k),
          decoration: BoxDecoration(
            color: selected
                ? c.brandSoft
                : warn
                ? mix(c.warning, 0.12, c.bg)
                : c.bg,
            border: Border.all(
              color: selected
                  ? mix(c.brand, 0.35, c.border)
                  : warn
                  ? mix(c.warning, 0.4, c.border)
                  : c.border,
              width: k,
            ),
            borderRadius: BorderRadius.circular(TapSizes.radiusPill),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 5 * k,
            children: [
              // 14 以下放不下頭像方塊：CLI 圖示照舊，名稱前加成員色圓點。
              if (member != null) ...[
                AgentIcon(member.agent, size: 12),
                MemberColorDot(size: 6 * k, color: teamMemberColor(context, member, summary)),
              ],
              Text(
                label,
                style: TapText.sans(
                  11.2,
                  height: 15.5,
                  weight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected
                      ? c.brand
                      : warn
                      ? c.warning
                      : c.fg2,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Container(
      height: 38 * k,
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(
          bottom: BorderSide(color: c.border, width: k),
        ),
      ),
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 6 * k),
        children: [
          pill('全部动态', TeamFeedFilter.all),
          SizedBox(width: 6 * k),
          pill(alerts > 0 ? '待处理 ($alerts)' : '待处理', TeamFeedFilter.action, warn: alerts > 0),
          SizedBox(width: 6 * k),
          pill('仅看结论与分派', TeamFeedFilter.summary),
          Container(
            width: k,
            height: 14 * k,
            margin: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
            color: c.border,
          ),
          for (final member in summary.activeMembers) ...[
            pill(member.displayName, TeamFeedFilter.member(member.sessionId), member: member),
            SizedBox(width: 6 * k),
          ],
        ],
      ),
    );
  }
}
