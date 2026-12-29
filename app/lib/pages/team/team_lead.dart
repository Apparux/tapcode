// 團隊模式的統籌會話頁：團隊頁共用統籌的會話頁版面，在狀態列補上團隊狀態並將成員工作呈現為可展開的小卡片。
// 團隊頁就是統籌那個會話的 SessionScreen，帶著 [TeamLeadSetup]；這個檔案的 [TeamLead] 拿著團隊的資料（TeamController）與
// 動作（TeamOps），交給會話頁：
// - 「团队动态」的每一列（[TeamLead.inserts]，排法在 logic/team_chat.dart、元件在 team_chat.dart）；
// - 統籌收到的訊息前面接上的團隊說明與通知怎麼畫（[TeamLead.userItem]）；
// - 對話最下面還沒處理的成員審批與暫停任務（[TeamLead.pending]，跟統籌自己的「在等你」卡一起）；
// - 輸入卡的收件人、@ 成員清單、插件、上傳引用與送出（一般訊息經團隊的發送接口，`/` 命令照舊給統籌的 CLI）；
// - 對話分成「对话」與「团队动态」兩個分頁（[TeamLead.tab]、[TeamLead.rounds]）：「对话」是統籌的每一輪，自動
//   送來的通知在那裡只寫一行小字；「团队动态」是群聊樣式的成員往來。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../api/models.dart' show CliState, Session;
import '../../cli/index.dart' show cliOf;
import '../../logic/approval_flow.dart' show WaitGrace;
import '../../logic/limits.dart' show Pace, pacesOf;
import '../../logic/mention.dart' show mentionMatches;
import '../../logic/team.dart';
import '../../logic/team_chat.dart';
import '../../logic/team_dashboard.dart' show DashboardTab;
import '../../logic/team_flow.dart' show FlowWait, teamFlowSupported;
import '../../logic/team_flow_diagram.dart';
import '../../logic/team_timeline.dart' show TeamFlowMode, TimelineWait, teamFlowModeFromName, teamTimelineSupported;
import '../../logic/team_member_detail.dart' show teamMemberSeatKey;
import '../../logic/team_pending.dart';
import '../../logic/team_pill.dart';
import '../../logic/team_session.dart';
import '../../logic/transcript.dart' show Item, MessageOrigin, UserItem;
import '../../logic/worktree.dart' show sessionWorkPath;
import '../../plugins/composer_addons.dart';
import '../../state/prefs.dart';
import '../../state/team_dashboard.dart';
import '../../state/team_flow.dart';
import '../../state/team_flow_diagram.dart';
import '../../state/team_timeline.dart';
import '../../state/teams.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/context_menu.dart' show MenuEntry, showContextMenu;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/outset.dart' show Outset, chatOutset;
import '../../ui/toast.dart';
import '../../ui/ui_scale.dart';
import '../../widgets/team_system_message.dart' show buildTeamSystemUserView;
import '../session/composer.dart' show ComposerMentionItem;
import '../session/conversation.dart' show ChatInsert, ChatUserView, chatLatest;
import 'team_approval_card.dart';
import 'team_bubble.dart' show TeamTaskRecoveryRow;
import 'team_chat.dart';
import 'team_inspector.dart';
import 'team_leader_leave_sheet.dart';
import 'team_member_detail.dart' show debugVacationNowMs, debugVacationUtcOffset;
import 'team_member_process.dart';
import 'team_member_status.dart';
import 'team_notice.dart';
import 'team_ops.dart';
import 'team_pending_bar.dart';
import 'team_watchdog.dart';
import 'member_cli_scope.dart' show TeamMemberCliScope;

/// 讓團隊子元件（分頁列、通知卡、檢查器、驗證與面板）在不更動會話頁介面的前提下安全存取目前 [TeamLead]。
/// 脫離統籌會話（例如獨立元件測試）時 [maybeOf] 回傳 null，各元件照原本降級運作。
class TeamLeadScope extends InheritedNotifier<TeamLead> {
  const TeamLeadScope({super.key, required TeamLead lead, required super.child}) : super(notifier: lead);

  /// 訂閱 [TeamLead] 變更（僅用於需要隨狀態主動重畫的分頁列等輕量元件）。
  static TeamLead? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TeamLeadScope>()?.notifier;

  /// 只取參考、不建立相依訂閱（供點擊回呼使用，避免高頻推送穿透節流並觸發整頁重建）。
  static TeamLead? read(BuildContext context) => context.getInheritedWidgetOfExactType<TeamLeadScope>()?.notifier;
}

/// 工作區交給統籌會話頁的團隊設定：這個會話是哪個團隊的統籌。
class TeamLeadSetup {
  const TeamLeadSetup({required this.teamId, required this.onOpenSession, required this.onArchived, this.plugins});

  final String teamId;

  /// 進入成員的完整會話。
  final ValueChanged<String> onOpenSession;

  /// 團隊歸檔之後（工作區離開這個團隊）。
  final VoidCallback onArchived;

  /// 測試用的插件（沒給時照 [composerPlugins]）。
  final List<ComposerPlugin>? plugins;
}

/// 團隊模式的資料與畫法（會話頁建一份、收起時收掉）。
class TeamLead extends ChangeNotifier with WidgetsBindingObserver {
  TeamLead({
    required this.space,
    required this.setup,
    required this.draft,
    required this.focus,
    required BuildContext Function() contextOf,
    required this.onMissing,
    required this.reveal,
    required this.openInspector,
    this.onOpenFile,
    this.controlContext,
    this.prefs,
    String? screenSessionId,
    bool visible = true,
  }) : _contextOf = contextOf,
       _screenSessionId = (screenSessionId != null && screenSessionId.isNotEmpty) ? screenSessionId : null {
    _visible = visible;
    _flowMode = teamFlowModeFromName(prefs?.teamFlowMode(setup.teamId, serverId: space.server.id));
    final savedTab = leaderTabFromName(prefs?.teamLeaderTab(setup.teamId));
    if (savedTab != null && (savedTab != LeaderTab.dashboard || canDashboard)) {
      _tab = savedTab;
      if (_tab == LeaderTab.chat || _tab == LeaderTab.team) {
        _conversationTab = _tab;
      }
    }
    WidgetsBinding.instance.addObserver(this);
    controller = TeamController(space: space, teamId: setup.teamId)..addListener(_onControllerUpdated);
    ops = TeamOps(
      controller: controller,
      space: space,
      contextOf: contextOf,
      onOpenSession: setup.onOpenSession,
      onArchived: setup.onArchived,
      onMissing: onMissing,
      plugins: setup.plugins,
      controlContext: controlContext,
    );
    space.addListener(_onSpaceUpdated);
    space.quota.addListener(notifyListeners);
    draft.addListener(_onDraftChanged);
    _syncLocalWaitGrace(clock.now().millisecondsSinceEpoch);
    _lastSpaceWaitingFp = _memberWaitingFingerprint();
    _syncWatchdogTimer();
  }

  final ServerSpace space;
  final TeamLeadSetup setup;

  /// 會話頁的輸入框（收件人照它的字決定）。
  final TextEditingController draft;
  final FocusNode focus;
  final BuildContext Function() _contextOf;
  final ValueChanged<String> onMissing;

  /// 跳到對話裡的一項（`insert:<卡片的鍵>`）。
  final ValueChanged<String> reveal;

  /// 打開「团队」的哪一段（電腦是右側欄的「团队」分頁，手機推入那一頁）；`verifyJob` 是要展開的驗證。
  final void Function(TeamInspectorTab tab, {String? verifyJob}) openInspector;

  /// 點擊通知原文裡的檔案路徑時打開檔案預覽（能唯一歸屬成員時附帶成員 `sessionId` 以解析獨立工作樹路徑）。
  final void Function(String path, {String? sessionId})? onOpenFile;

  /// 取得目前統籌會話的輸入權憑證（`page`、`ownerKey`），供統籌休假接口使用。
  final LeaderControlContext? controlContext;

  /// 裝置偏好：記住上次停留的統籌分頁與流程展開／密度設定（可選）。
  final Prefs? prefs;

  /// 目前畫面正在展示的會話 ID（由 SessionScreen 傳入；空值時退回連結中的統籌會話）。
  final String? _screenSessionId;

  late final TeamController controller;
  late final TeamOps ops;

  String get teamId => setup.teamId;

  /// 成員的上下文與額度圖示要的那一層（[TeamMemberQuotaScope]：照這台伺服器的 Api 讀 CPA 帳號池，不新增查詢、不帶
  /// refresh）。會話頁整頁包一層；推入的另一頁（成員的過程、手機的右側欄）各自再包。
  /// 團隊頁面共用的範圍：成員的上下文與額度圖示（[TeamMemberQuotaScope]）、成員會話這一刻的 CLI 狀態（[TeamMemberCliScope]，
  /// 重新連線時成員狀態寫第幾次；自己聽會話清單，推入的頁面（手機的右側欄）也跟著更新），以及 [TeamLeadScope] 與對話捲動監聽。
  Widget scope(Widget child) => TeamLeadScope(
    lead: this,
    child: TeamMemberQuotaScope(
      api: space.api,
      space: space,
      child: ListenableBuilder(
        listenable: space,
        builder: (context, inner) => TeamMemberCliScope(
          sessions: space.sessions,
          child: NotificationListener<ScrollNotification>(onNotification: _handleScrollNotification, child: inner!),
        ),
        child: child,
      ),
    ),
  );

  /// 「对话」分頁是否已往上捲離底部（用於頂部浮出 32px 折疊態待處理條，讓使用者不切分頁即可就地審批）。
  var _chatScrolledAway = false;
  var _scrollNotifyQueued = false;

  bool _handleScrollNotification(ScrollNotification notification) {
    if (_disposed || _tab != LeaderTab.chat) return false;
    // 主對話 ListView 為 reverse: true（axisDirection == AxisDirection.up），以此精確區分其他正常向下捲動區。
    if (notification.metrics.axisDirection != AxisDirection.up) return false;
    final away = notification.metrics.pixels > 80.0;
    if (away == _chatScrolledAway) return false;
    _chatScrolledAway = away;
    if (!_scrollNotifyQueued) {
      _scrollNotifyQueued = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollNotifyQueued = false;
        if (!_disposed) notifyListeners();
      });
    }
    return false;
  }

  TeamSummary? get summary => controller.summary;

  /// 目前實際當值的統籌成員（交接凍結無當值時退回連結中的會話，以供頂欄與狀態顯示）。
  TeamMember? get leader => summary?.effectiveLeader ?? summary?.connectedLeaderMember;

  /// 畫面上實際正在顯示的那一個會話 ID（僅排除這一席自己的審批／回覆；交接中畫面外另一席仍照成員卡呈現）。
  String? get screenSessionId => _screenSessionId ?? leader?.sessionId;
  Map<String, TeamTask> get tasks => {for (final task in controller.tasks) task.id: task};
  List<Pace> get quota => pacesOf(space.quota.value);
  bool get canCancel => teamCancelSupported(space.capabilities, controller.tasks, controller.events);
  bool get canWatchdog => teamWatchdogSupported(space.capabilities);
  bool get canLeaderLeave => teamLeaderLeaveSupported(space.capabilities);

  bool get checksLeaderControl => teamLeaderControlSupported(space.capabilities);

  Timer? _watchdogTimer;
  Duration? _watchdogTick;
  Timer? _localWaitGraceTimer;
  var _visible = true;
  var _inBackground = isWatchdogLifecycleBackground();

  /// 本機第一次看到成員進入「無後端 `waitGraceSince` 終端等待」的時間（毫秒），用以套用 3 秒寬限而不受時鐘偏差影響。
  final Map<String, int> _localWaitFirstSeen = <String, int>{};

  /// 上一次處理 [space] 通知時的成員等待摘要指紋；未變動時略過通知，避免每 50ms 終端輸出都觸發整頁重算。
  String _lastSpaceWaitingFp = '';

  /// 待處理快取失效版本號（控制器變更、等待指紋變更或寬限期滿時遞增）。
  int _pendingEpoch = 0;
  (TeamSummary?, bool, List<TeamEvent>, List<TeamTask>, List<Session>, String?, bool, int, int)? _pendingCacheKey;
  List<TeamPendingItem> _pendingCache = const [];

  /// 會話頁切換可見性時同步：不可見（例如切到其他會話進了 Offstage）或 App 在背景時暫停看守計時器。
  void setVisible(bool next) {
    if (_visible == next) return;
    _visible = next;
    _syncWatchdogTimer();
    _syncDashboard();
    if (_visible && !_inBackground && canWatchdog) {
      notifyListeners();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nextBg = isWatchdogLifecycleBackground(state);
    if (nextBg == _inBackground) return;
    _inBackground = nextBg;
    _syncWatchdogTimer();
    _syncDashboard();
    if (!nextBg && _visible && canWatchdog) {
      notifyListeners();
    }
  }

  void _onControllerUpdated() {
    _pendingEpoch++;
    _syncLocalWaitGrace(clock.now().millisecondsSinceEpoch);
    _lastSpaceWaitingFp = _memberWaitingFingerprint();
    _syncWatchdogTimer();
    _syncPillVerify();
    if (summary case final team?) {
      _dashboard?.noteTeam(lastSeq: team.lastSeq, revision: team.revision);
      _flow?.noteTeam(lastSeq: team.lastSeq, revision: team.revision);
      _flowDiagram?.noteTeam(lastSeq: team.lastSeq, revision: team.revision);
      _timeline?.noteTeam(lastSeq: team.lastSeq, revision: team.revision);
    }
    if (_pendingMember case final sid? when controller.loaded) {
      _pendingMember = null;
      scheduleMicrotask(() => showPendingMember(sid));
    }
    if (_pendingOutsideLocate && controller.loaded) {
      _pendingOutsideLocate = false;
      scheduleMicrotask(_locateOutsideFlowPending);
    }
    notifyListeners();
  }

  /// 產生團隊成員等待／啟動／工作目錄與關鍵能力旗標的輕量指紋，用於過濾與待處理無關的高頻 `space` 通知。
  String _memberWaitingFingerprint() {
    final team = summary;
    final buf = StringBuffer()
      ..write(canWatchdog ? '1' : '0')
      ..write(canCancel ? '1' : '0')
      ..write(canDashboard ? '1' : '0')
      ..write(canTimeline ? '1' : '0')
      ..write(canFlowDiagram ? '1' : '0')
      ..write(canFlowGates ? '1' : '0')
      ..write(canLeaderLeave ? '1' : '0');
    if (team == null) return buf.toString();
    final screenSid = screenSessionId;
    final byId = <String, Session>{for (final s in space.sessions) s.id: s};
    for (final m in team.activeMembers) {
      final sid = m.sessionId;
      if (sid.isEmpty || sid.startsWith('pending:') || sid == screenSid) continue;
      final s = byId[sid];
      if (s == null) {
        buf.write('|$sid:-');
        continue;
      }
      final cli = s.cli;
      final ap = s.approval;
      buf
        ..write('|$sid:${s.status}:${ap?.id ?? ''}:${ap?.at ?? 0}')
        ..write(':${cli?.state ?? ''}:${cli?.prompt ?? ''}:${cli?.since ?? 0}')
        ..write(':${cli?.waitGraceSince ?? 0}:${cli?.screenApprovals == true ? 1 : 0}')
        ..write(':${s.worktree?.path ?? ''}:${s.directory ?? ''}');
    }
    return buf.toString();
  }

  /// 更新「無後端 `waitGraceSince` 終端等待」的本機首見時間表，並於最早寬限到期時排程一次重評。
  void _syncLocalWaitGrace(int nowMs) {
    final team = summary;
    if (team == null) {
      _localWaitFirstSeen.clear();
      _localWaitGraceTimer?.cancel();
      _localWaitGraceTimer = null;
      return;
    }
    final screenSid = screenSessionId;
    final byId = <String, Session>{for (final s in space.sessions) s.id: s};
    final activeCandidates = <String>{};
    int? earliestRemainingMs;
    final limitMs = WaitGrace.limit.inMilliseconds;
    for (final m in team.activeMembers) {
      final sid = m.sessionId;
      if (sid.isEmpty || sid.startsWith('pending:') || sid == screenSid) continue;
      final s = byId[sid];
      if (s != null && isLocalWaitGraceCandidate(s)) {
        activeCandidates.add(sid);
        final firstSeen = _localWaitFirstSeen.putIfAbsent(sid, () => nowMs);
        final remaining = limitMs - (nowMs - firstSeen);
        if (remaining > 0 && (earliestRemainingMs == null || remaining < earliestRemainingMs)) {
          earliestRemainingMs = remaining;
        }
      }
    }
    _localWaitFirstSeen.removeWhere((sid, _) => !activeCandidates.contains(sid));
    _localWaitGraceTimer?.cancel();
    _localWaitGraceTimer = null;
    if (earliestRemainingMs != null && !_disposed) {
      _localWaitGraceTimer = Timer(Duration(milliseconds: earliestRemainingMs + 20), () {
        _localWaitGraceTimer = null;
        if (_disposed) return;
        _pendingEpoch++;
        _syncLocalWaitGrace(clock.now().millisecondsSinceEpoch);
        _syncWatchdogTimer();
        notifyListeners();
      });
    }
  }

  void _onSpaceUpdated() {
    if (_disposed) return;
    _flow?.setSupported(canFlow);
    _flow?.noteLink(space.link);
    _flowDiagram?.setCapabilities(diagramSupported: canFlowDiagram, gatesSupported: canFlowGates);
    _flowDiagram?.noteLink(space.link);
    _timeline?.setSupported(canTimeline);
    _timeline?.noteLink(space.link);
    _syncLocalWaitGrace(clock.now().millisecondsSinceEpoch);
    final fp = _memberWaitingFingerprint();
    if (fp == _lastSpaceWaitingFp) return;
    _lastSpaceWaitingFp = fp;
    _pendingEpoch++;
    _syncWatchdogTimer();
    notifyListeners();
  }

  Duration? _desiredWatchdogTick() {
    if (!_visible || _inBackground) return null;
    final team = summary;
    if (team == null) return null;
    Duration? wanted;
    if (canWatchdog) {
      final wd = team.watchdog;
      if (wd != null && wd.pendingLeaderNotices > 0 && (wd.leaderBlockReason?.isNotEmpty ?? false)) {
        if (wd.leaderBlockReason == 'busy' && wd.oldestPendingAt != null && wd.oldestPendingAt! > 0) {
          final waited = clock.now().millisecondsSinceEpoch - wd.oldestPendingAt!;
          if (waited < 10000) return const Duration(seconds: 2);
        }
        if (wd.oldestPendingAt != null && wd.oldestPendingAt! > 0) {
          wanted = const Duration(seconds: 15);
        }
      }
      if (wanted == null) {
        for (final member in team.members) {
          final kind = member.attention?.kind;
          if (kind == 'noProgress' || kind == 'notStarted') {
            wanted = const Duration(seconds: 15);
            break;
          }
        }
      }
      if (wanted == null) {
        for (final att in unresolvedWatchdogAttentions(controller.events, tasks, watchdogEnabled: true)) {
          if (att.kind == 'noProgress' || att.kind == 'notStarted') {
            wanted = const Duration(seconds: 15);
            break;
          }
        }
      }
    }
    if (wanted != null) return wanted;
    // 有成員待處理時每 30 秒更新置頂提醒的等待時長與寬限期判斷。
    if (pendingItems().isNotEmpty) return const Duration(seconds: 30);
    // 「团队动态」裡工作中的那幾行寫已進行幾分鐘。
    if (_tab == LeaderTab.team && team.members.any((member) => member.isRunning)) return const Duration(seconds: 30);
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
        if (!_visible || _inBackground) return;
        notifyListeners();
      });
    }
  }

  var _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _watchdogTimer?.cancel();
    _localWaitGraceTimer?.cancel();
    draft.removeListener(_onDraftChanged);
    space.removeListener(_onSpaceUpdated);
    space.quota.removeListener(notifyListeners);
    controller
      ..removeListener(_onControllerUpdated)
      ..dispose();
    _dashboard?.dispose();
    dashboardScroll.dispose();
    _flow?.dispose();
    _flowDiagram
      ?..removeListener(notifyListeners)
      ..dispose();
    _timeline?.dispose();
    flowScroll.dispose();
    chatFolds.dispose();
    _dropAddons();
    super.dispose();
  }

  // ── 排版（事件、任務、摘要沒變時不重算） ──

  (List<TeamEvent>, List<TeamTask>, TeamSummary?, bool, String?)? _laidFor;
  TeamSessionLayout _layout = (cards: const [], loose: const []);

  TeamSessionLayout get layout {
    final watchdogOn = canWatchdog;
    final screenSid = screenSessionId;
    final key = (controller.events, controller.tasks, summary, watchdogOn, screenSid);
    final last = _laidFor;
    if (last != null &&
        identical(last.$1, key.$1) &&
        identical(last.$2, key.$2) &&
        identical(last.$3, key.$3) &&
        last.$4 == key.$4 &&
        last.$5 == key.$5) {
      return _layout;
    }
    _laidFor = key;
    final team = summary;
    _layout = team == null
        ? (cards: const [], loose: const [])
        : teamSessionLayout(controller.events, tasks, team, watchdogEnabled: watchdogOn, screenSessionId: screenSid);
    return _layout;
  }

  /// 那位成員在對話裡最新的一張卡片（沒有時是 null）。
  TeamWorkCard? latestCard(String sessionId) => layout.cards.where((card) => card.sessionId == sessionId).lastOrNull;

  /// 統一的成員主區點擊規則：聚焦或前往該成員視圖（不自動喚醒未啟動成員）。
  /// - 目前當值統籌：回到「对话」最新；
  /// - 其他已啟動的統籌席位（休假中的原統籌、已卸任代理）：進入其會話；
  /// - 一般成員：有工作卡片時切到「团队动态」定位到最新一張，否則已啟動時打開成員過程頁，未啟動時提示。
  void locate(TeamMember member) {
    if (member.sessionId == leader?.sessionId || member.sessionId == screenSessionId) {
      show(chatLatest, tab: LeaderTab.chat);
      return;
    }
    if (member.isLeadershipSeat && !member.isStandby && !member.sessionId.startsWith('pending:')) {
      setup.onOpenSession(member.sessionId);
      return;
    }
    final card = latestCard(member.sessionId);
    if (card != null) {
      show('insert:${card.key}', tab: LeaderTab.team);
      return;
    }
    if (!member.isStandby && !member.sessionId.startsWith('pending:')) {
      openProcess(member);
      return;
    }
    final context = _contextOf();
    if (context.mounted) showToast(context, '本对话中暂无「${member.displayName}」的工作卡片');
  }

  /// 從「团队现场」等處點成員設定入口時，打開檢查器「成员」分頁並直接進入該成員詳情。
  ({String sessionId, String seatKey, int nonce})? _detailTarget;
  var _detailNonce = 0;

  void openMemberDetail(TeamMember member) {
    if (_disposed) return;
    _detailTarget = (
      sessionId: member.sessionId,
      seatKey: teamMemberSeatKey(member, summary: summary),
      nonce: ++_detailNonce,
    );
    openInspector(TeamInspectorTab.members);
    notifyListeners();
  }

  /// 打開成員的過程（有卡片時捲到那張卡的開始）；還沒啟動的成員沒有會話，不打開。
  void openProcess(TeamMember member, [TeamWorkCard? card]) {
    if (member.isStandby || member.sessionId.startsWith('pending:')) return;
    final context = _contextOf();
    if (!context.mounted) return;
    final started = [
      for (final item in summary?.activeMembers ?? const <TeamMember>[])
        if (!item.isStandby && !item.sessionId.startsWith('pending:') && item.sessionId != screenSessionId) item,
    ];
    unawaited(
      openTeamMemberProcess(
        context,
        space: space,
        member: member,
        card: card ?? latestCard(member.sessionId),
        quota: quota,
        members: started,
        cardOf: (item) => latestCard(item.sessionId),
        onMention: (item) => mentionMember(item, taskCode: item.taskCode),
        onStopTask: (taskId) => unawaited(ops.stopTask(taskId)),
        onOpenPending: (item) => showPendingMember(item.sessionId),
        onOpenSession: setup.onOpenSession,
        onMissing: onMissing,
      ),
    );
  }

  // ── 分頁：「对话」是你和統籌的問答與統籌處理通知的每一輪，「团队动态」是自動送出的通知卡片、成員
  // 卡片與團隊事件。 ──

  LeaderTab _tab = LeaderTab.chat;

  /// 現在看的分頁（打開團隊頁時是「对话」）。
  LeaderTab get tab => _tab;

  /// 對話用哪一份（「对话」或「团队动态」）：看「流程」或「面板」時是切過去之前那一份，對話留在原本的捲動位置（3.1）。
  LeaderTab _conversationTab = LeaderTab.chat;
  LeaderTab get conversationTab => (_tab == LeaderTab.dashboard || _tab == LeaderTab.flow) ? _conversationTab : _tab;

  void showTab(LeaderTab next) {
    if (_disposed || _tab == next) return;
    if (next == LeaderTab.dashboard && !canDashboard) return;
    if (_tab != LeaderTab.dashboard && _tab != LeaderTab.flow) _conversationTab = _tab;
    _tab = next;
    prefs?.setTeamLeaderTab(teamId, next.name);
    if (next != LeaderTab.chat) _chatScrolledAway = false;
    _syncWatchdogTimer();
    notifyListeners();
  }

  // ── 團隊工作膠囊：統籌停下時，工作膠囊的位置寫團隊正在發生的事。 ──

  /// 膠囊寫什麼；團隊沒有活動時是 null。整合中的批次照驗證清單算通過了幾項（[_syncPillVerify] 讀）。
  TeamPillState? get pillState => switch (summary) {
    final team? => teamPillState(team, verify: controller.verify),
    null => null,
  };

  /// 有整合中的批次、還沒讀過驗證清單時讀一次；之後由 TeamController 依驗證事件或摘要的驗證更新序號重讀，不另外輪詢。讀失敗的不重試
  /// （下次打開統籌頁再讀），沒有整合中的批次時不讀。
  void _syncPillVerify() {
    final team = summary;
    if (team == null) return;
    // 有整合中的批次時，驗證事件與沿用結果的摘要更新都觸發重讀。
    controller.watchVerify = teamPillNeedsVerify(team);
    // 整合中的批次有變（改成整合中、改標題、換一批）時記下來：上一次讀失敗的，趁這時再讀一次，不只等驗證事件。
    final batches = [
      for (final batch in team.openBatches)
        if (batch.integrating) '${batch.id}:${batch.updatedAt}:${batch.integratingAt}',
    ].join(',');
    final changed = batches != _pillBatches;
    _pillBatches = batches;
    if (!controller.watchVerify || controller.verify != null || controller.loadingVerify) return;
    if (controller.verifyError != null && !changed) return;
    // 不在 TeamController 通知的途中再發通知。
    scheduleMicrotask(() {
      if (controller.verify == null && !controller.loadingVerify) unawaited(controller.loadVerify());
    });
  }

  /// 上一次看到的整合中批次（編號、更新時間、整合時刻），見 [_syncPillVerify]。
  String? _pillBatches;

  /// 沒有面板時點膠囊打開團隊的驗證（有整合中的批次或驗證在跑）還是任務。
  bool get _teamWorkVerify {
    final team = summary;
    return team != null && (teamPillNeedsVerify(team) || team.stats.verifyRunning + team.stats.verifyQueued > 0);
  }

  /// 依批次當前階段決定點擊團隊工作膠囊應直達的檢查器分頁（null 表示開面板概覽或任務）。
  TeamInspectorTab? _teamWorkDirectTab() {
    final state = pillState;
    if (state == null) return null;
    final canVerify = space.capabilities['teamVerify'] == true;
    final phase = state.phase;
    if (canVerify &&
        (phase == TeamBatchPhase.failed ||
            phase == TeamBatchPhase.interrupted ||
            phase == TeamBatchPhase.verifying ||
            (phase == null && state.verifying > 0))) {
      return TeamInspectorTab.verify;
    }
    if (phase == TeamBatchPhase.ready) return TeamInspectorTab.changes;
    return null;
  }

  String? _teamWorkVerifyJobId() {
    final jobs = controller.verify?.jobs;
    if (jobs == null || jobs.isEmpty) return null;
    for (final job in jobs) {
      if (job.failed || job.status == 'interrupted') return job.jobId;
    }
    return null;
  }

  /// 點膠囊會去哪裡（讀屏念，照實際的去向寫）。
  String get teamWorkHint => switch (_teamWorkDirectTab()) {
    TeamInspectorTab.verify => '打开团队的验证',
    TeamInspectorTab.changes => '打开分支改动',
    _ =>
      canFlowDiagram
          ? '打开需求进度'
          : canDashboard
          ? '打开面板概览'
          : _teamWorkVerify
          ? '打开团队的验证'
          : '打开团队的任务',
  };

  /// 點膠囊依階段智能直達：验证未通过／中断／验证中直开「验证」，待合入直开「分支改动」，其餘在三頁制下開「需求」、舊版開「面板 → 概览」。
  void openTeamWork() {
    switch (_teamWorkDirectTab()) {
      case TeamInspectorTab.verify:
        openInspector(TeamInspectorTab.verify, verifyJob: _teamWorkVerifyJobId());
        return;
      case TeamInspectorTab.changes:
        openInspector(TeamInspectorTab.changes);
        return;
      case _:
        break;
    }
    if (canFlowDiagram) {
      setFlowMode(TeamFlowMode.byRequirement);
      showTab(LeaderTab.flow);
      return;
    }
    if (canDashboard) {
      dashboard.setTab(DashboardTab.overview);
      if (dashboardScroll.hasClients) dashboardScroll.jumpTo(0);
      showTab(LeaderTab.dashboard);
      return;
    }
    openInspector(_teamWorkVerify ? TeamInspectorTab.verify : TeamInspectorTab.tasks);
  }

  // ── 面板：統籌頁的「面板」分頁。讀取與捲動位置留到離開統籌頁為止。 ──

  /// 伺服器回報有面板的彙總接口（`capabilities.teamDashboard`）；舊伺服器不顯示「面板」。
  bool get canDashboard => space.capabilities['teamDashboard'] == true;

  TeamDashboardController? _dashboard;

  /// 面板的讀取（第一次打開「面板」時建立）。
  TeamDashboardController get dashboard {
    final existing = _dashboard;
    if (existing != null) return existing;
    final created = TeamDashboardController(api: space.api, teamId: teamId);
    if (summary case final team?) created.noteTeam(lastSeq: team.lastSeq, revision: team.revision);
    return _dashboard = created;
  }

  /// 會話在畫面上（沒有切到別的會話、App 不在背景）。面板只在「面板」分頁而且在畫面上時讀取（文件 2.2，A4）。
  bool get onScreen => _visible && !_inBackground;

  /// 會話切走、App 進背景或回來時：打開過面板或流程就通知會話頁重畫，讓 `visible` 跟著變。
  void _syncDashboard() {
    if (_dashboard != null || _flow != null || _flowDiagram != null || _timeline != null) notifyListeners();
  }

  /// 打開過「面板」（之後面板留在樹裡，切回時捲動位置照舊）。
  bool get dashboardOpened => _dashboard != null;

  /// 面板自己的捲動位置。
  final dashboardScroll = ScrollController();

  // ── 流程（团队流程总览）：統籌頁的「流程」分頁。 ──

  /// 伺服器回報支援團隊流程接口（`capabilities.teamFlow`）；舊內核仍保留分頁並提示更新執行內核。
  bool get canFlow => teamFlowSupported(space.capabilities);

  TeamFlowController? _flow;

  /// 流程分頁的狀態控制器（首次切至「流程」時建立）。
  TeamFlowController get flow {
    final existing = _flow;
    if (existing != null) return existing;
    final created = TeamFlowController(
      api: space.api,
      teamId: teamId,
      supported: canFlow,
      initialLink: space.link,
      controlContext: controlContext,
    );
    if (summary case final team?) created.noteTeam(lastSeq: team.lastSeq, revision: team.revision);
    return _flow = created;
  }

  /// 打開過「流程」（之後留在樹裡，切回時維持展開、篩選與捲動位置）。
  bool get flowOpened => _flow != null || _flowDiagram != null || _timeline != null;

  /// 伺服器回報支援需求流程圖接口（`capabilities.teamFlowDiagram`）；未支援的舊執行內核維持原本的四分頁與舊流程頁。
  bool get canFlowDiagram => teamFlowDiagramSupported(space.capabilities);

  /// 伺服器回報支援方案確認與返工決定關卡提交（`capabilities.teamFlowGates`）；未支援時只顯示狀態，不畫決定按鈕。
  bool get canFlowGates => teamFlowGatesSupported(space.capabilities);

  TeamFlowDiagramController? _flowDiagram;

  /// 需求流程圖控制器（首次切至「需求」時建立，並訂閱變更以同步頁籤待決角標、輸入卡關聯需求晶片與手機固定確認欄）。
  TeamFlowDiagramController get flowDiagram {
    final existing = _flowDiagram;
    if (existing != null) return existing;
    final created = TeamFlowDiagramController(
      api: space.api,
      teamId: teamId,
      diagramSupported: canFlowDiagram,
      gatesSupported: canFlowGates,
      initialLink: space.link,
      controlContext: controlContext,
    )..addListener(notifyListeners);
    if (summary case final team?) created.noteTeam(lastSeq: team.lastSeq, revision: team.revision);
    return _flowDiagram = created;
  }

  late TeamFlowMode _flowMode;

  /// 「需求」分頁右上角的視圖模式（「按需求」流程圖 vs「按时间」時間線／織線）。
  TeamFlowMode get flowMode => canTimeline ? _flowMode : TeamFlowMode.byRequirement;

  void setFlowMode(TeamFlowMode next) {
    if (_disposed || _flowMode == next) return;
    _flowMode = next;
    prefs?.setTeamFlowMode(teamId, next.name, serverId: space.server.id);
    notifyListeners();
  }

  /// 「需求」頁籤角標的去重待處理數：優先取已載入流程圖快照的 `pendingCount`，其次取團隊摘要 `flowPendingCount`。
  int get flowPendingCount {
    if (_flowDiagram?.snapshot case final snap?) return snap.pendingCount;
    if (summary?.flowPendingCount case final count?) return count;
    return canFlowDiagram ? 0 : pendingCount;
  }

  /// 全團隊去重後的待處理總數（與側欄同口徑）：新版內核取 `attentionCount`，舊內核取 `flowPendingCount` 與 [pendingCount] 的較大值。
  int get attentionCount {
    final team = summary;
    if (team == null) return 0;
    if (!canFlowDiagram) return pendingCount;
    if ((team.attentionCount ?? team.stats.attentionCount) case final count?) return count;
    if (team.flowPendingCount case final flow?) return math.max(flow, pendingCount);
    return pendingCount;
  }

  /// 不在開放需求內、需於「动态」或統籌「对话」處理的待處理項數（`attentionCount − flowPendingCount`）；僅有需求內待處理時為 0。
  int get outsideFlowPendingCount {
    final team = summary;
    if (team == null) return 0;
    if (!canFlowDiagram) return pendingCount;
    final summaryFlow = team.flowPendingCount ?? 0;
    if ((team.attentionCount ?? team.stats.attentionCount) case final att?) {
      return math.max(0, att - summaryFlow);
    }
    if (team.flowPendingCount != null) {
      return math.max(0, pendingCount - summaryFlow);
    }
    return pendingCount;
  }

  /// 目前進行中（未結束）的需求項數，供狀態列中性摘要顯示。
  int? get openRequirementCount => _flowDiagram?.snapshot?.requirements.length;

  /// 尚未結束（進行中或等待中）且未歸入任何需求的任務數。
  int get unassignedActiveTaskCount => controller.loaded ? countUnassignedActiveTasks(controller.tasks) : 0;

  /// 手機端處於「需求 → 按需求」且當前選中需求正在等待「方案確認」（且後端開啟 `teamFlowGates`）時，回傳該關卡節點以接管底部輸入槽。
  FlowDiagramNode? get mobilePlanGate {
    if (!canFlowDiagram || !canFlowGates || _tab != LeaderTab.flow || flowMode != TeamFlowMode.byRequirement) {
      return null;
    }
    return _flowDiagram?.snapshot?.selected?.openPlanGate;
  }

  /// 在「需求」分頁發給統籌時是否預設附帶當前需求編號（使用者可從收件人選單切為全局統籌）。
  bool _associateRequirement = true;

  String? get _currentDiagramRequirementId =>
      _flowDiagram?.snapshot?.selected?.id ?? _flowDiagram?.selectedRequirementId;

  String? get _currentDiagramRequirementTitle => _flowDiagram?.snapshot?.selectedRequirementRow?.title;

  /// 目前在輸入卡收件人晶片與送出訊息上應附帶的需求編號（例如 `R14`）；不在「需求 → 按需求」、切為全局或 `@成员` 時為 null。
  String? get activeAssociatedRequirementId {
    if (!canFlowDiagram || _tab != LeaderTab.flow || flowMode != TeamFlowMode.byRequirement) return null;
    if (!_associateRequirement) return null;
    if (recipient().mentioned) return null;
    final reqId = _currentDiagramRequirementId;
    return (reqId != null && reqId.isNotEmpty) ? reqId : null;
  }

  /// 送往統籌前若處於「关联需求 Rxx」模式，於正文前冠上可見的 `【关联需求 Rxx】`。
  String formatOutgoingText(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty || trimmed.startsWith('/')) return text;
    if (!toLeader(text) || recipient(text).mentioned) return text;
    return formatRequirementScopedMessage(text, requirementId: activeAssociatedRequirementId);
  }

  /// 從需求軌點擊「+ 新建」：切為全局統籌、預填「新建需求：」（若草稿為空）並聚焦底部輸入卡。
  void prefillNewRequirement() {
    if (_disposed) return;
    _forceLeaderForMentionSid = null;
    _associateRequirement = false;
    if (draft.text.trim().isEmpty) {
      const prefix = '新建需求：';
      draft.value = const TextEditingValue(
        text: prefix,
        selection: TextSelection.collapsed(offset: prefix.length),
      );
    }
    focus.requestFocus();
    notifyListeners();
  }

  /// 伺服器回報支援團隊時間線接口（`capabilities.teamTimeline`）；未支援時流程頁隱藏「按时间」切換。
  bool get canTimeline => teamTimelineSupported(space.capabilities);

  TeamTimelineController? _timeline;

  /// 流程分頁「按时间」時間線控制器（與流程分頁同生命週期，首次存取時建立）。
  TeamTimelineController get timeline {
    final existing = _timeline;
    if (existing != null) return existing;
    final created = TeamTimelineController(
      api: space.api,
      teamId: teamId,
      supported: canTimeline,
      initialLink: space.link,
    );
    if (summary case final team?) created.noteTeam(lastSeq: team.lastSeq, revision: team.revision);
    return _timeline = created;
  }

  /// 從時間線詳情列點擊「查看过程」：依成員會話與可選任務開啟過程抽屜或對話頁。
  void openProcessBySession(String sessionId, {String? taskId}) {
    if (_disposed || sessionId.isEmpty) return;
    if (sessionId == screenSessionId || sessionId == leader?.sessionId) {
      show(chatLatest, tab: LeaderTab.chat);
      return;
    }
    final member = summary?.memberBySession(sessionId);
    if (member != null && !member.isStandby && !member.sessionId.startsWith('pending:')) {
      TeamWorkCard? card;
      if (taskId != null && taskId.isNotEmpty && controller.loaded) {
        card = layout.cards.where((c) => c.taskId == taskId && c.sessionId == sessionId).lastOrNull;
      }
      openProcess(member, card);
      return;
    }
    setup.onOpenSession(sessionId);
  }

  /// 從時間線點擊「<成员> 在等你」或等待詳情：交由既有的審批／待處理定位流程處理。
  void locateWaitFromTimeline(TimelineWait wait) {
    if (_disposed) return;
    final sid = wait.sessionId;
    final isLeaderSession = sid.isNotEmpty && (sid == screenSessionId || sid == leader?.sessionId);
    final member = sid.isNotEmpty && !isLeaderSession ? summary?.memberBySession(sid) : null;
    if ((wait.kind == 'approval' || wait.kind == 'question') && wait.id.isNotEmpty) {
      final approvalId = wait.id.startsWith('approval:') ? wait.id.substring('approval:'.length) : wait.id;
      if (controller.loaded && teamChatTarget(chatRows, 'wait:approval:$approvalId') != null) {
        _focusApproval(approvalId);
        return;
      }
      if (member != null) {
        showPendingMember(member.sessionId);
        return;
      }
      if (isLeaderSession) {
        show(chatLatest, tab: LeaderTab.chat);
        return;
      }
      _focusApproval(approvalId);
      return;
    }
    if (member != null) {
      showPendingMember(member.sessionId);
      return;
    }
    if (isLeaderSession) {
      show(chatLatest, tab: LeaderTab.chat);
      return;
    }
    showPending();
  }

  /// 流程分頁自己的捲動位置。
  final flowScroll = ScrollController();

  /// 從流程分頁點擊「向统筹询问此需求」：僅在輸入框為空時預填，不覆蓋已有草稿、不自動送出。
  void askLeaderFromFlow(String text) {
    if (_disposed) return;
    _forceLeaderForMentionSid = null;
    if (draft.text.trim().isEmpty) {
      draft.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    } else {
      final context = _contextOf();
      if (context.mounted) showToast(context, '输入框已有草稿，未覆盖');
    }
    focus.requestFocus();
    notifyListeners();
  }

  /// 從流程分頁依完整 [FlowWait] 精準定位：
  /// - 審批／提問：優先定位對應 `approvalId`、成員待處理條（[showPendingMember]）或統籌對話；
  /// - 受阻／看守：優先依 `sourceNodeId` 對應的任務卡片（[showTask]），無卡片時依 `seq` 跳轉時間線事件。
  void locateWaitFromFlow(FlowWait wait) {
    if (_disposed) return;
    final sid = wait.action?.sessionId ?? wait.sourceSessionId ?? '';
    final seq = wait.action?.seq ?? wait.sourceSeq;
    final isLeaderSession = sid.isNotEmpty && (sid == screenSessionId || sid == leader?.sessionId);
    final member = sid.isNotEmpty && !isLeaderSession ? summary?.memberBySession(sid) : null;

    if (wait.kind == 'approval' || wait.kind == 'question') {
      final approvalId = wait.sourceApprovalId;
      if (approvalId != null && approvalId.isNotEmpty) {
        if (controller.loaded && teamChatTarget(chatRows, 'wait:approval:$approvalId') != null) {
          _focusApproval(approvalId);
          return;
        }
        if (member != null) {
          showPendingMember(member.sessionId);
          return;
        }
        if (isLeaderSession) {
          show(chatLatest, tab: LeaderTab.chat);
          return;
        }
        _focusApproval(approvalId);
        return;
      }
      if (member != null) {
        showPendingMember(member.sessionId);
        return;
      }
      if (isLeaderSession) {
        show(chatLatest, tab: LeaderTab.chat);
        return;
      }
      if (seq != null) {
        show('insert:event:$seq', tab: LeaderTab.team);
        return;
      }
    }

    if (wait.kind == 'blocked' || wait.kind == 'watchdog') {
      final nodeId = wait.sourceNodeId;
      if (nodeId != null && nodeId.isNotEmpty) {
        final node = _flow?.snapshot?.nodeById(nodeId);
        var taskId = node?.taskId;
        if ((taskId == null || taskId.isEmpty) && controller.loaded) {
          final code = node?.taskCode ?? nodeId.replaceFirst('task:', '');
          for (final t in controller.tasks) {
            if (t.id == nodeId || t.id == code || t.code == code) {
              taskId = t.id;
              break;
            }
          }
        }
        if (taskId != null && taskId.isNotEmpty) {
          final hasCard = controller.loaded && layout.cards.any((card) => card.taskId == taskId);
          if (hasCard || seq == null) {
            showTask(taskId);
            return;
          }
        }
      }
      if (seq != null) {
        show('insert:event:$seq', tab: LeaderTab.team);
        return;
      }
    }

    locateFromFlow(sid, seq);
  }

  /// 從流程分頁定位到指定會話或時間線位置（優先比對 `seq` 事件與卡片）。
  void locateFromFlow(String sessionId, int? seq) {
    if (_disposed) return;
    if (seq != null && controller.loaded && teamChatTarget(chatRows, 'event:$seq') != null) {
      show('insert:event:$seq', tab: LeaderTab.team);
      return;
    }
    if (sessionId.isNotEmpty && (sessionId == screenSessionId || sessionId == leader?.sessionId)) {
      show(chatLatest, tab: LeaderTab.chat);
      return;
    }
    final member = sessionId.isEmpty ? null : summary?.memberBySession(sessionId);
    if (member != null) {
      locate(member);
      return;
    }
    if (seq != null) {
      show('insert:event:$seq', tab: LeaderTab.team);
      return;
    }
    if (sessionId.isNotEmpty) {
      setup.onOpenSession(sessionId);
    }
  }

  /// 從流程分頁點擊負責人名稱開啟對應成員視圖。
  void openMemberById(String memberId) {
    if (_disposed || memberId.isEmpty) return;
    final team = summary;
    if (team == null) return;
    for (final m in team.members) {
      if (m.sessionId == memberId || m.displayName == memberId) {
        locate(m);
        return;
      }
    }
  }

  /// 統籌頁「待处理」統一清單：整合團隊時間線、任務、看守與成員會話快照的啟動提示／終端等待，供置頂提醒與底部卡片共用。
  /// 依團隊事件、任務、會話清單、版本號與秒級時間桶快取，同一幀內多處讀取（置頂、底部、狀態列、計時器）不重複計算。
  List<TeamPendingItem> pendingItems({int? nowMs}) {
    final team = summary;
    if (team == null) return const [];
    final now = nowMs ?? clock.now().millisecondsSinceEpoch;
    final loaded = controller.loaded;
    final events = loaded ? controller.events : const <TeamEvent>[];
    final taskList = loaded ? controller.tasks : const <TeamTask>[];
    final sessions = space.sessions;
    final screenSid = screenSessionId;
    final watchdogOn = canWatchdog;
    final secBucket = now ~/ 1000;
    final key = (team, loaded, events, taskList, sessions, screenSid, watchdogOn, _pendingEpoch, secBucket);
    final last = _pendingCacheKey;
    if (nowMs == null &&
        last != null &&
        identical(last.$1, key.$1) &&
        last.$2 == key.$2 &&
        identical(last.$3, key.$3) &&
        identical(last.$4, key.$4) &&
        identical(last.$5, key.$5) &&
        last.$6 == key.$6 &&
        last.$7 == key.$7 &&
        last.$8 == key.$8 &&
        last.$9 == key.$9) {
      return _pendingCache;
    }
    final items = teamPendingItems(
      summary: team,
      events: events,
      tasks: loaded ? tasks : const {},
      sessions: sessions,
      watchdogEnabled: watchdogOn,
      screenSessionId: screenSid,
      nowMs: now,
      // 時間線尚未載入前不額外合成會話審批，避免與摘要裡的審批數重複計數。
      includeSessionApprovals: loaded,
      answeredWaits: controller.answeredMemberWaits,
      answeredApprovalIds: controller.answeredApprovalIds,
      localWaitFirstSeenMs: _localWaitFirstSeen,
    );
    if (nowMs == null) {
      _pendingCacheKey = key;
      _pendingCache = items;
    }
    return items;
  }

  /// 「N 待处理」（1.1.4）：一律用後端算好的 `stats.pendingItems`，跟側欄同一個數字。舊版執行內核沒有這個欄位時，時間線載入後
  /// 取 [pendingItems] 筆數；還沒載入時照摘要再加「不屬於審批」的成員會話等待（啟動提示與終端等待），避免重複計入摘要已含的審批。
  int get pendingCount {
    final team = summary;
    if (team == null) return 0;
    if (team.stats.pendingItems case final count?) return count;
    if (controller.loaded) return pendingItems().length;
    final now = clock.now().millisecondsSinceEpoch;
    final sessionExtra = teamMemberSessionWaitings(
      summary: team,
      sessions: space.sessions,
      events: const [],
      tasks: const {},
      watchdogEnabled: canWatchdog,
      screenSessionId: screenSessionId,
      nowMs: now,
      includeSessionApprovals: false,
      answeredWaits: controller.answeredMemberWaits,
      answeredApprovalIds: controller.answeredApprovalIds,
      localWaitFirstSeenMs: _localWaitFirstSeen,
    ).length;
    return team.alertCountFor(watchdogEnabled: canWatchdog) + sessionExtra;
  }

  /// 面板「需要处理」的來源分項：審批與成員會話等待照任務或成員歸、統籌自己的待處理。
  TeamPendingParts get pendingParts {
    final team = summary;
    if (team == null) return (approvals: const {}, members: const {}, leader: 0);
    final loaded = controller.loaded;
    return teamPendingParts(
      loaded ? controller.events : const [],
      loaded ? tasks : const {},
      summary: team,
      watchdogEnabled: canWatchdog,
      sessions: space.sessions,
      screenSessionId: screenSessionId,
      nowMs: clock.now().millisecondsSinceEpoch,
      // 時間線尚未載入前不納入 sessionApproval，與 pendingCount 維持一致。
      includeSessionApprovals: loaded,
      answeredWaits: controller.answeredMemberWaits,
      answeredApprovalIds: controller.answeredApprovalIds,
      localWaitFirstSeenMs: _localWaitFirstSeen,
    );
  }

  /// 成員的名稱（照會話 ID）。
  String? memberName(String sessionId) => summary?.memberBySession(sessionId)?.displayName;

  /// 面板「需要处理」與「进行中」的「查看」：在三頁制下切到「需求」並定位對應任務節點；舊版換到「团队动态」。
  void showTask(String taskId) {
    if (canFlowDiagram) {
      setFlowMode(TeamFlowMode.byRequirement);
      showTab(LeaderTab.flow);
      final code = tasks[taskId]?.code;
      if (!flowDiagram.selectTaskOrCode(taskId, fallbackCode: code)) {
        openInspector(TeamInspectorTab.tasks);
      }
      return;
    }
    final card = controller.loaded ? layout.cards.where((card) => card.taskId == taskId).lastOrNull : null;
    show(card == null ? chatLatest : 'insert:${card.key}', tab: LeaderTab.team);
  }

  /// 面板成員表點成員名：與「团队现场」、右側欄成員列共用同一套 [locate] 規則。
  void showMember(String sessionId) {
    final member = summary?.memberBySession(sessionId);
    if (member != null) {
      locate(member);
      return;
    }
    final card = controller.loaded ? latestCard(sessionId) : null;
    if (card != null) {
      show('insert:${card.key}', tab: LeaderTab.team);
    }
  }

  /// 跳到對話裡的一項（`insert:<卡片的鍵>` 或 [chatLatest]）：成員的往來只在「团队动态」，給了 [tab] 時照它。
  /// 目標在「团队动态」時先換成群聊裡對應的那一列（[_aim]），等下一幀畫好再定位。
  void show(String key, {LeaderTab? tab}) {
    final target = tab ?? (key.startsWith('insert:') ? LeaderTab.team : conversationTab);
    final aimed = target == LeaderTab.team ? _aim(key) : key;
    if (target != _tab) {
      showTab(target);
    } else if (target == LeaderTab.team) {
      notifyListeners();
    } else {
      reveal(aimed);
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed) reveal(aimed);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 群聊裡對應的那一列：被篩選藏起時先取消篩選，收起的先展開（在執行紀錄裡時展開後捲到那一筆）。
  String _aim(String key) {
    if (key == chatLatest) return key;
    final target = key.startsWith('insert:') ? key.substring('insert:'.length) : key;
    // 只看團隊通知時一則一列，跟平時收在執行紀錄裡不是同一列：先在正在看的清單裡找。
    final shown = teamChatTarget(_shownRows, target);
    final here = _chatFocus == null && _chatMember == null || shown?.part != null;
    final found = here ? shown : teamChatTarget(chatRows, target);
    if (found == null) return key;
    // 執行紀錄那一列可能還在，但要看的那一筆被篩掉了：一樣要取消篩選。
    if (!here && (found.part != null || !_shownRows.any((row) => row.key == found.row.key))) {
      _chatFocus = null;
      _chatMember = null;
    }
    chatFolds.reveal(found.row.key, part: found.part);
    return 'insert:${found.row.key}';
  }

  /// 供會話頁（搜尋結果、右側欄「详情」「交付」）跳轉前先備妥目標分頁、篩選與展開；[key] 換成要定位的那一列，[wait] 是要不要
  /// 等下一幀再捲（換了分頁、展開或取消篩選之後，那一列還沒畫好）。
  ({String key, bool wait}) prepareReveal(String key, {required LeaderTab tab}) {
    if (_disposed) return (key: key, wait: false);
    final aimed = tab == LeaderTab.team ? _aim(key) : key;
    if (tab != _tab) {
      showTab(tab);
      return (key: aimed, wait: true);
    }
    if (tab != LeaderTab.team) return (key: aimed, wait: false);
    notifyListeners();
    return (key: aimed, wait: true);
  }

  /// 已把你的話直接送進統籌（經團隊接口、`/` 命令、⚡ 插入當前回合、「+」清單直接執行的命令）。
  /// 若目前停留在「面板」則切回「对话」；停留在「团队动态」時不強行切走，尊重使用者當前視圖。
  void asked() {
    if (_disposed) return;
    if (_tab == LeaderTab.dashboard) showTab(LeaderTab.chat);
  }

  /// 「对话」裡通知那一行小字：換到「团队动态」並定位到收著那則通知的那一列、展開它。
  void showNotice(String key) {
    if (_disposed) return;
    show(key, tab: LeaderTab.team);
  }

  /// 時間線還沒讀到時先記下要看哪位成員，讀到再定位。
  String? _pendingMember;
  var _pendingOutsideLocate = false;

  /// 從面板等處點擊具體成員的待處理：到「团队动态」展開他在等你處理的那一項；沒有時看他的異常，再沒有就看他最新的往來。
  void showPendingMember(String sessionId) {
    if (_disposed) return;
    if (!controller.loaded) {
      _pendingMember = sessionId;
      showTab(LeaderTab.team);
      return;
    }
    final mine = pendingItems().where((item) => item.sessionId == sessionId && !item.isScreenLeader).toList();
    final item = mine.where(teamChatWaits).firstOrNull ?? mine.firstOrNull;
    if (item != null) return _showPendingItem(item);
    if (latestCard(sessionId) case final card?) return show('insert:${card.key}', tab: LeaderTab.team);
    showTab(LeaderTab.team);
  }

  void _showPendingItem(TeamPendingItem item) {
    // 統籌自己在等你：三頁制下其審批卡在「对话」底部，舊四頁制維持跳到最新。
    if (item.isScreenLeader && teamChatWaits(item)) {
      return show(chatLatest, tab: canFlowDiagram ? LeaderTab.chat : LeaderTab.team);
    }
    if (teamChatWaits(item)) return show('insert:wait:${item.id}', tab: LeaderTab.team);
    if (item.kind == TeamPendingKind.watchdog || item.kind == TeamPendingKind.leaderUnavailable) {
      return show('insert:issue:${item.id}', tab: LeaderTab.team);
    }
    if (item.event case final event?) return show('insert:event:${event.seq}', tab: LeaderTab.team);
    show(chatLatest, tab: LeaderTab.team);
  }

  bool get _isScreenLeaderWaiting {
    if (pendingItems().any((item) => item.isScreenLeader && teamChatWaits(item))) return true;
    final sid = screenSessionId;
    if (sid != null && sid.isNotEmpty) {
      final session = space.sessions.where((s) => s.id == sid).firstOrNull;
      if (session != null && session.status == 'running') {
        if (session.approval != null || session.cli?.state == 'waiting') return true;
      } else if (session == null && (leader?.isWaitingApproval ?? false)) {
        return true;
      }
    }
    return false;
  }

  /// 任務實際屬於哪個需求。精簡詳情時後端已沿返工來源算好；舊的執行內核給全部任務，在手上往回找。
  String? _effectiveTaskRequirementId(TeamTask task) {
    if (controller.pagedHistory) return task.effectiveRequirementId;
    final batchReqs = <String, String>{
      for (final b in controller.batches)
        if ((b.requirementId?.trim() ?? '').isNotEmpty) b.id.toUpperCase(): b.requirementId!.trim(),
    };
    String? directOf(TeamTask t) {
      final r = t.requirementId?.trim();
      if (r != null && r.isNotEmpty) return r;
      final b = t.batchId?.trim();
      if (b == null || b.isEmpty) return null;
      return batchReqs[b.toUpperCase()];
    }

    final direct = directOf(task);
    if (direct != null) return direct;
    final byCode = <String, TeamTask>{
      for (final t in controller.tasks)
        if (t.code.trim().isNotEmpty) t.code.trim().toUpperCase(): t,
    };
    var cur = task;
    final seen = <String>{task.id};
    while ((cur.reworkOf?.trim() ?? '').isNotEmpty) {
      final parent = byCode[cur.reworkOf!.trim().toUpperCase()];
      if (parent == null || !seen.add(parent.id)) break;
      cur = parent;
    }
    return identical(cur, task) ? null : directOf(cur);
  }

  bool _isOpenRequirementId(String? reqId) {
    final key = reqId?.trim().toUpperCase() ?? '';
    if (key.isEmpty) return false;
    if (_flowDiagram?.snapshot case final snap?) {
      return snap.requirements.any((r) => r.id.trim().toUpperCase() == key);
    }
    final team = summary;
    if (team == null) return false;
    if (team.hasRequirementsField) {
      return team.openRequirements.any((r) => r.id.trim().toUpperCase() == key);
    }
    return (team.flowPendingCount ?? 0) > 0;
  }

  /// 該待處理項是否已納入開放需求的 `flowPendingCount`（與後端 `compute_open_pending_summary` 同口徑）。
  bool _isCountedInFlowDiagram(TeamPendingItem item) {
    if (item.isScreenLeader) return false;
    final tid = item.taskId;
    if (tid == null || tid.isEmpty) return false;
    final task = item.task ?? tasks[tid];
    if (task == null) return false;
    const openStatuses = {'pending', 'running', 'waiting_approval', 'blocked'};
    if (!openStatuses.contains(task.status)) return false;
    if (!_isOpenRequirementId(_effectiveTaskRequirementId(task))) return false;
    return switch (item.kind) {
      TeamPendingKind.approval || TeamPendingKind.sessionApproval =>
        (item.approval?.questions.isEmpty ?? true) && (item.event?.approvalQuestions.isEmpty ?? true),
      TeamPendingKind.pausedTask =>
        task.status == 'blocked' &&
            controller.events
                    .where((ev) => ev.kind == 'task_blocked' && ev.taskId == task.id)
                    .lastOrNull
                    ?.payload['waitingOn'] ==
                'user',
      TeamPendingKind.watchdog => item.attention?.isWaiting == true,
      _ => false,
    };
  }

  void _locateOutsideFlowPending() {
    if (_disposed) return;
    final outsideItems = [
      for (final item in pendingItems())
        if (!_isCountedInFlowDiagram(item)) item,
    ];
    final outsideItem =
        outsideItems.where((item) => !item.isScreenLeader && teamChatWaits(item)).firstOrNull ??
        outsideItems.where(teamChatWaits).firstOrNull ??
        outsideItems.where((item) => item.kind != TeamPendingKind.leaderUnavailable).firstOrNull ??
        outsideItems.firstOrNull;
    if (outsideItem != null) return _showPendingItem(outsideItem);
    if (_isScreenLeaderWaiting) {
      show(chatLatest, tab: LeaderTab.chat);
      return;
    }
    if (flowPendingCount > 0) {
      setFlowMode(TeamFlowMode.byRequirement);
      showTab(LeaderTab.flow);
      unawaited(flowDiagram.selectFirstPendingRequirement());
      return;
    }
    show(chatLatest, tab: LeaderTab.chat);
  }

  /// 狀態列或他處的待處理直達入口：三頁制下若有需求外的待處理（成員審批、看守阻擋或統籌自身等待），優先直達該需求外項目；
  /// 僅有需求內待處理時進入「需求」待決項；舊版四頁制到「团队动态」。
  void showPending() {
    if (canFlowDiagram) {
      if (!controller.loaded) {
        final immediate = pendingItems().where((item) => !item.isScreenLeader).firstOrNull;
        if (immediate != null) return _showPendingItem(immediate);
        if (outsideFlowPendingCount > 0) {
          final team = summary;
          final hasMemberAlert =
              (team?.regularMembers.any((m) => m.needsAttention) ?? false) ||
              (team?.watchdog?.isLeaderUnavailable ?? false);
          if (_isScreenLeaderWaiting && !hasMemberAlert) {
            show(chatLatest, tab: LeaderTab.chat);
            return;
          }
          _pendingOutsideLocate = true;
          showTab(LeaderTab.team);
          return;
        }
        if (flowPendingCount > 0) {
          setFlowMode(TeamFlowMode.byRequirement);
          showTab(LeaderTab.flow);
          unawaited(flowDiagram.selectFirstPendingRequirement());
          return;
        }
        show(chatLatest, tab: LeaderTab.chat);
        return;
      }
      _locateOutsideFlowPending();
      return;
    }
    final items = controller.loaded ? pendingItems() : const <TeamPendingItem>[];
    final item =
        items.where(teamChatWaits).firstOrNull ??
        items.where((item) => item.kind != TeamPendingKind.leaderUnavailable).firstOrNull ??
        items.firstOrNull;
    if (item != null) return _showPendingItem(item);
    show(chatLatest, tab: LeaderTab.team);
  }

  /// 點看守異常的「查看审批」：定位到那一項審批並展開；找不到（已處理、還沒讀到）時到最新。
  void _focusApproval(String? approvalId) {
    final key = 'wait:approval:$approvalId';
    if (approvalId != null && approvalId.isNotEmpty && teamChatTarget(chatRows, key) != null) {
      show('insert:$key', tab: LeaderTab.team);
      return;
    }
    show(chatLatest, tab: LeaderTab.team);
  }

  // ── 「团队动态」：群聊的每一列。 ──

  /// 各列的展開狀態（捲出畫面、換分頁再回來都照舊）。
  final chatFolds = TeamChatFolds();

  /// 只看哪一種、或哪一位成員（兩者只有一個；不跨會話記住）。
  TeamChatFocus? _chatFocus;
  String? _chatMember;

  TeamChatFocus? get chatFocus => _chatFocus;
  String? get chatMember => _chatMember;

  void setChatFocus(TeamChatFocus? next) {
    if (_disposed || (_chatFocus == next && _chatMember == null)) return;
    _chatFocus = next;
    _chatMember = null;
    notifyListeners();
  }

  void setChatMember(String? sessionId) {
    if (_disposed || (_chatMember == sessionId && _chatFocus == null)) return;
    _chatMember = sessionId;
    _chatFocus = null;
    notifyListeners();
  }

  (List<TeamWorkCard>, TeamSummary?, List<TeamPendingItem>, List<TeamChatNotice>, int)? _rowsFor;
  List<TeamChatRow> _rows = const [];
  TeamChatGlance _glance = (waiting: const [], failed: const [], working: const [], noted: const []);

  /// 群聊的全部列（資料沒變時沿用上一次的）。
  List<TeamChatRow> get chatRows {
    final team = summary;
    if (team == null || !controller.loaded) return const [];
    final now = clock.now();
    final cards = layout.cards;
    final pending = pendingItems();
    final day = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
    final last = _rowsFor;
    if (last != null &&
        identical(last.$1, cards) &&
        identical(last.$2, team) &&
        identical(last.$3, pending) &&
        identical(last.$4, _notices) &&
        last.$5 == day) {
      return _rows;
    }
    _rowsFor = (cards, team, pending, _notices, day);
    final rows = teamChatRows(layout, team, now: now.millisecondsSinceEpoch, pending: pending, notices: _notices);
    _noteFresh(rows, now.millisecondsSinceEpoch);
    _glance = teamChatGlance(rows);
    _shownFor = null;
    return _rows = rows;
  }

  TeamChatGlance get chatGlance {
    chatRows;
    return _glance;
  }

  /// 打開頁面之後才到的列（[TeamChatEnter] 淡入）：往前讀進來的舊紀錄、捲動時重建的不算。
  final _freshAt = <String, int>{};

  void _noteFresh(List<TeamChatRow> rows, int now) {
    _freshAt.removeWhere((_, at) => now - at > 1000);
    if (_rows.isEmpty) return;
    final known = {for (final row in _rows) row.key};
    final latest = _rows.where((row) => row is TeamChatMessageRow || row is TeamChatSystemRow).lastOrNull?.at ?? 0;
    for (final row in rows) {
      if (known.contains(row.key) || row is TeamChatDayRow || row is TeamChatProcessRow) continue;
      if (row is TeamChatWaitingRow || row is TeamChatIssueRow || row.at >= latest) _freshAt[row.key] = now;
    }
  }

  (List<TeamChatRow>, TeamChatFocus?, String?)? _shownFor;
  List<TeamChatRow> _shown = const [];

  /// 照篩選留下的列。
  List<TeamChatRow> get _shownRows {
    final rows = chatRows;
    final last = _shownFor;
    if (last != null && identical(last.$1, rows) && last.$2 == _chatFocus && last.$3 == _chatMember) return _shown;
    _shownFor = (rows, _chatFocus, _chatMember);
    return _shown = _chatMember != null
        ? filterTeamChatRows(rows, _chatMember)
        : focusTeamChatRows(rows, _glance, _chatFocus);
  }

  /// 畫面統籌自己在等你處理的項數（卡片由會話頁接在清單下面）。
  int get _leaderWaiting => pendingItems().where((item) => item.isScreenLeader && teamChatWaits(item)).length;

  /// 清單是空的時寫什麼。
  String get chatEmptyText => switch (_chatFocus) {
    TeamChatFocus.waiting => _leaderWaiting > 0 ? '统筹在等你处理，请在下方完成。' : '没有等你处理的事项。',
    TeamChatFocus.failed => '没有未解决的异常。',
    TeamChatFocus.noted => '没有失败的验证，也没有额度用完的成员。',
    TeamChatFocus.working => '没有正在执行的成员。',
    TeamChatFocus.notices => '已读取的对话记录中没有团队通知。',
    TeamChatFocus.issueNotices => '已读取的对话记录中没有异常通知。',
    null => _chatMember != null ? '这位成员暂无动态。' : '暂无团队动态。派工、回报与需要你处理的事项将显示在这里。',
  };

  /// 頂部的概況列與「筛选」：電腦寬屏（[inline]）與分頁列同一行；較窄時自成一行，「筛选」固定在右邊。
  Widget buildChatControls(BuildContext context, {required bool inline}) {
    final team = summary;
    if (team == null) return const SizedBox.shrink();
    final k = cssPx(context);
    final bar = TeamChatGlanceBar(
      glance: chatGlance,
      focus: _chatFocus,
      onFocus: setChatFocus,
      leaderWaiting: _leaderWaiting,
    );
    final filter = TeamChatFilterButton(
      people: TeamChatPeople(summary: team),
      members: nonLeaderMembers,
      member: _chatMember,
      focus: _chatFocus,
      noted: chatGlance.noted.isNotEmpty,
      onMember: setChatMember,
      onFocus: setChatFocus,
    );
    if (inline) return Row(mainAxisSize: MainAxisSize.min, spacing: 6 * k, children: [bar, filter]);
    return Padding(
      padding: EdgeInsets.fromLTRB(12 * k, (UiScale.touchOf(context) ? 0 : 3) * k, 8 * k, 4 * k),
      child: Row(
        spacing: 6 * k,
        children: [
          Expanded(
            child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: bar),
          ),
          filter,
        ],
      ),
    );
  }

  /// 統籌頁頂部橫條：統籌休假／交接／全員休假提示、看守通知阻擋橫條（嚴重阻擋兩分頁皆呈現）。
  Widget? leaderBanner(BuildContext context, {required LeaderTab activeTab}) {
    final team = summary;
    if (team == null) return null;
    final banners = <Widget>[];
    final hasLeaveBanner = canLeaderLeave && (team.leaderVacation != null || team.allRegularMembersOnVacation);
    final leaderEnded = isEffectiveLeaderSessionEnded(team, sessions: space.sessions);
    if (hasLeaveBanner) {
      banners.add(
        TeamLeaderLeaveBanner(
          summary: team,
          termDetail: controller.leaderTermDetail,
          canLeaderLeave: canLeaderLeave,
          onOpenReturn: leaderEnded ? null : () => unawaited(ops.openLeaderReturnSheet(team)),
          onOpenDetail: (termId) => unawaited(ops.openLeaderHandoffDetail(termId)),
          onOpenSession: setup.onOpenSession,
        ),
      );
    }
    if (canWatchdog) {
      final info = leaderWatchdogBannerInfo(team.watchdog, now: clock.now().millisecondsSinceEpoch);
      if (info != null && (info.critical || activeTab == LeaderTab.team)) {
        final leadMember = leader;
        banners.add(
          TeamLeaderWatchdogBanner(
            info: info,
            wakingLeader: leadMember != null && controller.wakingMembers.contains(leadMember.sessionId),
            onWakeLeader: leadMember != null ? () => unawaited(ops.wakeMember(leadMember)) : null,
            onInspectMembers: () => openInspector(TeamInspectorTab.members),
            onInspectQueue: () => show(chatLatest, tab: LeaderTab.chat),
          ),
        );
      }
    }
    if (banners.isEmpty) return null;
    if (banners.length == 1) return banners.first;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 6, children: banners);
  }

  (List<Item>, List<TeamEvent>)? _roundsFor;
  LeaderRounds _rounds = const LeaderRounds(chat: [], team: [], teamTimes: []);

  /// 統籌收到的團隊通知（「团队动态」收在執行紀錄裡），與每一則的原文。
  List<TeamChatNotice> _notices = const [];
  Map<String, UserItem> _noticeItems = const {};

  /// 統籌的時間軸分成兩頁（[splitLeaderRounds]）：同一份紀錄、同一份團隊事件沿用上一次的結果（對話視圖每次畫都要問，
  /// 收尾的快取照清單是不是同一份判斷）。「团队动态」的每一列都由 [inserts] 給，不從統籌的紀錄直接畫。
  LeaderRounds rounds(List<Item> items) {
    final events = controller.events;
    final last = _roundsFor;
    if (last != null && identical(last.$1, items) && identical(last.$2, events)) return _rounds;
    _roundsFor = (items, events);
    final base = splitLeaderRounds(items, _tabOf);
    final notices = <TeamChatNotice>[];
    var at = 0;
    for (final item in base.team.whereType<UserItem>()) {
      at = item.at ?? at;
      final found = _leaderPromptOf(item.text, item.at ?? 0, origin: item.origin, hasImages: (item.images ?? 0) > 0);
      notices.add((
        key: item.key,
        at: at,
        label: leaderNoticeLineLabel(found?.prompt),
        issue: teamNoticeRoundIsUrgent(item, event: found?.event, prompt: found?.prompt),
      ));
    }
    _notices = notices;
    _noticeItems = {for (final item in base.team.whereType<UserItem>()) item.key: item};
    return _rounds = LeaderRounds(chat: base.chat, team: const [], teamTimes: base.teamTimes, cards: base.cards);
  }

  /// 一則訊息是誰送的：有後端標明的 `origin` 時直接依它決定（`user` 與 `handoff` 是「对话」，派工是「团队动态」，其餘
  /// `tapcode` 照 [leaderTabOf]）；舊紀錄無 `origin` 時退回比對團隊時間線與文字規則。
  LeaderTab? _tabOf(UserItem item) {
    final origin = item.origin;
    if (origin != null) {
      if (origin.isUser) return LeaderTab.chat;
      if (origin.kind == 'dispatch') return LeaderTab.team;
      return leaderTabOf(leaderPrompt(item.text, origin: origin, hasImages: (item.images ?? 0) > 0));
    }
    return _typed(item.text)
        ? LeaderTab.chat
        : leaderTabOf(leaderPrompt(item.text, typed: _typed, hasImages: (item.images ?? 0) > 0));
  }

  TeamChatSeen? _chatSeen;
  var _unreadUrgent = false;

  /// 未讀裡有要你處理的或失敗的：分頁名稱旁的數字用琥珀色。
  bool get hasUrgentUnread => _unreadUrgent;

  /// 「团队动态」的未讀數（[teamChatUnread]）：打開團隊頁時已有的不算，看著這一頁時都算看過；看「对话」裡的小字不清零。
  int unread(LeaderRounds rounds, {required bool loaded}) {
    if (!loaded || !controller.loaded || summary == null) {
      _unreadUrgent = false;
      return 0;
    }
    final next = teamChatUnread(chatRows, seen: _chatSeen, reading: _tab == LeaderTab.team);
    _chatSeen = next.seen;
    _unreadUrgent = next.urgent;
    return next.count;
  }

  // ── 輸入卡 ──

  /// 送出時鎖定的收件人（插件改寫草稿裡的 @成员 時不換掉）。
  ({TeamMember? target, bool mentioned})? _locked;

  /// 使用者在句中非開頭提及某位成員時，選擇「改为发给统筹」所記下的成員 ID（正文保留 `@成员`、草稿改變或清空後自動失效）。
  String? _forceLeaderForMentionSid;

  /// 草稿中是否含有句中非開頭的 `@成员` 提及。
  TeamMember? get midSentenceMention {
    final team = summary;
    if (team == null) return null;
    return midSentenceTeamMention(draft.text, team.members);
  }

  bool _isForcedToLeader(String text, TeamSummary team) {
    final sid = _forceLeaderForMentionSid;
    if (sid == null) return false;
    return midSentenceTeamMention(text, team.members)?.sessionId == sid;
  }

  /// 現在的收件人：@ 了成員是那位（除非使用者已針對該句中提及切換為發給統籌），沒有時是目前當值統籌。
  ({TeamMember? target, bool mentioned}) recipient([String? text]) {
    final team = summary;
    if (team == null) return (target: leader, mentioned: false);
    final raw = text ?? draft.text;
    if (_isForcedToLeader(raw, team)) return (target: leader, mentioned: false);
    return resolveTeamTargetForSummary(raw, team);
  }

  /// 收件人是當值統籌（照舊走會話的路：`/` 命令、插入當前回合、統籌輸入權檢查；交接凍結無收件人時不走統籌直達路徑）。
  bool toLeader([String? text]) {
    final r = _locked ?? recipient(text);
    final target = r.target;
    if (target == null) return summary?.leaderVacation?.isTransitioning != true;
    return !r.mentioned && target.isLeadershipSeat || target.sessionId == leader?.sessionId;
  }

  (String?, bool, String?)? _lastTargetKey;

  void _onDraftChanged() {
    final team = summary;
    final midSid = team == null ? null : midSentenceTeamMention(draft.text, team.members)?.sessionId;
    if (_forceLeaderForMentionSid != null && midSid != _forceLeaderForMentionSid) {
      _forceLeaderForMentionSid = null;
    }
    final r = recipient();
    final key = (r.target?.sessionId, r.mentioned, midSid);
    if (_lastTargetKey != key) {
      _lastTargetKey = key;
      notifyListeners();
    }
  }

  /// 團隊內除統籌席位以外的一般成員（供無統籌輸入權時直接選取 `@成员` 發送）。
  List<TeamMember> get nonLeaderMembers => [
    for (final member in summary?.members ?? const <TeamMember>[])
      if (!member.isLeadershipSeat) member,
  ];

  /// 將指定成員填入草稿開頭（`@名称 `，若開頭已有其他 `@成员` 則原地替換避免疊字）並聚焦輸入框，切換收件人為該成員。
  void mentionMember(TeamMember member, {String? taskCode}) {
    _forceLeaderForMentionSid = null;
    final members = summary?.members ?? const <TeamMember>[];
    var body = stripLeadingTeamMention(draft.text, members);
    final code = taskCode?.trim();
    if (code != null && code.isNotEmpty && !body.startsWith(code)) {
      body = body.isEmpty ? '$code ' : '$code $body';
    }
    final prefix = '@${member.displayName} ';
    final next = body.isEmpty ? prefix : '$prefix$body';
    if (_tab == LeaderTab.dashboard) showTab(_conversationTab);
    draft.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    focus.requestFocus();
    notifyListeners();
  }

  /// 從團隊通知列點擊「@ 追问」：依通知條目解析成員並帶入 `@成员`（含任務號）至輸入框。
  void mentionNoticeItem(TeamNoticeItem item) {
    final team = summary;
    if (team == null) return;
    TeamMember? member;
    if (item.sessionId case final sid? when sid.isNotEmpty) {
      member = team.memberBySession(sid);
    }
    if (member == null && item.member.isNotEmpty) {
      member = team.activeMembers.where((m) => m.displayName == item.member).firstOrNull;
    }
    if (member == null || member.isLeadershipSeat) return;
    mentionMember(member, taskCode: item.taskCode);
  }

  /// 取消當前 `@成员` 鎖定並改回發給統籌（開頭 `@成员` 直接移除；句中 `@成员` 保留正文並標記改發統籌）。
  void clearMentionToLeader() {
    final team = summary;
    if (team == null) return;
    final stripped = stripLeadingTeamMention(draft.text, team.members);
    if (stripped != draft.text.trimLeft()) {
      _forceLeaderForMentionSid = null;
      draft.value = TextEditingValue(
        text: stripped,
        selection: TextSelection.collapsed(offset: stripped.length),
      );
      focus.requestFocus();
      notifyListeners();
      return;
    }
    final mid = midSentenceTeamMention(draft.text, team.members);
    if (mid != null) {
      _forceLeaderForMentionSid = mid.sessionId;
      notifyListeners();
    }
  }

  /// 切換句中 `@成员` 是否改為發給統籌。
  void toggleMidSentenceForceLeader() {
    final mid = midSentenceMention;
    if (mid == null) return;
    _forceLeaderForMentionSid = _forceLeaderForMentionSid == mid.sessionId ? null : mid.sessionId;
    notifyListeners();
  }

  /// 預填一段發給統籌的指示（如衝突協調、驗證失敗修復）並切換至對話區聚焦輸入框。
  void prefillLeaderMessage(String text) {
    _forceLeaderForMentionSid = null;
    if (_tab == LeaderTab.dashboard) showTab(LeaderTab.chat);
    draft.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    focus.requestFocus();
    notifyListeners();
  }

  /// 點擊輸入框左下角收件人晶片時彈出收件人切換選單（統籌 + 全部一般成員）。
  void pickRecipientMenu(Rect anchor) {
    final context = _contextOf();
    if (!context.mounted) return;
    final overlay = Overlay.of(context).context.findRenderObject();
    if (overlay is! RenderBox) return;
    final rect = MatrixUtils.transformRect(overlay.getTransformTo(null)..invert(), anchor);
    final lead = leader;
    final current = recipient();
    final members = nonLeaderMembers;
    final scopeReqId = (canFlowDiagram && _tab == LeaderTab.flow && flowMode == TeamFlowMode.byRequirement)
        ? _currentDiagramRequirementId
        : null;
    final leaderTitle = lead?.isDeputyLeader == true ? '发给临时统筹' : '发给统筹';
    final isToLeader = lead != null && (!current.mentioned || current.target?.sessionId == lead.sessionId);
    showContextMenu(
      context,
      x: rect.left,
      y: rect.bottom + 4,
      flipY: rect.top - 4,
      dropdown: true,
      items: [
        if (lead != null && scopeReqId != null && scopeReqId.isNotEmpty) ...[
          MenuEntry(
            id: '__leader_req__',
            label: '$leaderTitle · 关联 $scopeReqId',
            hint: isToLeader && _associateRequirement ? '当前' : null,
            run: () {
              _associateRequirement = true;
              clearMentionToLeader();
              notifyListeners();
            },
          ),
          MenuEntry(
            id: '__leader_global__',
            label: '$leaderTitle（全局，不关联需求）',
            hint: isToLeader && !_associateRequirement ? '当前' : null,
            run: () {
              _associateRequirement = false;
              clearMentionToLeader();
              notifyListeners();
            },
          ),
        ] else if (lead != null)
          MenuEntry(id: '__leader__', label: leaderTitle, hint: isToLeader ? '当前' : null, run: clearMentionToLeader),
        for (final member in members)
          MenuEntry(
            id: member.sessionId,
            label: '@${member.displayName}',
            hint: [
              if (member.taskCode case final code? when code.isNotEmpty) code,
              member.isOnVacation ? '休假' : memberStateLabel(member, cli: memberCli(member.sessionId)),
            ].join(' · '),
            run: () => mentionMember(member),
          ),
      ],
    );
  }

  /// 在交接卡點擊 `@成员` 時彈出一般成員選單，讓無統籌輸入權的裝置仍能直接發送給成員。
  void pickMemberMenu(Rect anchor) {
    final members = nonLeaderMembers;
    if (members.isEmpty) return;
    final context = _contextOf();
    if (!context.mounted) return;
    final overlay = Overlay.of(context).context.findRenderObject();
    if (overlay is! RenderBox) return;
    final rect = MatrixUtils.transformRect(overlay.getTransformTo(null)..invert(), anchor);
    showContextMenu(
      context,
      x: rect.left,
      y: rect.bottom + 4,
      flipY: rect.top - 4,
      dropdown: true,
      items: [
        for (final member in members)
          MenuEntry(
            id: member.sessionId,
            label: '@${member.displayName}',
            hint: [
              if (member.taskCode case final code? when code.isNotEmpty) code,
              member.isOnVacation ? '休假' : memberStateLabel(member, cli: memberCli(member.sessionId)),
            ].join(' · '),
            run: () => mentionMember(member),
          ),
      ],
    );
  }

  String get placeholder {
    final r = recipient();
    final assocId = activeAssociatedRequirementId;
    if (!r.mentioned && assocId != null && (r.target == null || r.target!.isLeadershipSeat)) {
      final ctx = _contextOf();
      final isMobile = ctx.mounted && UiScale.mobileOf(ctx);
      final reqTitle = _currentDiagramRequirementTitle;
      if (!isMobile && reqTitle != null && reqTitle.isNotEmpty) {
        return '围绕「$assocId $reqTitle」交代统筹…';
      }
      return '围绕 $assocId 交代统筹…';
    }
    return teamComposerPlaceholder(r.target, mentioned: r.mentioned, summary: summary);
  }

  /// 輸入框左下角的可點收件人晶片（`发给 统筹 ▾` / `发给统筹 · 关联 R14 ▾` / `发给 @后端开发 ×`），隨時明確告知並允許切換收件人。
  Widget? badge() {
    final r = recipient();
    final target = r.target;
    if (target == null) return null;
    return TeamTargetBadge(
      member: target,
      mentioned: r.mentioned,
      associatedRequirementId: activeAssociatedRequirementId,
      onPick: pickRecipientMenu,
      onClear: r.mentioned && !target.isLeadershipSeat ? clearMentionToLeader : null,
    );
  }

  /// 成員會話這一刻的 CLI 狀態（重新連線時成員狀態寫第幾次）。
  CliState? memberCli(String sessionId) => space.sessions.where((item) => item.id == sessionId).firstOrNull?.cli;

  /// 輸入框頂部的提示橫條：句中非開頭提及 `@成员` 時附 1 行「改为发给统筹」切換條；
  /// @ 休假中原統籌或休假中普通成員時提醒發送規則。
  Widget? aside() {
    final banners = <Widget>[];
    final mid = midSentenceMention;
    if (mid != null) {
      final routedToLeader = _forceLeaderForMentionSid == mid.sessionId;
      banners.add(
        TeamMidSentenceMentionBanner(
          member: mid,
          routedToLeader: routedToLeader,
          onToggle: toggleMidSentenceForceLeader,
        ),
      );
    }
    final r = recipient();
    final target = r.target;
    if (r.mentioned && target != null) {
      if (isPrimaryLeaderOnVacation(target, summary)) {
        banners.add(TeamVacationMentionBanner(member: target, message: teamPrimaryLeaderVacationMentionHint));
      } else if (target.isOnVacation) {
        banners.add(TeamVacationMentionBanner(member: target));
      }
    }
    if (banners.isEmpty) return null;
    if (banners.length == 1) return banners.first;
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: banners);
  }

  /// 打 @ 時列出的成員（帶任務代號、狀態與上下文、額度圖示），後面接專案裡對得上的檔案（明確區分成員與檔案）。
  List<ComposerMentionItem> mentionItems(String query, {List<String>? files, List<String> changed = const []}) {
    final team = summary;
    final members = team == null ? const <TeamMember>[] : matchMentionMembers(team.members, query);
    return [
      for (final member in members)
        () {
          final primaryOff = isPrimaryLeaderOnVacation(member, team);
          final dimmed = member.isOnVacation || primaryOff;
          final taskCode = member.taskCode;
          return ComposerMentionItem(
            insert: member.displayName,
            label: [member.displayName, if (taskCode != null && taskCode.isNotEmpty) taskCode].join(' '),
            title: member.displayName,
            hint: primaryOff
                ? '休假中'
                : (member.isOnVacation ? '休假' : memberStateLabel(member, cli: memberCli(member.sessionId))),
            leading: Opacity(opacity: dimmed ? 0.55 : 1.0, child: AgentIcon(member.agent, size: 15)),
            afterTitle: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 5,
              children: [
                if (taskCode != null && taskCode.isNotEmpty)
                  Builder(
                    builder: (ctx) {
                      final c = TapTheme.colorsOf(ctx);
                      return Container(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0.5),
                        decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(4)),
                        child: Text(
                          taskCode,
                          style: TapText.mono(10.0, height: 13.5, weight: FontWeight.w600, color: c.brand),
                        ),
                      );
                    },
                  ),
                TeamMemberStatusInline(member: member, quota: quota, interactive: false),
              ],
            ),
          );
        }(),
      if (files != null && query.isNotEmpty)
        for (final path in mentionMatches(files, changed, query, 6))
          ComposerMentionItem(
            insert: path,
            label: '文件 $path',
            title: path.split('/').last,
            hint: path,
            leading: Builder(
              builder: (ctx) => TapIconView(TapIcon.fileText, size: 14, color: TapTheme.colorsOf(ctx).mutedFg),
            ),
            afterTitle: Builder(
              builder: (ctx) {
                final c = TapTheme.colorsOf(ctx);
                return Container(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0.5),
                  decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(4)),
                  child: Text('文件', style: TapText.sans(9.6, height: 13.0, color: c.mutedFg)),
                );
              },
            ),
          ),
    ];
  }

  /// 收件人不是統籌時，輸入卡的插件照那位成員的 CLI 與會話建（換了收件人就換）。
  List<ComposerAddon> _memberAddons = const [];
  String? _addonsFor;

  List<ComposerAddon> addons(List<ComposerAddon> leaderAddons, [({TeamMember? target, bool mentioned})? r]) {
    final resolved = r ?? _locked ?? recipient();
    final target = resolved.target;
    if (target == null || target.sessionId == leader?.sessionId || (!resolved.mentioned && target.isLeadershipSeat)) {
      return leaderAddons;
    }
    final key = '${target.agent}\u0000${target.sessionId}';
    if (_addonsFor != key) {
      _dropAddons();
      _addonsFor = key;
      _memberAddons = [
        for (final plugin in setup.plugins ?? composerPlugins)
          plugin(
            ComposerContext(
              agent: target.agent,
              controller: draft,
              focusNode: focus,
              sessionId: target.sessionId.startsWith('pending:') ? null : target.sessionId,
              api: space.api,
              onMissing: onMissing,
            ),
          ),
      ];
    }
    return _memberAddons;
  }

  void _dropAddons() {
    for (final addon in _memberAddons) {
      addon.dispose();
    }
    _memberAddons = const [];
    _addonsFor = null;
  }

  /// 送出前：照原文鎖定收件人，交回那位成員的插件（輸入卡接著做 prepareSend）。
  List<ComposerAddon> beforeSend(String original, List<ComposerAddon> leaderAddons) {
    final r = recipient(original);
    _locked = r;
    return addons(leaderAddons, r);
  }

  void afterSend() {
    _locked = null;
    if (_disposed) return;
    notifyListeners();
  }

  /// 這一頁上傳過的檔案（送出前照收件人改寫引用）。
  final uploads = <TeamUpload>[];

  /// 上傳好的檔案放進草稿的寫法：照現在的收件人（工作樹成員用絕對路徑），寫法照收件人的 CLI。
  String uploadRef(TeamUpload upload) {
    uploads.add(upload);
    final target = recipient().target ?? leader;
    final worktree = target?.useWorktree == true && upload.absolute.isNotEmpty;
    final path = worktree ? upload.absolute : upload.relative;
    return cliOf(target?.agent ?? 'claude')?.fileRef(path) ?? path;
  }

  /// 經團隊的發送接口送出（喚醒收件人、接上團隊說明、忙時排進佇列，時間線記一則 `user_msg`）。上傳引用照最後的收件人改寫。
  /// 收件人是統籌且後端支援 `teamLeaderControl` 時，附上不對其他頁面公開的 [page] 與 [ownerKey] 供後端核對輸入權。
  /// 若送出前本機認為握有輸入權（[wasMine]），遇 409 輸入權拒絕時先經 [onReclaimControl] 重連取回輸入權並自動重送一次。
  Future<bool> send(
    String text, {
    String? page,
    String? ownerKey,
    bool wasMine = false,
    Future<bool> Function()? onReclaimControl,
    String Function(String message)? formatControlDeniedMessage,
    void Function(ApiError error)? onControlDenied,
  }) async {
    final r = _locked ?? recipient(text);
    final target = r.target;
    var body = text.trim();
    if (target != null) {
      body = retargetUploads(body, uploads, agent: target.agent, worktree: target.useWorktree);
    }
    if (body.isEmpty || controller.sending) return false;
    final context = _contextOf();
    final blocked = inactiveLeaderSendError(target, summary, mentioned: r.mentioned);
    if (blocked != null) {
      if (context.mounted) showToast(context, blocked);
      return false;
    }
    final targetIsCurrentLeader =
        target == null || target.sessionId == leader?.sessionId || (!r.mentioned && target.isLeadershipSeat);
    final attachControl = targetIsCurrentLeader && checksLeaderControl;
    final team = summary;
    final forcedLeader = team != null && targetIsCurrentLeader && _isForcedToLeader(text, team);
    final sentFromTab = _tab;
    final targetSid = r.mentioned ? target?.sessionId : (forcedLeader ? leader?.sessionId : null);
    if (targetIsCurrentLeader && !r.mentioned) {
      body = formatOutgoingText(body);
    }

    Future<({String targetName, bool queued})> postOnce() => controller.sendMessage(
      body,
      targetSessionId: targetSid,
      page: attachControl ? page : null,
      ownerKey: attachControl ? ownerKey : null,
    );

    try {
      ({String targetName, bool queued}) result;
      try {
        result = await postOnce();
      } catch (firstFailure) {
        if (attachControl &&
            wasMine &&
            onReclaimControl != null &&
            firstFailure is ApiError &&
            isLeaderControlDeniedError(firstFailure)) {
          // 409 表示後端尚未排入訊息，重送一次不會重複；若已被另一台裝置接管，onReclaimControl 會回 false 而不搶回也不重送。
          final reclaimed = await onReclaimControl();
          if (!reclaimed) rethrow;
          result = await postOnce();
        } else {
          rethrow;
        }
      }
      _forceLeaderForMentionSid = null;
      final now = _contextOf();
      // 尊重使用者當前停留視圖：跨分頁送出成功時彈輕量提示並提供直達動作，消除靜默黑洞。
      final toMember = r.mentioned && target != null && !targetIsCurrentLeader;
      if (now.mounted) {
        if (toMember && sentFromTab != LeaderTab.team) {
          showToast(
            now,
            result.queued ? '已加入 ${result.targetName} 的会话队列' : '已发送给 @${result.targetName}',
            action: (label: '查看动态 ›', run: () => show(chatLatest, tab: LeaderTab.team)),
          );
        } else if (!toMember && (sentFromTab == LeaderTab.team || sentFromTab == LeaderTab.flow)) {
          showToast(
            now,
            result.queued ? '已加入 ${result.targetName} 的会话队列' : '已发送给统筹',
            action: (label: '查看对话 ›', run: () => show(chatLatest, tab: LeaderTab.chat)),
          );
        } else if (result.queued) {
          showToast(now, '已加入 ${result.targetName} 的会话队列');
        }
      }
      if (!toMember) {
        asked();
      }
      return true;
    } catch (failure) {
      var denied = false;
      if (attachControl && failure is ApiError && isLeaderControlDeniedError(failure)) {
        denied = true;
        onControlDenied?.call(failure);
      }
      final now = _contextOf();
      if (now.mounted) {
        final raw = teamFailure(failure, '发送');
        final shown = denied && formatControlDeniedMessage != null ? formatControlDeniedMessage(raw) : raw;
        showToast(now, shown);
      }
      return false;
    }
  }

  // ── 對話 ──

  /// 「团队动态」的每一列（[ChatInsert]：對話清單只建看得到的，往上看時新的列不推動畫面）。時間嚴格遞增，照排法的順序放。
  /// 只看團隊通知時，更早的通知在還沒讀進來的對話紀錄裡（[moreNotices]），由會話頁往前讀。
  List<ChatInsert> inserts({bool moreNotices = false, bool loadingNotices = false, VoidCallback? onOlderNotices}) {
    final team = summary;
    if (team == null || !controller.loaded) return const [];
    final rows = _shownRows;
    final people = TeamChatPeople(summary: team, onOpenSession: setup.onOpenSession);
    final firstWaiting = rows.whereType<TeamChatWaitingRow>().firstOrNull?.key;
    final notices = _chatFocus == TeamChatFocus.notices || _chatFocus == TeamChatFocus.issueNotices;
    final older = notices ? moreNotices && onOlderNotices != null : _chatFocus == null && controller.hasOlder;
    final trust = _chatFocus == TeamChatFocus.waiting ? _sameFolderTrusts() : null;
    var at = rows.firstOrNull?.at ?? clock.now().millisecondsSinceEpoch;
    at -= 2;
    final out = <ChatInsert>[
      if (older)
        ChatInsert(
          key: 'chat-older',
          at: at,
          builder: (_) => TeamChatOlder(
            label: notices ? '读取更早的通知' : '读取更早的动态',
            busy: notices ? loadingNotices : controller.loadingOlder,
            onTap: notices ? onOlderNotices! : () => unawaited(ops.loadOlder()),
          ),
        ),
    ];
    at += 1;
    TeamChatRow? last;
    for (final row in rows) {
      at = row.at > at ? row.at : at + 1;
      // 接著同一位說的、並排的幾行靠近一些，換人說話時隔開。
      final gap = switch (row) {
        TeamChatMessageRow(:final merged, :final sameSender) => merged || sameSender ? -5.0 : 4.0,
        TeamChatWorkingRow() when last is TeamChatWorkingRow => -9.0,
        TeamChatProcessRow() => -3.0,
        _ => 2.0,
      };
      out.add(
        ChatInsert(
          key: row.key,
          at: at,
          gap: gap,
          builder: (context) => TeamChatEnter(
            key: ValueKey('chat-row:${row.key}'),
            fresh: clock.now().millisecondsSinceEpoch - (_freshAt[row.key] ?? 0) < 600,
            child: _rowOf(context, row, people, team, firstWaiting: row.key == firstWaiting),
          ),
        ),
      );
      last = row;
    }
    // 篩選後停在最下面：放在最後一則之後，不必往上找。
    if (trust != null) {
      out.add(
        ChatInsert(
          key: 'chat-trust-all',
          at: at + 1,
          builder: (_) => TeamChatTrustAll(
            count: trust.targets.length,
            path: trust.path,
            onTrust: () => ops.trustMembersStartup(trust.targets),
          ),
        ),
      );
    }
    return out;
  }

  Widget _rowOf(
    BuildContext context,
    TeamChatRow row,
    TeamChatPeople people,
    TeamSummary team, {
    required bool firstWaiting,
  }) {
    final now = clock.now().millisecondsSinceEpoch;
    switch (row) {
      case TeamChatDayRow():
        return TeamChatDayView(label: teamChatDayLabel(row.at, now: now));
      case TeamChatMessageRow():
        final dispatch = row.kind == TeamChatMessageKind.dispatch;
        final member = people.memberOf(dispatch ? row.to.sessionId : row.from.sessionId);
        final task = row.card?.task;
        final paused = row.paused;
        return TeamChatMessageView(
          row: row,
          people: people,
          folds: chatFolds,
          meta: [
            if (row.kind == TeamChatMessageKind.report && task?.status == 'done')
              ?teamWorkTimeText(row.card!, now: now),
          ],
          menu: dispatch ? _taskMenu(task) : const [],
          onOpenProcess: _processOf(member, row.card),
          onMention: _mentionOf(member, row.taskCode),
          below: paused == null ? null : _recoveryOf(paused),
        );
      case TeamChatProcessRow():
        return TeamChatProcessView(row: row, people: people, folds: chatFolds, noticeOf: _noticeOf);
      case TeamChatSystemRow():
        final event = row.event;
        final paused = row.paused;
        final text = teamWorkLogText(event);
        return TeamChatSystemView(
          row: row,
          folds: chatFolds,
          initialOpen: paused != null,
          detail: event.kind == 'verify'
              ? (_) => TeamChatVerifyDetail(
                  job: event.verifyJob,
                  summary: team,
                  onOpen: (job) => openInspector(TeamInspectorTab.verify, verifyJob: job),
                )
              : paused != null
              ? (_) => Center(child: _recoveryOf(paused) ?? const SizedBox.shrink())
              : text.contains('\n')
              ? (_) => TeamChatSystemText(text: text)
              : null,
        );
      case TeamChatWorkingRow():
        final task = row.card.task;
        return TeamChatWorkingView(
          row: row,
          people: people,
          folds: chatFolds,
          elapsed: teamChatElapsed(now - row.at),
          status: TeamMemberStatusInline(member: row.member, quota: quota),
          onOpenProcess: _processOf(row.member, row.card),
          onMention: _mentionOf(row.member, row.card.taskCode),
          onStop: task == null || !_stoppable(task) ? null : () => unawaited(ops.stopTask(task.id)),
          onCancel: task == null || !_stoppable(task) || !canCancel ? null : () => unawaited(ops.cancelTask(task.id)),
        );
      case TeamChatIssueRow():
        final member = people.memberOf(row.sessionId);
        final taskId = row.taskId;
        final action = taskId == null ? null : controller.taskActions[taskId];
        final attention = row.item?.attention;
        return TeamChatIssueView(
          row: row,
          people: people,
          onOpenProcess: _processOf(member, row.card),
          onMention: _mentionOf(member, row.taskCode),
          child: row.quota
              ? TeamChatQuotaBody(
                  taskAction: action,
                  onReassign: taskId == null ? null : (anchor) => ops.openReassign(anchor, taskId),
                )
              : attention == null
              ? _issueBody(row.item!)
              : TeamWatchdogBox(
                  key: ValueKey('watchdog-box:${attention.id}'),
                  attention: attention,
                  embedded: true,
                  noticeRounds: row.item?.task?.noticeRounds,
                  deliveredAt: row.item?.task?.deliveredAt,
                  taskAction: action,
                  loadingLastReply: controller.loadingLastReplies.contains(attention.id),
                  errorText: controller.watchdogErrors[attention.id],
                  nextRequestId: controller.nextWatchdogRequestId,
                  onViewLastReply: (att) => unawaited(ops.openWatchdogLastReply(att)),
                  onResend: ops.watchdogResend,
                  onRemind: (att) => unawaited(ops.watchdogRemind(att)),
                  onReassign: ops.openWatchdogReassign,
                  onViewApproval: (att) => _focusApproval(att.approvalId),
                  onCancelTask: canCancel && taskId != null ? (id) => unawaited(ops.cancelTask(id)) : null,
                ),
        );
      case TeamChatWaitingRow():
        return TeamChatWaitingView(
          row: row,
          people: people,
          folds: chatFolds,
          // 只看等你處理的時全部展開；平時只展開最早的一項。
          initialOpen: firstWaiting || _chatFocus == TeamChatFocus.waiting,
          child: buildPendingCard(context, row.item, embedded: true) ?? const SizedBox.shrink(),
        );
    }
  }

  /// 沒有看守細節的異常：統籌無法接收通知（喚醒、查看佇列的操作在對話區頂端的橫幅），或暫停的任務。
  Widget _issueBody(TeamPendingItem item) {
    final leader = item.kind == TeamPendingKind.leaderUnavailable;
    final text = Text(leader ? '${item.summary}，处理方式见上方提示。' : item.summary, style: TapText.sans(12.0, height: 18.0));
    if (leader) return text;
    final recovery = _recoveryOf(item);
    if (recovery == null) return text;
    final cause = item.note?.trim() ?? '';
    if (cause.isEmpty) return recovery;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(cause, style: TapText.sans(12.0, height: 18.0)),
        recovery,
      ],
    );
  }

  bool _started(TeamMember? member) =>
      member != null && !member.isStandby && !member.sessionId.startsWith('pending:') && !member.isLeadershipSeat;

  VoidCallback? _processOf(TeamMember? member, TeamWorkCard? card) =>
      _started(member) ? () => openProcess(member!, card) : null;

  VoidCallback? _mentionOf(TeamMember? member, String? code) =>
      member == null || member.isLeadershipSeat ? null : () => mentionMember(member, taskCode: code);

  static bool _stoppable(TeamTask task) => const {'running', 'waiting_approval', 'pending'}.contains(task.status);

  /// 派工那一則「⋯」裡的操作：還沒結束的任務可以停止、不再处理。
  List<MenuEntry> _taskMenu(TeamTask? task) => [
    if (task != null && _stoppable(task) && !controller.taskActions.containsKey(task.id)) ...[
      MenuEntry(id: 'stop', label: '停止', run: () => ops.stopTask(task.id)),
      if (canCancel) MenuEntry(id: 'cancel', label: '不再处理', run: () => ops.cancelTask(task.id)),
    ],
  ];

  /// 暫停任務的操作；沒寫是哪一項任務的（舊紀錄）沒有可按的，是 null。
  Widget? _recoveryOf(TeamPendingItem item) => switch (item.taskId) {
    final taskId? when taskId.isNotEmpty => TeamChatRecovery(
      taskId: taskId,
      taskAction: controller.taskActions[taskId],
      onRetry: (id) => unawaited(ops.retryTask(id)),
      onReassign: ops.openReassign,
      onCancel: canCancel ? (id) => unawaited(ops.cancelTask(id)) : null,
    ),
    _ => null,
  };

  /// 執行紀錄裡一則團隊通知的內容：跟統籌收到的是同一張卡片（條目可以跳到那項任務，原文可以展開）。
  Widget _noticeOf(BuildContext context, TeamChatNotice notice) {
    final item = _noticeItems[notice.key];
    final view = item == null ? null : userItem(item, tab: LeaderTab.team);
    return view?.replace ?? (item == null ? const SizedBox.shrink() : TeamChatSystemText(text: item.text));
  }

  /// 兩位以上成員停在信任同一個資料夾：可以一次全部信任（人數最多的那一個資料夾）。
  ({String path, List<({String sessionId, String startup})> targets})? _sameFolderTrusts() {
    if (!ops.canAnswerScreen) return null;
    final groups = <(String, String), List<({String sessionId, String startup})>>{};
    for (final item in pendingItems()) {
      final startup = switch (item.kind) {
        TeamPendingKind.startupTrust => 'trust',
        TeamPendingKind.startupHooks => 'hooks',
        _ => null,
      };
      final sid = item.sessionId;
      final path = _workPathOf(item)?.trim() ?? '';
      if (startup == null || sid == null || path.isEmpty) continue;
      (groups[(startup, path)] ??= []).add((sessionId: sid, startup: startup));
    }
    ({String path, List<({String sessionId, String startup})> targets})? best;
    for (final MapEntry(key: (_, path), value: targets) in groups.entries) {
      if (targets.length >= 2 && targets.length > (best?.targets.length ?? 0)) best = (path: path, targets: targets);
    }
    return best;
  }

  /// 統籌收到的訊息：只有通知的那一則畫成「团队通知」卡片，跟你的訊息一起送的附加內容收在泡泡下面一行，點開是同一種
  /// 卡片。兩種都一條進展一列，點了跳到那張成員卡片，原文全文可以展開。
  /// 在「团队动态」畫成卡片的那幾則（[LeaderRounds.cards]），在「对话」（[tab]，沒給時是現在看的那一份）只寫一行小字。
  ChatUserView? userItem(UserItem item, {LeaderTab? tab}) {
    // 有後端 `origin` 時直接照它呈現；舊紀錄無 `origin` 時再退回比對團隊時間線與文字規則。
    final found = _leaderPromptOf(item.text, item.at ?? 0, origin: item.origin, hasImages: (item.images ?? 0) > 0);
    if ((tab ?? conversationTab) != LeaderTab.team && _rounds.isCard(item.key)) {
      return (
        text: null,
        above: null,
        below: null,
        replace: TeamNoticeLine(
          key: ValueKey('notice-line:${item.key}'),
          label: leaderNoticeLineLabel(found?.prompt),
          at: item.at,
          onTap: () => showNotice(item.key),
        ),
      );
    }
    if (found == null) return null;
    final (:prompt, :event) = found;
    if (prompt.kind == LeaderPromptKind.handoff) {
      final handoffText = prompt.preface ?? item.text;
      final openFile = onOpenFile == null ? null : (String path) => onOpenFile!(path, sessionId: leader?.sessionId);
      return buildTeamSystemUserView(
        item: item,
        prompt: prompt,
        text: handoffText,
        entries: <TeamNoticeEntry>[(item: teamHandoffNoticeItem(handoffText), title: null, key: null)],
        markdown: true,
        onReveal: show,
        onFile: openFile,
      );
    }
    final text = prompt.kind == LeaderPromptKind.notice ? prompt.preface ?? item.text : prompt.preface ?? '';
    var entries = _noticeEntries(text, event, sections: prompt.sections);
    if (entries.isEmpty && prompt.kind == LeaderPromptKind.notice && item.origin?.preface != null) {
      entries = _noticeEntries(item.origin!.preface!.body, event);
    }
    final isMarkdown = isNoticeMarkdownEvent(event) || isMarkdownNoticeText(text);
    final openFile = onOpenFile == null
        ? null
        : (String path) {
            final sid = resolveNoticeFileSessionId(
              path,
              text: text,
              items: [for (final e in entries) e.item],
              summary: summary,
            );
            onOpenFile!(path, sessionId: sid);
          };
    return buildTeamSystemUserView(
      item: item,
      prompt: prompt,
      text: text,
      entries: entries,
      markdown: isMarkdown,
      onReveal: show,
      onFile: openFile,
    );
  }

  /// 輪次導覽寫的提問（[Conversation.promptText]）：跟 [userItem] 同一種拆法，有後端 `origin` 時直接依它決定，
  /// 舊紀錄無 `origin` 時再退回比對，有事件時條數照事件，跟卡片的小標一致。
  String railText(String text, int? at, {MessageOrigin? origin}) {
    final found = _leaderPromptOf(text, at ?? 0, origin: origin);
    return found == null ? text : leaderRailLabel(found.prompt, text);
  }

  /// 統籌收到的一則訊息（時間 [at]）拆成 Tap-Code 接上的部分與你打的字，帶著對應的通知事件；你自己打的、或沒有接上任何
  /// 東西時是 null（照你的訊息畫）。
  ({LeaderPrompt prompt, TeamEvent? event})? _leaderPromptOf(
    String text,
    int at, {
    MessageOrigin? origin,
    bool hasImages = false,
  }) {
    if (origin == null && _typed(text)) return null;
    var prompt = leaderPrompt(text, origin: origin, typed: origin == null ? _typed : null, hasImages: hasImages);
    if (prompt.kind == LeaderPromptKind.plain) return null;
    // 通知事件：只有通知的那一則照送出時間對，跟你的訊息一起送的照 withMessage 那一筆；驗證結果、評價請求沒有 entries。
    final isWatchdogOnly = prompt.watchdog && !prompt.notice;
    final event = prompt.verify != null
        ? (prompt.kind == LeaderPromptKind.notice
              ? teamDirectVerifyEvent(controller.events, at, sessionId: leader?.sessionId)
              : null)
        : prompt.reviewRequest
        ? teamReviewNoticeEvent(controller.events, text)
        : (!prompt.notice && !isWatchdogOnly)
        ? null
        : isWatchdogOnly
        ? (prompt.kind == LeaderPromptKind.notice ? teamNoticeEvent(controller.events, at, watchdog: true) : null)
        : prompt.kind == LeaderPromptKind.notice
        ? teamNoticeEvent(controller.events, at)
        : _messageNoticeEvent(at);
    // 有事件時小標的條數照事件，跟卡片的列數一致（評價請求每段顯示當段成員數，直接驗證固定 1 條）。
    if (!prompt.reviewRequest &&
        prompt.verify == null &&
        event?.payload['entries'] != null &&
        (event!.payload['entries'] as List).isNotEmpty) {
      final count = (event.payload['entries'] as List).length;
      prompt = isWatchdogOnly ? prompt.withWatchdogs(count) : prompt.withNotices(count);
    }
    return (prompt: prompt, event: event);
  }

  /// 這則是不是你自己送給統籌的原樣（團隊時間線上的 `user_msg`），供對話頁同步佇列時區分使用者訊息與系統通知。
  bool isUserTyped(String text) => _typed(text);

  /// 這則是不是你自己送給統籌的原樣（團隊時間線上的 `user_msg`）。空白壓成一格再比：CLI 的紀錄裡換行可能變成空白
  /// （CLI 紀錄可能把換行壓成空白，逐字比對會讓貼上的通知原文被誤認為系統通知）。
  bool _typed(String text) {
    final events = controller.events;
    if (!identical(events, _typedOf)) {
      // 事件清單只會整份換掉、不原地改：照同一份快取，輪次導覽每一輪、每則泡泡都要問。
      _typedOf = events;
      _typedTexts = {
        for (final event in events)
          if (event.payload['text'] case final String typed when event.kind == 'user_msg') _squash(typed),
      };
    }
    return _typedTexts.contains(_squash(text));
  }

  List<TeamEvent>? _typedOf;
  Set<String> _typedTexts = const {};

  static String _squash(String text) => squashTeamText(text);

  /// 跟你的訊息一起送的那一筆通知事件（`withMessage`）：時間在這則訊息前後 60 秒內，取最近的一筆。
  TeamEvent? _messageNoticeEvent(int at) {
    TeamEvent? found;
    var nearest = 60001;
    for (final event in controller.events) {
      if (!event.isLeaderNotice || event.payload['withMessage'] != true) continue;
      final delivered = event.payload['deliveredAt'];
      final gap = ((delivered is num ? delivered.toInt() : event.createdAt) - at).abs();
      if (gap < nearest) (found, nearest) = (event, gap);
    }
    return found;
  }

  /// 卡片上的每一列：原文拆出的進展照事件的 `entries` 補上成員與任務，任務標題照團隊的任務，能對到成員卡片的可以點。
  List<TeamNoticeEntry> _noticeEntries(String text, TeamEvent? event, {List<TeamPromptSection> sections = const []}) {
    final raw = event?.payload['entries'];
    final cards = layout.cards;
    final all = tasks;
    final team = summary;
    return [
      for (final item in teamNoticeItems(
        text,
        entries: raw is List ? raw : const [],
        sections: sections,
        // 休假的回歸時間照本機時區寫，測試固定時區與現在時間時照成員面板那一組。
        utcOffset: debugVacationUtcOffset,
        nowLocal: debugVacationNowMs == null
            ? null
            : vacationUtcToLocal(debugVacationNowMs!, utcOffset: debugVacationUtcOffset),
      ))
        () {
          final matchedTask = item.taskId != null
              ? all[item.taskId]
              : item.taskCode == null
              ? null
              : all.values.where((t) => t.code == item.taskCode).firstOrNull;
          final resolvedSid = item.sessionId ?? matchedTask?.assigneeSessionId;
          final resolvedMember = item.member.isNotEmpty
              ? item.member
              : (resolvedSid == null ? '' : team?.memberBySession(resolvedSid)?.displayName ?? '');
          final enriched =
              (matchedTask != null && item.taskId == null) ||
                  (resolvedSid != item.sessionId) ||
                  (resolvedMember != item.member)
              ? TeamNoticeItem(
                  kind: item.kind,
                  member: resolvedMember,
                  sessionId: resolvedSid,
                  taskId: item.taskId ?? matchedTask?.id,
                  taskCode: item.taskCode ?? matchedTask?.code,
                  taskTitle: item.taskTitle ?? matchedTask?.title,
                  result: item.result,
                  detail: item.detail,
                  content: item.content,
                  tone: item.tone,
                )
              : item;
          return (item: enriched, title: matchedTask?.title, key: _entryCard(enriched, cards)?.key);
        }(),
    ];
  }

  TeamWorkCard? _entryCard(TeamNoticeItem item, List<TeamWorkCard> cards) {
    if (item.taskId case final taskId?) {
      final byTask = cards.where((card) => card.taskId == taskId).firstOrNull;
      if (byTask != null) return byTask;
    }
    final sid = item.sessionId;
    if (sid == null) return null;
    return cards.where((card) => card.sessionId == sid).lastOrNull;
  }

  String? _workPathOf(TeamPendingItem item) {
    final session = item.session;
    if (session == null) return null;
    final project = space.projects.where((p) => p.id == session.projectId).firstOrNull;
    return sessionWorkPath(session.worktree, project?.path, session.directory);
  }

  /// 「对话」分頁往上捲離底部時，頂部浮出 32px 折疊態的待處理條，不切分頁就能就地展開審批（「团队动态」由概況列與清單
  /// 最下面的泡泡處理，不放這一條）。
  Widget? pinnedPendingBanner(
    BuildContext context, {
    required LeaderTab activeTab,
    double? maxHeight,
    bool keyboardOpen = false,
  }) {
    if (activeTab != LeaderTab.chat || !_chatScrolledAway) return null;
    final now = clock.now().millisecondsSinceEpoch;
    final items = pendingItems();
    if (items.isEmpty) return null;
    return TeamPendingPinnedBar(
      key: ValueKey('team-pending-pinned-chat:$teamId'),
      items: items,
      nowMs: now,
      maxHeight: maxHeight,
      keyboardOpen: keyboardOpen,
      initialCollapsed: true,
      workPathOf: _workPathOf,
      onTrustAll: ops.canAnswerScreen ? ops.trustMembersStartup : null,
      cardBuilder: buildPendingCard,
      onLocate: _showPendingItem,
    );
  }

  /// 為單一 [TeamPendingItem] 建立處理卡片（「对话」底部、往上捲時的待處理條與「团队动态」的琥珀泡泡共用；泡泡裡是 [embedded]）。
  Widget? buildPendingCard(BuildContext context, TeamPendingItem item, {bool embedded = false}) {
    final sid = item.sessionId;
    switch (item.kind) {
      case TeamPendingKind.approval || TeamPendingKind.sessionApproval:
        final event = item.event;
        if (event == null || sid == null) return null;
        return TeamApprovalCard(
          event: event,
          agent: ops.agentOf(sid),
          approving: event.approvalId == null ? null : controller.decidingApprovals[event.approvalId],
          fieldAddons: ops.addonsFor(sid),
          embedded: embedded,
          onDecide: event.approvalId == null
              ? null
              : (decision, {message, answers, option, persist = false}) => unawaited(
                  ops.decideApproval(
                    event,
                    sid,
                    decision,
                    message: message,
                    answers: answers,
                    option: option,
                    persist: persist,
                  ),
                ),
          onOpenSession: () => ops.enterSession(sid, terminal: item.terminalOnly),
        );
      case TeamPendingKind.startupTrust ||
          TeamPendingKind.startupHooks ||
          TeamPendingKind.startupChoice ||
          TeamPendingKind.terminalWaiting:
        if (sid == null) return null;
        final session = item.session;
        final project = session == null ? null : space.projects.where((p) => p.id == session.projectId).firstOrNull;
        final workPath = session == null ? null : sessionWorkPath(session.worktree, project?.path, session.directory);
        final startupAction = item.kind == TeamPendingKind.startupTrust
            ? 'trust'
            : item.kind == TeamPendingKind.startupHooks
            ? 'hooks'
            : null;
        return TeamMemberWaitingCard(
          item: item,
          workPath: workPath,
          trusting: controller.trustingMembers.contains(sid),
          embedded: embedded,
          onTrust: startupAction == null || !ops.canAnswerScreen
              ? null
              : () => unawaited(ops.trustMemberStartup(sid, startupAction)),
          onOpenSession: () => ops.enterSession(sid, terminal: true),
        );
      case TeamPendingKind.pausedTask:
        final taskId = item.taskId;
        if (taskId == null) return null;
        return TeamTaskRecoveryRow(
          taskId: taskId,
          taskAction: controller.taskActions[taskId],
          label: [if (item.taskCode != null && item.taskCode!.isNotEmpty) item.taskCode!, '已暂停'].join(' · '),
          note: item.event?.text ?? item.note ?? '',
          onRetryTask: (id) => unawaited(ops.retryTask(id)),
          onReassignTask: ops.openReassign,
          onCancelTask: canCancel ? (id) => unawaited(ops.cancelTask(id)) : null,
        );
      case TeamPendingKind.watchdog || TeamPendingKind.leaderUnavailable:
        return null;
    }
  }

  /// 「对话」最下面還沒處理的成員待處理卡片（跟「团队动态」用同一份 [pendingItems]）。每一張上面一行寫成員與任務。
  List<Widget> pending(BuildContext context) {
    final team = summary;
    if (team == null) return const [];
    final c = TapTheme.colorsOf(context);
    final items = pendingItems();
    final out = <Widget>[];
    for (final item in items) {
      if (!item.showInFooter) continue;
      final body = buildPendingCard(context, item);
      if (body == null) continue;
      out.add(
        Column(
          key: ValueKey('pending:${item.id}'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 4,
          children: [
            Text(
              item.cardHeading,
              style: TapText.sans(11.0, height: 16.0, weight: FontWeight.w600, color: c.mutedFg),
            ),
            // 卡片往外伸出自己的內距，裡面的字跟正文在同一條左緣（會話頁的批准卡也是）。
            Outset.sides(chatOutset(context), child: body),
          ],
        ),
      );
    }
    return out;
  }

  /// 「团队」的檢查器（右側欄的分頁、手機推入的一頁共用）。
  Widget inspector({
    required TeamInspectorTab tab,
    required ValueChanged<TeamInspectorTab> onTab,
    required VoidCallback onClose,
    bool embedded = true,
    String? focusVerifyJob,
  }) {
    final team = summary;
    if (team == null) return const SizedBox.shrink();
    return scope(
      Builder(
        builder: (inspectorContext) => _inspectorOf(
          team,
          inspectorContext: inspectorContext,
          tab: tab,
          onTab: onTab,
          onClose: onClose,
          embedded: embedded,
          focusVerifyJob: focusVerifyJob,
        ),
      ),
    );
  }

  Widget _inspectorOf(
    TeamSummary team, {
    required BuildContext inspectorContext,
    required TeamInspectorTab tab,
    required ValueChanged<TeamInspectorTab> onTab,
    required VoidCallback onClose,
    required bool embedded,
    String? focusVerifyJob,
  }) {
    void closeMobileInspector() {
      if (inspectorContext.mounted && UiScale.mobileOf(inspectorContext)) {
        final nav = Navigator.maybeOf(inspectorContext);
        if (nav != null && nav.canPop()) {
          nav.pop();
        } else {
          onClose();
        }
      }
    }

    return TeamInspector(
      summary: team,
      quota: quota,
      tasks: controller.tasks,
      changes: controller.changes,
      changesError: controller.changesError,
      loadingChanges: controller.loadingChanges,
      merging: controller.merging,
      wakingMembers: controller.wakingMembers,
      taskActions: controller.taskActions,
      canCancel: canCancel,
      embedded: embedded,
      tab: tab,
      onTabChanged: onTab,
      onClose: onClose,
      onOpenSession: (id) {
        closeMobileInspector();
        if (id == screenSessionId || id == leader?.sessionId) {
          show(chatLatest, tab: LeaderTab.chat);
        }
        setup.onOpenSession(id);
      },
      onWakeMember: (member, {openAfter = false}) => unawaited(ops.wakeMember(member, openAfter: openAfter)),
      onRetryTask: (id) => unawaited(ops.retryTask(id)),
      onStopTask: (id) => unawaited(ops.stopTask(id)),
      onCancelTask: (id) => unawaited(ops.cancelTask(id)),
      onReassignTask: ops.openReassign,
      onOpenTask: (id) {
        closeMobileInspector();
        showTask(id);
      },
      onMentionMember: (member) {
        closeMobileInspector();
        mentionMember(member);
      },
      onOpenFile: onOpenFile,
      onPrefillLeader: (text) {
        closeMobileInspector();
        prefillLeaderMessage(text);
      },
      onAddMember: () => unawaited(ops.openAddMemberSheet(team)),
      onRemoveMember: (member) => ops.removeMember(member, rethrowError: true),
      onLoadChanges: () => unawaited(controller.loadChanges()),
      onMergeBranches: (ids, commitDirty) => unawaited(ops.mergeBranches(ids, commitDirty: commitDirty)),
      controller: controller,
      fieldAddonsFor: ops.addonsFor,
      onOpenProcess: openProcess,
      canReview: space.capabilities['teamReviews'] == true,
      onRequestReviews: ({member}) => ops.requestReviews(team, member: member),
      canVacation: space.capabilities['teamVacation'] == true,
      canRename: space.capabilities['teamMemberRename'] == true,
      onSetVacation: (member, {until}) => ops.setMemberVacation(member, until: until),
      onEndVacation: ops.endMemberVacation,
      canLeaderLeave: canLeaderLeave,
      onOpenLeaderLeave: isEffectiveLeaderSessionEnded(team, sessions: space.sessions)
          ? null
          : () => unawaited(ops.openLeaderLeaveSheet(team)),
      onOpenLeaderReturn: isEffectiveLeaderSessionEnded(team, sessions: space.sessions)
          ? null
          : () => unawaited(ops.openLeaderReturnSheet(team)),
      onOpenLeaderHandoffDetail: (termId) => unawaited(ops.openLeaderHandoffDetail(termId)),
      onUpdateLeaderLeaveUntil: (vac, {required until, expectedRevision, requestId}) =>
          ops.updateLeaderLeaveUntil(vac, until: until, expectedRevision: expectedRevision, requestId: requestId),
      canVerify: space.capabilities['teamVerify'] == true,
      canWatchdog: canWatchdog,
      onWatchdogLastReply: (att) => unawaited(ops.openWatchdogLastReply(att)),
      onWatchdogResend: ops.watchdogResend,
      onWatchdogRemind: (att) => unawaited(ops.watchdogRemind(att)),
      onWatchdogReassign: ops.openWatchdogReassign,
      onWatchdogApproval: (att) => _focusApproval(att.approvalId),
      focusVerifyJob: focusVerifyJob,
      focusMemberDetail: _detailTarget,
      onFocusMember: (member) {
        closeMobileInspector();
        locate(member);
      },
    );
  }
}
