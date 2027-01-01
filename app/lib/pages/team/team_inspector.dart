// 團隊的檢查器：任务、成员、验证、分支改动四段。電腦是右側欄，手機是推入的一頁；
// 團隊模式的統籌會話頁放在右側欄的「团队」分頁裡，舊的團隊頁（統籌還沒啟動、舊的後端）照舊放在右邊。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart' show LogicalKeyboardKey, TextInputAction;
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show Tooltip;

import '../../logic/diff.dart' show parseUnifiedDiff;
import '../../logic/limits.dart' show Pace;
import '../../logic/settings_nav.dart' show agentLabel;
import '../../logic/team.dart';
import '../../logic/team_member_detail.dart' show reviewableLeaderTargetText, teamMemberModelLine, teamMemberSeatKey;
import '../../logic/team_task_groups.dart';
import '../../state/team_task_pages.dart';
import '../../state/teams.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/context_menu.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/float_portal.dart' show RouteBackScope;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/sheet.dart';
import '../../ui/toast.dart';
import '../../ui/ui_scale.dart';
import '../session/addon_field.dart' show FieldAddons, fieldAddonsFor;
import '../session/diff_view.dart' show DiffView;
import '../session/files_panel.dart' show showFilePreviewSheet;
import '../settings/parts.dart' show SettingSwitch;
import 'team_member_detail.dart';
import 'team_verify.dart';
import 'team_member_progress.dart';
import 'team_member_avatar.dart';
import 'team_member_status.dart';
import 'team_tap.dart';
import 'team_watchdog.dart';
import '../../platform/text_input.dart';
import 'member_cli_scope.dart' show memberStateText;

/// 檢查器的分頁：任务、成员、验证、分支改动。
enum TeamInspectorTab { tasks, members, verify, changes }

class TeamInspector extends StatefulWidget {
  const TeamInspector({
    super.key,
    required this.summary,
    required this.quota,
    required this.tasks,
    required this.changes,
    required this.changesError,
    required this.loadingChanges,
    required this.merging,
    required this.wakingMembers,
    required this.taskActions,
    required this.onClose,
    required this.onOpenSession,
    required this.onWakeMember,
    required this.onRetryTask,
    required this.onStopTask,
    required this.onCancelTask,
    required this.canCancel,
    this.onReassignTask,
    this.onOpenTask,
    this.onMentionMember,
    this.onOpenFile,
    this.onPrefillLeader,
    required this.onAddMember,
    required this.onRemoveMember,
    required this.onLoadChanges,
    required this.onMergeBranches,
    required this.controller,
    this.fieldAddonsFor,
    this.onOpenProcess,
    this.canReview = false,
    this.canLeaderReview,
    this.canReviewInterview,
    this.onRequestReviews,
    this.onRequestLeaderReview,
    this.onStartInterview,
    this.canVacation = false,
    this.canRename = false,
    this.onSetVacation,
    this.onEndVacation,
    this.canLeaderLeave = false,
    this.onOpenLeaderLeave,
    this.onOpenLeaderReturn,
    this.onOpenLeaderHandoffDetail,
    this.onUpdateLeaderLeaveUntil,
    this.canVerify = false,
    this.canWatchdog = false,
    this.onWatchdogLastReply,
    this.onWatchdogResend,
    this.onWatchdogRemind,
    this.onWatchdogReassign,
    this.onWatchdogApproval,
    this.focusVerifyJob,
    this.focusMemberDetail,
    this.onFocusMember,
    this.tab,
    this.onTabChanged,
    this.embedded = false,
  });

  final TeamSummary summary;
  final List<Pace> quota;
  final List<TeamTask> tasks;
  final TeamChangesReport? changes;

  /// 讀取「分支改动」失敗的原因（見 TeamController.changesError）。
  final String? changesError;
  final bool loadingChanges;
  final bool merging;
  final Set<String> wakingMembers;

  /// 正在處理的任務（任務 ID → 動作），見 TeamController.taskActions。
  final Map<String, String> taskActions;
  final VoidCallback onClose;
  final ValueChanged<String> onOpenSession;
  final void Function(TeamMember member, {bool openAfter}) onWakeMember;
  final ValueChanged<String> onRetryTask;
  final ValueChanged<String> onStopTask;

  /// 不再處理這個任務；[canCancel] 是後端有這個接口（舊的後端沒有時不放按鈕）。
  final ValueChanged<String> onCancelTask;
  final bool canCancel;

  /// 轉派任務給其他成員（[anchor] 為點擊按鈕的 context，供浮出成員選單）。
  final void Function(BuildContext anchor, String taskId)? onReassignTask;

  /// 點擊任務列跳轉至「团队动态」對應的任務卡片。
  final ValueChanged<String>? onOpenTask;

  /// 從成員卡直接 `@成员` 發訊。
  final ValueChanged<TeamMember>? onMentionMember;

  /// 點擊「分支改动」中的改動／衝突檔案直開檔案預覽或 Diff。
  final void Function(String path, {String? sessionId})? onOpenFile;

  /// 預填一段發給統籌的指示（如衝突協調、驗證失敗修復）。
  final ValueChanged<String>? onPrefillLeader;
  final VoidCallback onAddMember;
  final FutureOr<void> Function(TeamMember member) onRemoveMember;
  final VoidCallback onLoadChanges;

  /// 合併：哪些成員（空的是全部），使用者有沒有選「合并前提交未提交的改动」。
  final void Function(List<String> sessionIds, bool commitDirty) onMergeBranches;

  /// 「验证」分頁讀寫驗證用（驗證的資料與動作都在 TeamController）。
  final TeamController controller;

  /// 為成員詳情裡的角色說明欄位建立對應 CLI 的插件（繁體轉換）。
  final FieldAddons Function(String sessionId)? fieldAddonsFor;

  /// 打開成員的過程頁（使用現有的 `openTeamMemberProcess`）。
  final ValueChanged<TeamMember>? onOpenProcess;

  /// 後端有成員評價接口（`/info` 的 capabilities.teamReviews）：沒有時不顯示評價按鈕與內容。
  final bool canReview;

  /// 後端支援成員單獨評價統籌（`/info` 的 `capabilities.teamLeaderReviews`）；未傳時自動讀取 `controller.space.capabilities`。
  final bool? canLeaderReview;

  /// 後端支援評價後反思訪談（`/info` 的 `capabilities.teamReviewInterviews`）；未傳時自動讀取 `controller.space.capabilities`。
  final bool? canReviewInterview;

  /// 請求統籌評價全部成員（`member == null`）或單一成員。
  final Future<void> Function({TeamMember? member})? onRequestReviews;

  /// 由指定普通成員單獨評價原統籌或臨時統籌（未傳時自動經 `controller.requestLeaderReview` 送出並提示）。
  final Future<TeamLeaderReviewRequestResult?> Function(TeamMember reviewer, TeamReviewableLeader target)?
  onRequestLeaderReview;

  /// 對指定角色發起反思訪談（未傳時自動經 `controller.requestReviewInterview` 送出並提示）。
  final Future<TeamReviewInterview?> Function(TeamMember target, List<String> reviewIds, String? question)?
  onStartInterview;

  /// 後端有成員休假接口（`/info` 的 capabilities.teamVacation）：沒有時不顯示休假區塊。
  final bool canVacation;

  /// 後端支援成員改名（`capabilities.teamMemberRename`）；舊後端名稱只顯示、不能改（只送名稱會回 422）。
  final bool canRename;
  final Future<void> Function(TeamMember member, {int? until})? onSetVacation;
  final Future<void> Function(TeamMember member)? onEndVacation;

  /// 後端有統籌休假接口（`/info` 的 capabilities.teamLeaderLeave）：沒有時不顯示入口。
  final bool canLeaderLeave;
  final VoidCallback? onOpenLeaderLeave;
  final VoidCallback? onOpenLeaderReturn;
  final ValueChanged<String>? onOpenLeaderHandoffDetail;
  final Future<void> Function(
    TeamLeaderVacation vacation, {
    required int? until,
    int? expectedRevision,
    String? requestId,
  })?
  onUpdateLeaderLeaveUntil;

  /// 後端有驗證佇列（`/info` 的 capabilities.teamVerify）：沒有時不放「验证」分頁。
  final bool canVerify;

  /// 後端支援團隊看守與四個看守動作接口（`/info` 的 capabilities.teamWatchdog）。
  final bool canWatchdog;
  final ValueChanged<TeamAttention>? onWatchdogLastReply;
  final Future<bool> Function(TeamAttention attention, {String? requestId})? onWatchdogResend;
  final ValueChanged<TeamAttention>? onWatchdogRemind;
  final void Function(BuildContext anchor, TeamAttention attention)? onWatchdogReassign;
  final ValueChanged<TeamAttention>? onWatchdogApproval;

  /// 從時間線點進來的驗證工作（展開它的日誌）。
  final String? focusVerifyJob;

  /// 從「团队现场」等設定入口直接展開的成員詳情（以遞增 nonce 避免返回列表後重複打開）。
  final ({String sessionId, String seatKey, int nonce})? focusMemberDetail;

  /// 主區點擊成員列時聚焦或前往該成員視圖；未提供時退回點開成員詳情設定。
  final ValueChanged<TeamMember>? onFocusMember;
  final TeamInspectorTab? tab;
  final ValueChanged<TeamInspectorTab>? onTabChanged;
  final bool embedded;

  @override
  State<TeamInspector> createState() => _TeamInspectorState();
}

class _TeamInspectorState extends State<TeamInspector> with WidgetsBindingObserver {
  late TeamInspectorTab _tab = _allowed(widget.tab ?? TeamInspectorTab.tasks);

  /// 後端沒有驗證佇列時「验证」分頁不在，改回「任务」。
  TeamInspectorTab _allowed(TeamInspectorTab tab) =>
      tab == TeamInspectorTab.verify && !widget.canVerify ? TeamInspectorTab.tasks : tab;

  /// 使用者是否勾選「合并前提交未提交的改动」（預設不提交）。
  var _commitDirty = false;

  /// 「任务」分頁的搜尋（編號、標題、成員或批次）：有字時跨分組平鋪結果，清空後回到分組。
  final _taskQuery = TextEditingController();
  final _taskSearchFocus = FocusNode();

  /// 展開了哪些收起的組：本批已完成（`batch:<編號>`）、已取消（`cancelled`）、歷史任務（`history`）。
  final _openTaskGroups = <String>{};

  /// 展開過的組讀到的已結束任務（鍵同 [_openTaskGroups]），與搜尋已結束任務的結果；舊的執行內核一次給全部任務，用不到。
  final _taskPages = <String, TeamTaskPages>{};
  ({String text, TeamTaskPages pages})? _searchPages;
  Timer? _searchTimer;

  /// 「分支改动」中已展開完整檔案清單的分支會話 ID（超過 6 個檔案時可展開檢視全部）。
  final _expandedBranchFiles = <String>{};

  /// 「成员」分頁中已展開「已休假（N）」分組的團隊 ID（預設折疊；輪詢刷新時不重置）。
  final _vacationGroupOpen = <String>{};

  /// 「成员」分頁中已展開「已卸任临时统筹（N）」分組的團隊 ID（預設折疊）。
  final _archivedDeputyGroupOpen = <String>{};

  /// 目前在「成员」分頁內展開檢視與維護的成員（以席位複合鍵保存，避免原統籌與各任臨時統籌 `sortOrder` 皆為 0 時撞鍵）。
  ({String sessionId, String seatKey})? _selectedMember;
  int? _appliedDetailNonce;

  bool get _canLeaderReview =>
      widget.canLeaderReview ?? teamLeaderReviewsSupported(widget.controller.space.capabilities);

  bool get _canReviewInterview =>
      widget.canReviewInterview ?? teamReviewInterviewsSupported(widget.controller.space.capabilities);
  Timer? _watchdogTimer;
  var _tickerEnabled = true;
  var _inBackground = isWatchdogLifecycleBackground();

  bool get _needsWatchdogTick {
    if (!widget.canWatchdog || !_tickerEnabled || _inBackground) return false;
    for (final task in widget.tasks) {
      if (task.status == 'done' || task.status == 'cancelled') continue;
      final kind = task.attention?.kind;
      if (kind == 'noProgress' || kind == 'notStarted') return true;
    }
    for (final member in widget.summary.members) {
      final kind = member.attention?.kind;
      if (kind == 'noProgress' || kind == 'notStarted') return true;
    }
    return false;
  }

  void _syncWatchdogTimer() {
    if (_needsWatchdogTick && _watchdogTimer == null) {
      _watchdogTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (!mounted || !_tickerEnabled || isWatchdogLifecycleBackground()) {
          _inBackground = isWatchdogLifecycleBackground();
          _syncWatchdogTimer();
          return;
        }
        setState(() {});
      });
    } else if (!_needsWatchdogTick && _watchdogTimer != null) {
      _watchdogTimer?.cancel();
      _watchdogTimer = null;
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.focusMemberDetail case final target?) {
      _appliedDetailNonce = target.nonce;
      _tab = TeamInspectorTab.members;
      _selectedMember = (sessionId: target.sessionId, seatKey: target.seatKey);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextTicker = TickerMode.valuesOf(context).enabled;
    final becameVisible = !_tickerEnabled && nextTicker;
    _tickerEnabled = nextTicker;
    _syncWatchdogTimer();
    if (becameVisible && widget.canWatchdog && mounted) {
      setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nextBg = isWatchdogLifecycleBackground(state);
    if (nextBg == _inBackground) return;
    _inBackground = nextBg;
    _syncWatchdogTimer();
    if (!nextBg && _tickerEnabled && widget.canWatchdog && mounted) {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(covariant TeamInspector old) {
    super.didUpdateWidget(old);
    if (old.summary.id != widget.summary.id) {
      _selectedMember = null;
    }
    if (old.controller != widget.controller) _dropTaskPages();
    if (widget.tab != null && _allowed(widget.tab!) != _tab) {
      _tab = _allowed(widget.tab!);
      if (_tab != TeamInspectorTab.members) _selectedMember = null;
    }
    if (widget.focusMemberDetail case final target? when target.nonce != _appliedDetailNonce) {
      _appliedDetailNonce = target.nonce;
      _tab = TeamInspectorTab.members;
      _selectedMember = (sessionId: target.sessionId, seatKey: target.seatKey);
    }
    _syncWatchdogTimer();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _watchdogTimer?.cancel();
    _dropTaskPages();
    _taskQuery.dispose();
    _taskSearchFocus.dispose();
    super.dispose();
  }

  TeamMember? _resolveSelectedMember() {
    final picked = _selectedMember;
    if (picked == null) return null;
    final direct = widget.summary.memberBySession(picked.sessionId);
    if (direct != null) return (!direct.leadershipSeatArchived || _canLeaderReview) ? direct : null;
    // 待啟動／休眠角色按「唤醒」或因評價／反思訪談被喚醒後會拿到真實 sessionId：
    // 照席位複合鍵接上（統籌與各任臨時統籌在後端 sortOrder 均為 0，不可只比對 sortOrder）。
    for (final member in widget.summary.members) {
      if (member.leadershipSeatArchived && !_canLeaderReview) continue;
      final seatKey = teamMemberSeatKey(member, summary: widget.summary);
      if (seatKey == picked.seatKey) {
        _selectedMember = (sessionId: member.sessionId, seatKey: seatKey);
        return member;
      }
    }
    return null;
  }

  void _handleMemberSessionChanged(String nextSessionId) {
    if (!mounted || nextSessionId.isEmpty) return;
    final latestSummary = widget.controller.summary ?? widget.summary;
    final next = widget.summary.memberBySession(nextSessionId) ?? latestSummary.memberBySession(nextSessionId);
    setState(() {
      _selectedMember = (
        sessionId: nextSessionId,
        seatKey: next != null
            ? teamMemberSeatKey(next, summary: latestSummary)
            : (_selectedMember?.seatKey ?? 'member:0'),
      );
    });
  }

  Future<TeamLeaderReviewRequestResult?> _requestLeaderReview(TeamMember reviewer, TeamReviewableLeader target) async {
    if (widget.onRequestLeaderReview case final custom?) {
      return custom(reviewer, target);
    }
    final result = await widget.controller.requestLeaderReview(
      reviewerSessionId: reviewer.sessionId,
      targetSessionId: target.sessionId,
      termId: target.termId,
    );
    if (result != null && mounted) {
      showToast(context, '已请求「${reviewer.displayName}」评价${reviewableLeaderTargetText(target)}');
    }
    return result;
  }

  Future<TeamReviewInterview?> _startReviewInterview(
    TeamMember target,
    List<String> reviewIds,
    String? question,
  ) async {
    if (widget.onStartInterview case final custom?) {
      return custom(target, reviewIds, question);
    }
    final interview = await widget.controller.requestReviewInterview(
      targetSessionId: target.sessionId,
      reviewIds: reviewIds,
      question: question,
    );
    if (interview != null && mounted) {
      showToast(context, '已向「${target.displayName}」发起反思访谈');
    }
    return interview;
  }

  void _switchTab(TeamInspectorTab next) {
    if (_tab == next) return;
    setState(() {
      _tab = next;
      if (next != TeamInspectorTab.members) _selectedMember = null;
    });
    widget.onTabChanged?.call(next);
    if (next == TeamInspectorTab.changes && widget.changes == null && !widget.loadingChanges) {
      widget.onLoadChanges();
    }
    if (next == TeamInspectorTab.verify && widget.controller.verify == null && !widget.controller.loadingVerify) {
      unawaited(widget.controller.loadVerify());
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);

    // [count] 大於 0 時在標籤旁寫數字（帶語意色：失敗／嚴重為紅、待處理／衝突為琥珀、進行中為品牌色）。
    // 採細底線次級分頁語彙（對齊 UnderlineTabs，避免緊貼上方 IconTabs 軌道產生雙重膠囊打架），並保留 TeamTap 與既有語意標籤。
    Widget tabButton(TeamInspectorTab tab, String label, {int count = 0, Color? badgeColor}) {
      final selected = _tab == tab;
      final tint = badgeColor ?? c.warning;
      return TeamTap(
        label: label,
        onTap: () => _switchTab(tab),
        selected: selected,
        radius: TapSizes.radiusXs * k,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Container(
              constraints: BoxConstraints(minHeight: touch ? 39 : 39 * k),
              alignment: Alignment.center,
              padding: EdgeInsets.symmetric(horizontal: 6 * k),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 5 * k,
                children: [
                  Text(
                    label,
                    style: TapText.sans(
                      11.8,
                      weight: selected ? FontWeight.w600 : FontWeight.w500,
                      color: selected ? c.fg : c.mutedFg,
                    ),
                  ),
                  if (count > 0)
                    Container(
                      padding: EdgeInsets.symmetric(horizontal: 5 * k),
                      decoration: BoxDecoration(
                        color: mix(tint, 0.15, c.bg),
                        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                      ),
                      child: Text(
                        '$count',
                        style: TapText.sans(10.4, height: 15.0, weight: FontWeight.w600, color: tint),
                      ),
                    ),
                ],
              ),
            ),
            if (selected)
              Positioned(
                left: 4 * k,
                right: 4 * k,
                bottom: 0,
                height: 2 * k,
                child: DecoratedBox(
                  decoration: BoxDecoration(color: c.brand, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
                ),
              ),
          ],
        ),
      );
    }

    // 四分頁語意角標統計：異常／失敗／衝突以紅或琥珀提示，進行中驗證以品牌色提示。
    final taskGroups = _taskGroups();
    final taskBadgeCount = taskGroups.attention.length;
    final taskBadgeCritical = taskGroups.attention.any(
      (t) => t.status == 'blocked' || (widget.canWatchdog && (t.attention?.isCritical ?? false)),
    );
    final memberIssues = widget.summary.activeMembers.where(
      (m) =>
          m.isWaitingApproval ||
          m.isBlocked ||
          m.isQuotaExhausted ||
          (widget.canWatchdog && !m.isOnVacation && m.attention != null),
    );
    final memberBadgeCount = memberIssues.length;
    final memberBadgeCritical = memberIssues.any(
      (m) => m.isBlocked || m.isQuotaExhausted || (widget.canWatchdog && (m.attention?.isCritical ?? false)),
    );
    final verifyJobs = widget.controller.verify?.jobs ?? const <TeamVerifyJob>[];
    final latestVerifyByName = <String, TeamVerifyJob>{};
    for (final job in verifyJobs) {
      if (job.name.isEmpty) continue;
      final prev = latestVerifyByName[job.name];
      if (prev == null || job.queuedAt > prev.queuedAt) latestVerifyByName[job.name] = job;
    }
    final verifyFailedCount = latestVerifyByName.values.where((j) => j.failed || j.status == 'interrupted').length;
    final verifyActiveCount = widget.summary.stats.verifyRunning + widget.summary.stats.verifyQueued;
    final verifyBadgeCount = verifyFailedCount > 0 ? verifyFailedCount : verifyActiveCount;
    final verifyBadgeColor = verifyFailedCount > 0 ? c.destructive : c.brand;
    final conflictCount = widget.changes?.conflicts.length ?? 0;
    final changesBadgeCount = conflictCount > 0 ? conflictCount : widget.summary.stats.unmergedBranches;
    final changesBadgeColor = conflictCount > 0 ? c.destructive : c.warning;

    final inMemberDetail = _tab == TeamInspectorTab.members && _resolveSelectedMember() != null;
    // 手機上在成員詳情內按系統返回或右滑手勢時，先回到成員清單，不直接關掉整個檢查器頁；
    // 納入共用返回堆疊，使詳情內打開小框時返回先收小框而不連帶退回成員清單。
    return RouteBackScope(
      active: inMemberDetail,
      allPlatforms: true,
      onPop: () {
        if (_selectedMember != null) {
          setState(() => _selectedMember = null);
        }
      },
      child: Container(
        width: widget.embedded ? double.infinity : 324 * k,
        decoration: widget.embedded
            ? null
            : BoxDecoration(
                color: c.bg,
                border: Border(
                  left: BorderSide(color: c.border, width: k),
                ),
              ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              constraints: BoxConstraints(minHeight: 40 * k),
              padding: EdgeInsets.symmetric(horizontal: 10 * k),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Row(
                spacing: 4 * k,
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 6 * k,
                        children: [
                          tabButton(
                            TeamInspectorTab.tasks,
                            '任务',
                            count: taskBadgeCount,
                            badgeColor: taskBadgeCritical ? c.destructive : c.warning,
                          ),
                          tabButton(
                            TeamInspectorTab.members,
                            '成员',
                            count: memberBadgeCount,
                            badgeColor: memberBadgeCritical ? c.destructive : c.warning,
                          ),
                          if (widget.canVerify)
                            tabButton(
                              TeamInspectorTab.verify,
                              '验证',
                              count: verifyBadgeCount,
                              badgeColor: verifyBadgeColor,
                            ),
                          tabButton(
                            TeamInspectorTab.changes,
                            '分支改动',
                            count: changesBadgeCount,
                            badgeColor: changesBadgeColor,
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (_tab == TeamInspectorTab.changes || _tab == TeamInspectorTab.verify)
                    TeamTap(
                      label: _tab == TeamInspectorTab.verify ? '重新读取验证' : '重新读取分支改动',
                      onTap: _tab == TeamInspectorTab.verify
                          ? (widget.controller.loadingVerify ? null : () => unawaited(widget.controller.loadVerify()))
                          : (widget.loadingChanges ? null : widget.onLoadChanges),
                      radius: TapSizes.radiusSm * k,
                      minSize: touch ? 36 : null,
                      child: Padding(
                        padding: EdgeInsets.all(4 * k),
                        child: TapIconView(TapIcon.refreshCw, size: 14 * k, color: c.mutedFg),
                      ),
                    ),
                  if (!widget.embedded)
                    TeamTap(
                      label: '关闭',
                      onTap: widget.onClose,
                      radius: TapSizes.radiusSm * k,
                      minSize: touch ? 36 : null,
                      child: Padding(
                        padding: EdgeInsets.all(4 * k),
                        child: TapIconView(TapIcon.x, size: 15 * k, color: c.mutedFg),
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: switch (_tab) {
                TeamInspectorTab.tasks => _buildTasks(context, c, k),
                TeamInspectorTab.members => _buildMembers(context, c, k),
                TeamInspectorTab.verify => TeamVerifyPanel(
                  controller: widget.controller,
                  summary: widget.summary,
                  focusJobId: widget.focusVerifyJob,
                  onPrefillLeader: widget.onPrefillLeader,
                ),
                TeamInspectorTab.changes => _buildChanges(context, c, k),
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 檢查器任務清單的一列：整列可點跳至動態卡片；執行中顯示即時步驟；狀態允許時放「停止」「重试」「转派」「不再处理」；有看守異常時嵌入異常說明與動作框。
  Widget _taskRow(TeamTask task, TapColors c, double k, {required bool touch, TeamBatch? endedBatch}) {
    final busy = widget.taskActions[task.id];
    final acting = busy != null;
    final cancelled = task.status == 'cancelled';
    final nowMs = clock.now().millisecondsSinceEpoch;
    final att = widget.canWatchdog && !cancelled && task.status != 'done' ? task.attention : null;
    final hasWatchdogResend = att != null && att.executableActions.contains('resend');
    final assignee = task.assigneeSessionId == null ? null : widget.summary.memberBySession(task.assigneeSessionId!);
    final liveStep = () {
      if (task.status != 'running' && task.status != 'waiting_approval') return null;
      if (assignee == null) return null;
      if (assignee.taskId != null && assignee.taskId!.isNotEmpty && assignee.taskId != task.id) return null;
      final prog = visibleMemberProgress(assignee);
      if (prog != null && prog.summary.isNotEmpty) return prog.summary;
      final act = assignee.activity?.text.trim();
      if (act != null && act.isNotEmpty) return act.split('\n').first;
      return null;
    }();
    final buttons = <Widget>[
      if (task.status == 'running' || task.status == 'waiting_approval')
        TapButton(
          label: '停止',
          icon: TapIcon.square,
          small: true,
          quietDanger: true,
          busy: busy == 'stop',
          onPressed: acting ? null : () => widget.onStopTask(task.id),
        )
      else if (!hasWatchdogResend && (task.status == 'blocked' || cancelled))
        TapButton(
          label: '重试',
          small: true,
          busy: busy == 'retry',
          onPressed: acting ? null : () => widget.onRetryTask(task.id),
        ),
      if (widget.onReassignTask != null && task.status != 'done')
        Builder(
          builder: (anchor) => TapButton(
            label: '转派',
            small: true,
            busy: busy == 'reassign',
            onPressed: acting ? null : () => widget.onReassignTask!(anchor, task.id),
          ),
        ),
      if (att == null && widget.canCancel && taskCancellable(task.status))
        TapButton(
          label: '不再处理',
          small: true,
          busy: busy == 'cancel',
          onPressed: acting ? null : () => widget.onCancelTask(task.id),
        ),
    ];
    final card = Container(
      margin: EdgeInsets.only(bottom: 8 * k),
      padding: EdgeInsets.all(9 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(
          color: att != null ? mix(att.isCritical ? c.destructive : c.warning, 0.35, c.border) : c.border,
          width: k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4 * k,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              Text(
                task.code,
                style: TapText.mono(10.5, weight: FontWeight.w600, color: cancelled ? c.mutedFg : c.brand),
              ),
              Expanded(
                // 電腦側欄較窄，標題截斷時滑鼠懸停以主題樣式提示全文；Text 的讀屏內容已是全文，排除 Tooltip 語意以免重複朗讀，觸屏不掛 Tooltip 以免長按彈出。
                child: () {
                  final titleText = Text(
                    task.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(12.0, weight: FontWeight.w600, color: cancelled ? c.mutedFg : c.fg),
                  );
                  if (touch) return titleText;
                  return Tooltip(
                    message: task.title,
                    excludeFromSemantics: true,
                    waitDuration: const Duration(milliseconds: 600),
                    textStyle: TapText.sans(12.0, height: 18.0, color: c.fg),
                    decoration: BoxDecoration(
                      color: c.bg,
                      border: Border.all(color: c.border, width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                    ),
                    child: titleText,
                  );
                }(),
              ),
              if (task.batchId case final bid? when bid.isNotEmpty)
                Container(
                  padding: EdgeInsets.symmetric(horizontal: 4.5 * k, vertical: 0.5 * k),
                  decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
                  child: Text(
                    bid,
                    style: TapText.mono(9.8, height: 13.5, weight: FontWeight.w500, color: c.mutedFg),
                  ),
                ),
              if (att != null)
                Text(
                  attentionTitle(att, now: nowMs),
                  style: TapText.sans(10.8, weight: FontWeight.w600, color: att.isCritical ? c.destructive : c.warning),
                )
              else if (widget.onOpenTask != null)
                TapIconView(TapIcon.chevronRight, size: 12 * k, color: c.mutedFg),
            ],
          ),
          Text(
            [
              assignee?.displayName ?? '未分派',
              teamTaskRowStatus(task),
              if (task.reworkOf case final source? when source.isNotEmpty) '$source 的返工',
              ?batchNote(endedBatch),
            ].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TapText.sans(11.0, color: c.mutedFg),
          ),
          if (liveStep != null)
            Container(
              padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 3.5 * k),
              decoration: BoxDecoration(
                color: c.surface,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                spacing: 5 * k,
                children: [
                  Container(
                    width: 5.5 * k,
                    height: 5.5 * k,
                    decoration: BoxDecoration(
                      color: task.status == 'waiting_approval' ? c.warning : c.success,
                      shape: BoxShape.circle,
                    ),
                  ),
                  Expanded(
                    child: Text(
                      liveStep,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(10.8, height: 15.0, color: c.fg2),
                    ),
                  ),
                ],
              ),
            ),
          if (taskShowsLatestProgress(task))
            Text.rich(
              key: ValueKey('task-latest-progress:${task.id}'),
              TextSpan(
                children: [
                  TextSpan(
                    text: '${taskLatestProgressLabel(task.latestProgress!)}：',
                    style: TapText.sans(10.8, height: 15.5, color: c.mutedFg),
                  ),
                  TextSpan(
                    text: singleLineTaskSummary(task.latestProgress!.text),
                    style: TapText.sans(11.2, height: 15.5, color: c.fg2),
                  ),
                ],
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          if (task.handoff case final handoff?)
            Row(
              key: ValueKey('task-handoff:${task.id}'),
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 5 * k,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: 2 * k),
                  child: TapIconView(TapIcon.fileText, size: 11.5 * k, color: c.mutedFg),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: handoff.hasContent ? '${taskHandoffLabel(handoff)}：' : taskHandoffLabel(handoff),
                          style: TapText.sans(10.8, height: 15.5, color: c.mutedFg),
                        ),
                        if (handoff.hasContent)
                          TextSpan(
                            text: handoff.firstLine,
                            style: TapText.sans(11.0, height: 15.5, color: c.fg2),
                          ),
                      ],
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          if (att != null)
            TeamWatchdogBox(
              key: ValueKey('watchdog-box:${att.id}'),
              attention: att,
              noticeRounds: task.noticeRounds,
              deliveredAt: task.deliveredAt,
              taskAction: busy,
              loadingLastReply: widget.controller.loadingLastReplies.contains(att.id),
              errorText: widget.controller.watchdogErrors[att.id],
              nextRequestId: widget.controller.nextWatchdogRequestId,
              onViewLastReply: widget.onWatchdogLastReply,
              onResend: widget.onWatchdogResend,
              onRemind: widget.onWatchdogRemind,
              onReassign: widget.onWatchdogReassign,
              onViewApproval: widget.onWatchdogApproval,
              onCancelTask: widget.canCancel && taskCancellable(task.status) ? widget.onCancelTask : null,
            ),
          if (buttons.isNotEmpty) Wrap(spacing: 8 * k, runSpacing: 6 * k, children: buttons),
        ],
      ),
    );
    if (widget.onOpenTask == null) return card;
    return NoSelectTap(behavior: HitTestBehavior.opaque, onTap: () => widget.onOpenTask!(task.id), child: card);
  }

  /// 分組用的任務：精簡詳情時只有未結束的（已結束的只有數量），舊的執行內核是全部。
  TeamTaskGroups _taskGroups() => groupTeamTasks(
    widget.controller.pagedHistory ? widget.controller.openTasks : widget.tasks,
    widget.controller.batchesFor(widget.summary),
    watchdog: widget.canWatchdog,
    counts: widget.controller.taskCounts,
  );

  void _taskPagesChanged() {
    if (mounted) setState(() {});
  }

  TeamTaskPages _newTaskPages(Map<String, String> query, Object stamp) => TeamTaskPages(
    ({before, limit}) => widget.controller.loadEndedTasks(query, before: before, limit: limit),
    stamp: stamp,
  )..addListener(_taskPagesChanged);

  void _dropTaskPages() {
    _searchTimer?.cancel();
    for (final pages in [..._taskPages.values, ?_searchPages?.pages]) {
      pages.dispose();
    }
    _taskPages.clear();
    _searchPages = null;
  }

  /// 展開中的那一組：第一次用時建立（尾端那一列出現時才讀），[stamp] 變了就重讀已讀過的範圍。
  TeamTaskPages _taskPagesOf(String key, Map<String, String> query, Object stamp) =>
      _freshTaskPages(_taskPages[key] ??= _newTaskPages(query, stamp), stamp);

  TeamTaskPages _freshTaskPages(TeamTaskPages pages, Object stamp) {
    if (pages.stamp != stamp) {
      pages.stamp = stamp;
      WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(pages.refresh()));
    }
    return pages;
  }

  /// 已結束任務的數量；變了就是有任務剛結束或重新打開。
  Object get _endedStamp {
    final counts = widget.controller.taskCounts;
    return (counts?.done, counts?.cancelled);
  }

  /// 搜尋的字變了：未結束的立刻在手上比對，已結束的停頓片刻再查，不必每打一個字查一次。
  void _taskQueryChanged() {
    setState(() {});
    if (!widget.controller.pagedHistory) return;
    _searchTimer?.cancel();
    final text = _taskQuery.text.trim();
    if (text == _searchPages?.text) return;
    _searchPages?.pages.dispose();
    _searchPages = null;
    if (text.isEmpty) return;
    _searchTimer = Timer(const Duration(milliseconds: 250), () {
      if (mounted) setState(() => _searchPages = (text: text, pages: _newTaskPages({'q': text}, _endedStamp)));
    });
  }

  void _clearTaskQuery() {
    _taskQuery.clear();
    _taskQueryChanged();
  }

  /// 分頁清單的尾端：出現在畫面上就讀下一頁，讀取失敗時寫原因並可重試。
  Widget _taskPagesTail(TeamTaskPages? pages, TapColors c, double k) {
    final error = pages?.error;
    if (pages != null && error == null && !pages.loading) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(pages.loadMore());
      });
    }
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 6 * k),
      child: Row(
        spacing: 8 * k,
        children: [
          Expanded(
            child: Text(
              error ?? '正在加载…',
              style: TapText.sans(11.4, height: 16.0, color: error == null ? c.mutedFg : c.destructive),
            ),
          ),
          if (error != null) TapButton(label: '重试', small: true, onPressed: () => unawaited(pages!.retry())),
        ],
      ),
    );
  }

  /// 「任务」分頁：頂端搜尋，下面依狀態分組（logic/team_task_groups.dart）：需要处理、进行中、本批已完成（收起）、已取消（收起）、
  /// 历史任务（收起，由新到舊，捲到底才讀下一頁）。平常一打開只看到要處理與進行中的那些。
  Widget _buildTasks(BuildContext context, TapColors c, double k) {
    final progress = teamTaskProgress(widget.summary.stats);
    final paged = widget.controller.pagedHistory;
    final openTasks = widget.controller.openTasks;
    final batchById = {for (final b in widget.controller.batchesFor(widget.summary)) b.id: b};
    // 精簡詳情時這裡只比對未結束的，已結束的由後端查（_searchPages）。
    final results = searchTeamTasks(
      paged ? openTasks : widget.tasks,
      _taskQuery.text,
      memberNameOf: (sid) => widget.summary.memberBySession(sid)?.displayName,
      batchTitleOf: (bid) => batchById[bid]?.title,
    );
    // 搜尋時只列搜尋結果，不必分組。
    final groups = results != null ? const TeamTaskGroups.empty() : _taskGroups();
    final touch = UiScale.touchOf(context);
    Widget title(String text) => Padding(
      padding: EdgeInsets.only(top: 6 * k, bottom: 6 * k),
      child: Text(
        text,
        style: TapText.sans(11.2, weight: FontWeight.w600, color: c.mutedFg),
      ),
    );
    Widget batchLink(String text, VoidCallback onTap) => TouchHitPad(
      enabled: touch,
      minWidth: 36,
      minHeight: 36,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          label: text,
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 2 * k),
              child: Text(
                text,
                style: TapText.sans(10.8, height: 15.0, weight: FontWeight.w500, color: c.brand),
              ),
            ),
          ),
        ),
      ),
    );
    // 收起的一組：整列可點，左邊箭頭；手機上至少 36 高好點。
    Widget fold(String key, String label, {List<Widget> trailing = const []}) {
      final shown = _openTaskGroups.contains(key);
      return Padding(
        padding: EdgeInsets.only(bottom: 6 * k),
        child: Row(
          spacing: 4 * k,
          children: [
            Expanded(
              child: TeamTap(
                // 讀屏念畫面上的那一行（例如「历史任务 (2)」），展開與否由 selected 表示。
                label: label,
                selected: shown,
                radius: TapSizes.radiusSm * k,
                minSize: touch ? 36 : null,
                onTap: () => setState(() => shown ? _openTaskGroups.remove(key) : _openTaskGroups.add(key)),
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 4 * k),
                  child: Row(
                    spacing: 4 * k,
                    children: [
                      TapIconView(shown ? TapIcon.chevronDown : TapIcon.chevronRight, size: 13, color: c.mutedFg),
                      Expanded(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(11.2, weight: FontWeight.w600, color: c.mutedFg),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            ...trailing,
          ],
        ),
      );
    }

    // 一列一個函式：歷史任務可能有上千項，捲到才建立。
    final rows = <Widget Function()>[];
    void add(Widget row) => rows.add(() => row);
    void addTasks(Iterable<TeamTask> tasks) => rows.addAll([
      for (final task in tasks)
        () => _taskRow(
          task,
          c,
          k,
          touch: touch,
          // 已結束的批次寫出標題與合入的提交；開著的批次在「本批」那一行。
          endedBatch: switch (task.ended ? batchById[task.batchId] : null) {
            final batch? when !batch.open => batch,
            _ => null,
          },
        ),
    ]);
    final openIds = {for (final task in openTasks) task.id};
    void addPages(TeamTaskPages pages) {
      // 剛重新打開的任務已列在上面，重讀之前先不重複列。
      addTasks(pages.tasks.where((task) => !openIds.contains(task.id)));
      if (pages.hasMore || pages.error != null) rows.add(() => _taskPagesTail(pages, c, k));
    }

    add(
      Text(
        '当前任务 (${progress.done}/${progress.total})',
        style: TapText.sans(11.2, weight: FontWeight.w600, color: c.mutedFg),
      ),
    );
    add(SizedBox(height: 8 * k));
    add(_taskSearchField(c, k, touch));
    add(SizedBox(height: 8 * k));
    if (results != null) {
      final search = paged ? _searchPages : null;
      final pages = search == null ? null : _freshTaskPages(search.pages, _endedStamp);
      // 還沒查到已結束的有幾項時不寫數量，免得先寫 0 再變。
      final count = !paged ? results.length : (pages?.total == null ? null : results.length + pages!.total!);
      add(title(count == null ? '搜索结果' : '搜索结果 ($count)'));
      if (count == 0) {
        add(Text('没有匹配的任务', style: TapText.sans(12.0, color: c.mutedFg)));
      } else {
        addTasks(results);
        if (pages != null) {
          addPages(pages);
        } else if (paged) {
          rows.add(() => _taskPagesTail(null, c, k));
        }
      }
    } else if (groups.isEmpty) {
      add(
        Padding(
          padding: EdgeInsets.only(bottom: 14 * k),
          child: Text('暂无已拆解任务', style: TapText.sans(12.0, color: c.mutedFg)),
        ),
      );
    } else {
      if (groups.attention.isNotEmpty) {
        add(title('需要处理 (${groups.attention.length})'));
        addTasks(groups.attention);
      }
      if (groups.active.isNotEmpty) {
        add(title('进行中 (${groups.active.length})'));
        addTasks(groups.active);
      }
      for (final group in groups.current) {
        final batchActions = <Widget>[
          if (widget.canVerify) batchLink('验证 ›', () => _switchTab(TeamInspectorTab.verify)),
          batchLink('分支 ›', () => _switchTab(TeamInspectorTab.changes)),
        ];
        // 開著、但還沒有已完成任務的批次：只寫一行「本批 B8 已完成 0/5」，沒有可展開的內容，右側附验证／分支快跳。
        if (group.done == 0) {
          add(
            Padding(
              padding: EdgeInsets.only(left: 17 * k, top: 4 * k, bottom: 10 * k),
              child: Row(
                spacing: 4 * k,
                children: [
                  Expanded(
                    child: Text(
                      currentBatchTitle(group),
                      key: ValueKey('team-task-current-empty:${group.batch.id}'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.2, weight: FontWeight.w600, color: c.mutedFg),
                    ),
                  ),
                  ...batchActions,
                ],
              ),
            ),
          );
          continue;
        }
        add(fold(group.key, currentBatchTitle(group), trailing: batchActions));
        if (!_openTaskGroups.contains(group.key)) continue;
        if (paged) {
          addPages(_taskPagesOf(group.key, {'status': 'done', 'batch': group.batch.id}, group.done));
        } else {
          addTasks(group.tasks);
        }
      }
      if (groups.cancelledCount > 0) {
        add(fold('cancelled', '已取消 (${groups.cancelledCount})'));
        if (_openTaskGroups.contains('cancelled')) {
          if (paged) {
            addPages(_taskPagesOf('cancelled', const {'status': 'cancelled'}, groups.cancelledCount));
          } else {
            addTasks(groups.cancelled);
          }
        }
      }
      if (groups.historyCount > 0) {
        add(fold('history', '历史任务 (${groups.historyCount})'));
        if (_openTaskGroups.contains('history')) {
          if (paged) {
            addPages(
              _taskPagesOf(
                'history',
                const {'status': 'done', 'openBatches': 'exclude'},
                (groups.historyCount, [for (final group in groups.current) group.batch.id].join(' ')),
              ),
            );
          } else {
            addTasks(groups.history);
          }
        }
      }
    }
    return ListView.builder(
      padding: EdgeInsets.all(12 * k),
      itemCount: rows.length,
      itemBuilder: (_, index) => rows[index](),
    );
  }

  /// 任務的搜尋框（左邊放大鏡，有字時右邊清除鈕；Esc 清除）：輸入時跨所有分組比對編號與標題。
  Widget _taskSearchField(TapColors c, double k, bool touch) {
    final hasText = _taskQuery.text.isNotEmpty;
    final focused = _taskSearchFocus.hasFocus;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _clearTaskQuery},
      child: Container(
        constraints: BoxConstraints(minHeight: touch ? 38 : 32 * k),
        padding: EdgeInsets.symmetric(horizontal: 10 * k),
        decoration: BoxDecoration(
          color: c.panelBg,
          border: Border.all(color: focused ? c.brand : c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          boxShadow: focused
              ? [BoxShadow(color: mix(c.brand, 0.12, const Color(0x00000000)), spreadRadius: 3 * k)]
              : null,
        ),
        child: Row(
          spacing: 6 * k,
          children: [
            TapIconView(TapIcon.search, size: 14 * k, color: focused ? c.brand : c.mutedFg),
            Expanded(
              child: Focus(
                onFocusChange: (_) => setState(() {}),
                child: CupertinoTextField(
                  cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                  controller: _taskQuery,
                  focusNode: _taskSearchFocus,
                  decoration: null,
                  padding: EdgeInsets.symmetric(vertical: 6 * k),
                  style: TapText.sans(12.0, color: c.fg),
                  placeholder: '搜索编号、标题、成员或批次',
                  placeholderStyle: TapText.sans(12.0, color: c.mutedFg),
                  cursorColor: c.brand,
                  textInputAction: TextInputAction.search,
                  autocorrect: false,
                  enableSuggestions: platformEnableSuggestions(),
                  onChanged: (_) => _taskQueryChanged(),
                ),
              ),
            ),
            if (hasText)
              TeamTap(
                label: '清除搜索',
                radius: TapSizes.radiusSm * k,
                minSize: touch ? 32 : null,
                onTap: _clearTaskQuery,
                child: Padding(
                  padding: EdgeInsets.all(2 * k),
                  child: TapIconView(TapIcon.x, size: 13 * k, color: c.mutedFg),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 「成员」分頁：群成員清單與點進後的就地設定詳情（點擊成員列在同一個右側欄切換到詳情頁，
  /// 維護角色說明、查看狀態／模型並操作「进入会话」「查看过程」「唤醒」「移出成员」）。
  Widget _buildMembers(BuildContext context, TapColors c, double k) {
    final summary = widget.summary;
    final pendingReviews = widget.canReview ? widget.controller.pendingReviewSessionIds : const <String>{};
    final taskById = <String, TeamTask>{for (final t in widget.tasks) t.id: t};
    final selected = _resolveSelectedMember();
    if (selected != null) {
      final selectedTaskId = selected.attention?.taskId ?? selected.taskId;
      final canLoadSelectedReviews = selected.isAnyLeadershipSeat ? _canLeaderReview : widget.canReview;
      final pendingSelectedReview = selected.isAnyLeadershipSeat
          ? (_canLeaderReview && selected.pendingReview)
          : pendingReviews.contains(selected.sessionId);
      final selectedSeatKey = teamMemberSeatKey(selected, summary: summary);
      return TeamMemberDetail(
        key: ValueKey('member-detail-$selectedSeatKey'),
        member: selected,
        quota: widget.quota,
        waking: widget.wakingMembers.contains(selected.sessionId),
        fieldAddons: widget.fieldAddonsFor?.call(selected.sessionId),
        reviewFieldAddons: fieldAddonsFor(api: widget.controller.space.api, agent: ''),
        canReview: widget.canReview,
        canLeaderReview: _canLeaderReview,
        canReviewInterview: _canReviewInterview,
        pendingReview: pendingSelectedReview,
        requestingReview: widget.controller.reviewRequests.contains(selected.sessionId),
        requestingLeaderReview: widget.controller.leaderReviewRequests.any(
          (key) => key.startsWith('${selected.sessionId}->'),
        ),
        requestingInterview: widget.controller.interviewRequests.contains(selected.sessionId),
        teamArchived: summary.status == 'archived',
        onRequestReview: widget.canReview && !selected.isAnyLeadershipSeat && widget.onRequestReviews != null
            ? () => widget.onRequestReviews!(member: selected)
            : null,
        onRequestLeaderReview: _canLeaderReview && !selected.isAnyLeadershipSeat
            ? (target) => _requestLeaderReview(selected, target)
            : null,
        onStartInterview: _canReviewInterview
            ? (reviewIds, question) => _startReviewInterview(selected, reviewIds, question)
            : null,
        onLoadReviews: canLoadSelectedReviews ? widget.controller.loadMemberReviews : null,
        onLoadReviewHistory: canLoadSelectedReviews ? widget.controller.loadMemberReviewHistory : null,
        onMemberSessionChanged: _handleMemberSessionChanged,
        canVacation: widget.canVacation,
        canWatchdog: widget.canWatchdog,
        currentTask: selectedTaskId == null ? null : taskById[selectedTaskId],
        taskDeliveredAt: selectedTaskId == null ? null : taskById[selectedTaskId]?.deliveredAt,
        savingVacation: widget.controller.savingVacations.contains(selected.sessionId),
        onSetVacation: widget.canVacation && !selected.isLeadershipSeat && widget.onSetVacation != null
            ? (until) => widget.onSetVacation!(selected, until: until)
            : null,
        onEndVacation: widget.canVacation && !selected.isLeadershipSeat && widget.onEndVacation != null
            ? () => widget.onEndVacation!(selected)
            : null,
        teamSummary: summary,
        leaderTermDetail: widget.controller.leaderTermDetail,
        lastLeaderTermId: widget.controller.lastLeaderTermId,
        canLeaderLeave: widget.canLeaderLeave,
        onOpenLeaderLeave: widget.onOpenLeaderLeave,
        onOpenLeaderReturn: widget.onOpenLeaderReturn,
        onOpenLeaderHandoffDetail: widget.onOpenLeaderHandoffDetail,
        onUpdateLeaderLeaveUntil: widget.onUpdateLeaderLeaveUntil,
        onBack: () => setState(() => _selectedMember = null),
        onOpenSession: widget.onOpenSession,
        onOpenProcess: widget.onOpenProcess,
        onWakeMember: widget.onWakeMember,
        onRemoveMember: widget.onRemoveMember,
        onSaveRolePrompt: (text) => widget.controller.updateRolePrompt(selected.sessionId, text),
        onLoadRolePrompt: () => widget.controller.loadRolePrompt(selected.sessionId),
        onRename: !widget.canRename || summary.status == 'archived'
            ? null
            : (name) => widget.controller.renameMember(selected.sessionId, name),
      );
    }
    final hasReviewTargets = summary.regularMembers.isNotEmpty;
    final requestingAll = widget.controller.reviewRequests.contains('__all__');
    // 電腦寬螢幕右側欄打開時，左方主畫面頂部橫條已呈現一次全員休假提示；此處僅於手機獨立推入檢查頁且具備能力旗標時顯示。
    final allOff = widget.canLeaderLeave && summary.allRegularMembersOnVacation && UiScale.mobileOf(context);
    final roster = summary.activeMembers;
    final split = splitTeamMembersByVacation(roster, summary, canLeaderLeave: widget.canLeaderLeave);
    final vacationOpen = _vacationGroupOpen.contains(summary.id);
    final vacationAlerts = vacationGroupAlerts(split.onVacation);
    Widget buildMemberCard(TeamMember member) => Builder(
      key: ValueKey('inspector-member:${summary.id}:${member.sessionId}'),
      builder: (context) {
        final onVacation = member.isOnVacation;
        final seatBadge = widget.canLeaderLeave ? leaderSeatBadgeText(member, summary) : null;
        final primaryActiveLeave =
            widget.canLeaderLeave && member.isPrimaryLeader && summary.leaderVacation?.isActive == true;
        final hasUrgentState = member.isWaitingApproval || member.isBlocked || member.isQuotaExhausted;
        final primaryLeaveLine = primaryActiveLeave && !hasUrgentState
            ? leaderSeatStatusLine(
                member,
                summary,
                nowLocal: debugVacationNowLocal(),
                utcOffset: debugVacationUtcOffset,
              )
            : null;
        // 狀態列永遠保留成員即時狀態（如「等你批准」「额度已用完」「统筹中」），只在原統籌生效休假且無緊急狀態時顯示代理說明；
        // 席位狀態另外以徽章呈現，避免交接期間覆蓋待批准狀態或重複顯示「休假中」。
        final showSeatBadge = seatBadge != null && primaryLeaveLine == null;
        final badgeIsWarning =
            primaryActiveLeave ||
            (member.isPrimaryLeader && summary.leaderVacation != null) ||
            summary.leaderVacation?.isTransitioning == true;
        final stateColor = member.isBlocked
            ? c.destructive
            : member.isWaitingApproval || member.isQuotaExhausted
            ? c.warning
            : onVacation || primaryActiveLeave
            ? c.warning
            : member.isRunning
            ? c.success
            : member.isSleeping
            ? c.brand
            : c.mutedFg;
        final scoreBadgeText = member.isAnyLeadershipSeat
            ? (_canLeaderReview && member.averageScore != null
                  ? '${formatReviewAverage(member.averageScore!)} 分'
                  : null)
            : (widget.canReview && member.latestReview != null ? formatReviewScore(member.latestReview!.score) : null);
        final waitingReviewText = member.isAnyLeadershipSeat
            ? (_canLeaderReview && member.pendingReview ? '等待成员评价' : null)
            : (widget.canReview && pendingReviews.contains(member.sessionId) ? '等待统筹评价' : null);
        final stateLine = primaryLeaveLine != null
            ? '${agentLabel(member.agent)} · $primaryLeaveLine'
            : onVacation
            ? '${agentLabel(member.agent)} · ${vacationStatusText(member.vacation!, nowLocal: debugVacationNowLocal(), utcOffset: debugVacationUtcOffset)}'
            : '${agentLabel(member.agent)} · ${memberStateText(context, member)}';
        final displayTitle = leaderSeatDisplayTitle(member, summary, canLeaderLeave: widget.canLeaderLeave);
        final touch = UiScale.touchOf(context);
        void openDetail() => setState(
          () => _selectedMember = (sessionId: member.sessionId, seatKey: teamMemberSeatKey(member, summary: summary)),
        );
        final infoRow = Row(
          spacing: 8 * k,
          children: [
            Opacity(
              opacity: member.needsWake || onVacation || primaryActiveLeave ? 0.55 : 1.0,
              child: TeamMemberAvatar(member: member, team: summary, size: 22 * k, surface: c.panelBg),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2 * k,
                children: [
                  Row(
                    spacing: 6 * k,
                    children: [
                      Flexible(
                        child: Text(
                          displayTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(
                            12.2,
                            weight: FontWeight.w600,
                            color: onVacation || primaryActiveLeave ? c.mutedFg : c.fg,
                          ),
                        ),
                      ),
                      if (showSeatBadge)
                        Container(
                          padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 0.5 * k),
                          decoration: BoxDecoration(
                            color: (badgeIsWarning ? c.warning : c.brand).withValues(alpha: 0.14),
                            border: Border.all(
                              color: (badgeIsWarning ? c.warning : c.brand).withValues(alpha: 0.35),
                              width: k,
                            ),
                            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                          ),
                          child: Text(
                            seatBadge,
                            style: TapText.sans(
                              10.0,
                              height: 13.5,
                              weight: FontWeight.w500,
                              color: badgeIsWarning ? c.warning : c.brand,
                            ),
                          ),
                        ),
                      TeamMemberStatusInline(member: member, quota: widget.quota),
                    ],
                  ),
                  Row(
                    spacing: 6 * k,
                    children: [
                      Expanded(
                        child: Text(
                          stateLine,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(11.0, color: stateColor),
                        ),
                      ),
                      if (scoreBadgeText != null)
                        Container(
                          padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 1 * k),
                          decoration: BoxDecoration(
                            color: c.bg,
                            border: Border.all(color: c.border, width: k),
                            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                          ),
                          child: Text(
                            scoreBadgeText,
                            style: TapText.mono(10.2, height: 14.0, weight: FontWeight.w500, color: c.fg2),
                          ),
                        ),
                    ],
                  ),
                  // 模型與思考強度（「Opus 5.5 · High」，強度照既有的顯示）：照名稱旁的圖示同一份讀數，沒有資料時不顯示。
                  if (teamMemberModelLine(resolveMemberMetrics(member, quota: widget.quota)) case final line?)
                    Text(
                      line,
                      key: ValueKey('member-model-line:${member.sessionId}'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(10.8, height: 15.5, color: c.mutedFg),
                    ),
                  if (waitingReviewText != null)
                    Text(
                      waitingReviewText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(10.6, height: 15.0, weight: FontWeight.w500, color: c.warning),
                    ),
                  if (widget.canWatchdog && !onVacation && member.attention != null)
                    Text(
                      attentionSummaryText(
                        member.attention!,
                        now: clock.now().millisecondsSinceEpoch,
                        deliveredAt:
                            taskById[member.attention!.taskId]?.deliveredAt ??
                            (member.taskId == null ? null : taskById[member.taskId]?.deliveredAt),
                      ),
                      style: TapText.sans(
                        10.8,
                        height: 15.5,
                        weight: FontWeight.w600,
                        color: member.attention!.isCritical ? c.destructive : c.warning,
                      ),
                    ),
                  if (visibleMemberProgress(member) != null)
                    Padding(
                      padding: EdgeInsets.only(top: 3 * k),
                      child: TeamMemberProgressInline(member: member),
                    ),
                  // 角色說明第一行預覽（淡色、一行省略）；點右側設定鈕進詳情即可就地編輯。
                  if (member.hasRolePrompt)
                    Padding(
                      padding: EdgeInsets.only(top: 3 * k),
                      child: Text(
                        member.rolePromptLine ?? '未设置角色说明',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.0, height: 16.0, color: c.mutedFg),
                      ),
                    ),
                ],
              ),
            ),
          ],
        );
        // 成員卡內嵌快捷操作列（@、过程／唤醒、⋯），保留點擊詳情與聚焦規則。
        final standby = member.isStandby || member.sessionId.startsWith('pending:');
        final waking = widget.wakingMembers.contains(member.sessionId);
        final canMention = widget.onMentionMember != null && !member.isLeadershipSeat;
        final canProcess = !standby && !member.isLeadershipSeat && widget.onOpenProcess != null;
        final canWake = member.needsWake && !member.isLeadershipSeat;
        Widget memberQuickChip(String label, String semanticsLabel, VoidCallback? onTap, {TapIcon? icon}) =>
            TouchHitPad(
              enabled: touch,
              minWidth: 36,
              minHeight: 36,
              child: FocusTap(
                onTap: onTap,
                radius: TapSizes.radiusSm * k,
                unit: k,
                child: Semantics(
                  container: true,
                  button: true,
                  label: semanticsLabel,
                  excludeSemantics: true,
                  child: NoSelectTap(
                    behavior: HitTestBehavior.opaque,
                    onTap: onTap,
                    child: Container(
                      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2.5 * k),
                      decoration: BoxDecoration(
                        color: c.surface,
                        border: Border.all(color: c.border, width: k),
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 3 * k,
                        children: [
                          if (icon != null) TapIconView(icon, size: 11.5 * k, color: onTap == null ? c.mutedFg : c.fg2),
                          if (label.isNotEmpty)
                            Text(
                              label,
                              style: TapText.sans(
                                10.6,
                                height: 14.5,
                                weight: FontWeight.w500,
                                color: onTap == null ? c.mutedFg : c.fg2,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
        void openMemberMoreMenu(BuildContext anchor) {
          final rect = overlayRect(anchor);
          showContextMenu(
            anchor,
            x: rect.left,
            y: rect.bottom + 4,
            flipY: rect.top - 4,
            dropdown: true,
            items: [
              MenuEntry(id: 'detail', label: '角色说明与设置', run: openDetail),
              if (!standby)
                MenuEntry(id: 'session', label: '进入完整会话', run: () => widget.onOpenSession(member.sessionId)),
              if (canProcess) MenuEntry(id: 'process', label: '查看过程', run: () => widget.onOpenProcess!(member)),
              if (canWake)
                MenuEntry(
                  id: 'wake',
                  label: member.isStandby ? '启动成员' : '唤醒会话',
                  run: () => widget.onWakeMember(member),
                ),
              if (widget.canVacation && !member.isLeadershipSeat && member.isOnVacation && widget.onEndVacation != null)
                MenuEntry(id: 'end-vac', label: '手动销假', run: () => unawaited(widget.onEndVacation!(member))),
            ],
          );
        }

        final quickActions = (canMention || canProcess || canWake)
            ? Padding(
                padding: EdgeInsets.fromLTRB(9 * k, 0, 9 * k, 8 * k),
                child: Wrap(
                  spacing: 6 * k,
                  runSpacing: 4 * k,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (canMention)
                      memberQuickChip('@', '@${member.displayName} 发消息', () => widget.onMentionMember!(member)),
                    if (canProcess)
                      memberQuickChip('过程', '查看「${member.displayName}」的过程', () => widget.onOpenProcess!(member))
                    else if (canWake)
                      memberQuickChip(
                        waking ? '唤醒中…' : '唤醒',
                        '唤醒「${member.displayName}」',
                        waking ? null : () => widget.onWakeMember(member),
                      ),
                    Builder(
                      builder: (anchor) => memberQuickChip(
                        '',
                        '「${member.displayName}」更多操作',
                        () => openMemberMoreMenu(anchor),
                        icon: TapIcon.ellipsis,
                      ),
                    ),
                  ],
                ),
              )
            : null;
        // 統籌模式提供 onFocusMember 時：主區點擊統一聚焦或前往該成員視圖，右側設定鈕統一進入成員詳情編輯；
        // 舊獨立頁或未傳 onFocusMember 時退回整列點開設定詳情。
        if (widget.onFocusMember case final focus?) {
          return Container(
            margin: EdgeInsets.only(bottom: 7 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: TeamTap(
                        label: '聚焦「${member.displayName}」的视图',
                        excludeSemantics: false,
                        radius: innerRadius(TapSizes.radiusMd * k, k),
                        onTap: () => focus(member),
                        child: Padding(padding: EdgeInsets.fromLTRB(9 * k, 9 * k, 4 * k, 7 * k), child: infoRow),
                      ),
                    ),
                    Padding(
                      padding: EdgeInsets.only(right: 5 * k),
                      child: TeamTap(
                        key: ValueKey('inspector-member-detail:${summary.id}:${member.sessionId}'),
                        label: '查看「${member.displayName}」的设置',
                        radius: TapSizes.radiusSm * k,
                        minSize: touch ? 36 : 28 * k,
                        onTap: openDetail,
                        child: Padding(
                          padding: EdgeInsets.all(4 * k),
                          child: TapIconView(TapIcon.settings, size: 14 * k, color: c.mutedFg),
                        ),
                      ),
                    ),
                  ],
                ),
                ?quickActions,
              ],
            ),
          );
        }
        return TeamTap(
          label: '查看「${member.displayName}」的设置',
          excludeSemantics: false,
          radius: TapSizes.radiusMd * k,
          onTap: openDetail,
          child: Container(
            margin: EdgeInsets.only(bottom: 7 * k),
            padding: EdgeInsets.all(9 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            ),
            child: Row(
              spacing: 8 * k,
              children: [
                Expanded(child: infoRow),
                TapIconView(TapIcon.settings, size: 14 * k, color: c.mutedFg),
              ],
            ),
          ),
        );
      },
    );
    final alertColor = vacationAlerts.destructive ? c.destructive : c.warning;
    return ListView(
      padding: EdgeInsets.all(12 * k),
      children: [
        Row(
          spacing: 8 * k,
          children: [
            Text(
              '群成员 (${roster.length})',
              style: TapText.sans(11.2, weight: FontWeight.w600, color: c.mutedFg),
            ),
            const Spacer(),
            if (widget.canReview && summary.status != 'archived' && hasReviewTargets && widget.onRequestReviews != null)
              TapButton(
                label: '请求评价',
                small: true,
                busy: requestingAll,
                onPressed: requestingAll ? null : () => unawaited(widget.onRequestReviews!()),
              ),
            TapTextButton(label: '+ 添加', onPressed: widget.onAddMember),
          ],
        ),
        if (allOff) ...[
          SizedBox(height: 8 * k),
          Container(
            padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
            decoration: BoxDecoration(
              color: c.warning.withValues(alpha: 0.10),
              border: Border.all(color: c.warning.withValues(alpha: 0.30), width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Text(
              teamAllMembersOnVacationText,
              style: TapText.sans(11.2, height: 16.0, weight: FontWeight.w500, color: c.warning),
            ),
          ),
        ],
        SizedBox(height: 8 * k),
        for (final member in split.onDuty) buildMemberCard(member),
        if (split.onVacation.isNotEmpty) ...[
          if (split.onDuty.isNotEmpty) SizedBox(height: 4 * k),
          Padding(
            padding: EdgeInsets.only(bottom: 7 * k),
            child: TeamTap(
              key: ValueKey('inspector-vacation-group:${summary.id}'),
              label: vacationGroupSemanticsLabel(
                split.onVacation.length,
                open: vacationOpen,
                alertCount: vacationAlerts.total,
              ),
              radius: TapSizes.radiusSm * k,
              onTap: () => setState(() {
                if (!_vacationGroupOpen.remove(summary.id)) _vacationGroupOpen.add(summary.id);
              }),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 6 * k),
                child: Row(
                  spacing: 6 * k,
                  children: [
                    TapIconView(
                      vacationOpen ? TapIcon.chevronDown : TapIcon.chevronRight,
                      size: 13 * k,
                      color: c.mutedFg,
                    ),
                    Expanded(
                      child: Text(
                        '已休假（${split.onVacation.length}）',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w600, color: c.mutedFg),
                      ),
                    ),
                    if (!vacationOpen && vacationAlerts.total > 0) ...[
                      Container(
                        width: 6 * k,
                        height: 6 * k,
                        decoration: BoxDecoration(color: alertColor, shape: BoxShape.circle),
                      ),
                      Text(
                        '${vacationAlerts.total}',
                        style: TapText.mono(10.5, height: 14.0, weight: FontWeight.w600, color: alertColor),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          if (vacationOpen)
            for (final member in split.onVacation) buildMemberCard(member),
        ],
        if (_canLeaderReview && summary.archivedDeputyMembers.isNotEmpty) ...[
          SizedBox(height: 4 * k),
          Builder(
            builder: (context) {
              final archived = summary.archivedDeputyMembers;
              final archivedOpen = _archivedDeputyGroupOpen.contains(summary.id);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: EdgeInsets.only(bottom: 7 * k),
                    child: TeamTap(
                      key: ValueKey('inspector-archived-deputy-group:${summary.id}'),
                      label: '已卸任临时统筹（${archived.length}），${archivedOpen ? '收起' : '展开'}',
                      selected: archivedOpen,
                      radius: TapSizes.radiusSm * k,
                      onTap: () => setState(() {
                        if (!_archivedDeputyGroupOpen.remove(summary.id)) {
                          _archivedDeputyGroupOpen.add(summary.id);
                        }
                      }),
                      child: Padding(
                        padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 6 * k),
                        child: Row(
                          spacing: 6 * k,
                          children: [
                            TapIconView(
                              archivedOpen ? TapIcon.chevronDown : TapIcon.chevronRight,
                              size: 13 * k,
                              color: c.mutedFg,
                            ),
                            Expanded(
                              child: Text(
                                '已卸任临时统筹（${archived.length}）',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w600, color: c.mutedFg),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (archivedOpen)
                    for (final member in archived) buildMemberCard(member),
                ],
              );
            },
          ),
        ],
      ],
    );
  }

  void _openBranchFileDiff(
    BuildContext context, {
    required String file,
    required String sessionId,
    required String memberName,
    List<TeamConflictMember> conflictMembers = const [],
  }) {
    unawaited(
      showSheet<void>(
        context,
        title: '$file · $memberName',
        wide: true,
        height: 680,
        builder: (sheetCtx) => _TeamBranchDiffSheet(
          space: widget.controller.space,
          file: file,
          initialSessionId: sessionId,
          initialMemberName: memberName,
          conflictMembers: conflictMembers,
          onOpenFile: (sid) {
            Navigator.of(sheetCtx).maybePop();
            if (widget.onOpenFile case final openFile?) {
              openFile(file, sessionId: sid);
            } else {
              unawaited(showFilePreviewSheet(context, space: widget.controller.space, session: sid, path: file));
            }
          },
        ),
      ),
    );
  }

  Future<void> _openBranchVerifyMenu(BuildContext anchor, TeamBranchChange branch) async {
    if (widget.controller.verify == null && !widget.controller.loadingVerify) {
      await widget.controller.loadVerify();
    }
    if (!anchor.mounted) return;
    final defs = widget.controller.verify?.definitions ?? const <TeamVerifyDefinition>[];
    if (defs.isEmpty) {
      _switchTab(TeamInspectorTab.verify);
      return;
    }
    final rect = overlayRect(anchor);
    showContextMenu(
      anchor,
      x: rect.left,
      y: rect.bottom + 4,
      flipY: rect.top - 4,
      dropdown: true,
      items: [
        for (final def in defs)
          MenuEntry(
            id: def.name,
            label: def.name,
            hint: widget.controller.verifyRequests.contains(def.name) ? '提交中…' : '在 ${branch.displayName} 分支运行',
            run: () async {
              try {
                final res = await widget.controller.requestVerify(def.name, sessionId: branch.sessionId);
                if (!mounted || res == null) return;
                final text = res['text'] as String?;
                showToast(context, (text != null && text.isNotEmpty) ? text : '已提交「${def.name}」验证');
              } catch (failure) {
                if (mounted) showToast(context, teamFailure(failure, '提交验证'));
              }
            },
          ),
        MenuEntry(id: '__open_verify__', label: '打开验证队列 ›', run: () => _switchTab(TeamInspectorTab.verify)),
      ],
    );
  }

  Widget _buildChanges(BuildContext context, TapColors c, double k) {
    final report = widget.changes;
    final touch = UiScale.touchOf(context);
    if (widget.loadingChanges && report == null) {
      return Center(
        child: Text('正在读取分支改动与冲突…', style: TapText.sans(12.0, color: c.mutedFg)),
      );
    }
    // 讀不到（後端回錯、連不上）：寫出原因與「重试」，不寫成沒有分支（以前兩種都寫「没有启用的 worktree 隔离分支」）。
    if (widget.changesError case final failure? when report == null) {
      return Center(
        child: Padding(
          padding: EdgeInsets.all(18 * k),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 10 * k,
            children: [
              Text(
                '未能读取分支改动：$failure',
                textAlign: TextAlign.center,
                style: TapText.sans(12.0, color: c.destructive),
              ),
              TapButton(
                label: '重试',
                small: true,
                busy: widget.loadingChanges,
                onPressed: widget.loadingChanges ? null : widget.onLoadChanges,
              ),
            ],
          ),
        ),
      );
    }
    if (report == null || report.branches.isEmpty) {
      return Center(
        child: Padding(
          padding: EdgeInsets.all(18 * k),
          child: Text(
            '当前团队没有成员使用独立的 worktree 分支。',
            textAlign: TextAlign.center,
            style: TapText.sans(12.0, color: c.mutedFg),
          ),
        ),
      );
    }
    final unmerged = report.unmergedBranches;
    final hasConflicts = report.conflicts.isNotEmpty;

    Widget fileLink(
      String file, {
      required String sessionId,
      required String memberName,
      String? suffix,
      List<TeamConflictMember> conflictMembers = const [],
      bool conflict = false,
    }) => TouchHitPad(
      enabled: touch,
      minWidth: 36,
      minHeight: 36,
      child: FocusTap(
        onTap: () => _openBranchFileDiff(
          context,
          file: file,
          sessionId: sessionId,
          memberName: memberName,
          conflictMembers: conflictMembers,
        ),
        radius: TapSizes.radiusXs * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          label: '查看 $file 的改动',
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: () => _openBranchFileDiff(
              context,
              file: file,
              sessionId: sessionId,
              memberName: memberName,
              conflictMembers: conflictMembers,
            ),
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: 2.5 * k),
              child: Row(
                spacing: 5 * k,
                children: [
                  TapIconView(TapIcon.fileDiff, size: 12 * k, color: conflict ? c.warning : c.brand),
                  Expanded(
                    child: Text(
                      suffix == null ? file : '$file$suffix',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.mono(10.6, height: 15.0, color: conflict ? c.fg : c.fg2),
                    ),
                  ),
                  TapIconView(TapIcon.chevronRight, size: 11 * k, color: c.mutedFg),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: EdgeInsets.all(12 * k),
            children: [
              // 重新讀取失敗時（手上還有上一次讀到的）：上面一行寫原因。
              if (widget.changesError case final failure?)
                Padding(
                  padding: EdgeInsets.only(bottom: 8 * k),
                  child: Text('未能更新分支改动：$failure', style: TapText.sans(11.4, color: c.destructive)),
                ),
              // 跨分支檔案重疊預檢橫幅
              Container(
                margin: EdgeInsets.only(bottom: 10 * k),
                padding: EdgeInsets.all(10 * k),
                decoration: BoxDecoration(
                  color: mix(hasConflicts ? c.warning : c.success, 0.1, c.bg),
                  border: Border.all(color: mix(hasConflicts ? c.warning : c.success, 0.35, c.border), width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 6 * k,
                  children: [
                    Row(
                      spacing: 6 * k,
                      children: [
                        TapIconView(
                          hasConflicts ? TapIcon.triangleAlert : TapIcon.check,
                          size: 14,
                          color: hasConflicts ? c.warning : c.success,
                        ),
                        Expanded(
                          child: Text(
                            hasConflicts ? '发现 ${report.conflicts.length} 个文件存在交叉修改' : '预检通过 · 无跨分支文件冲突',
                            style: TapText.sans(
                              11.8,
                              weight: FontWeight.w600,
                              color: hasConflicts ? c.warning : c.success,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (hasConflicts) ...[
                      for (final conflict in report.conflicts)
                        if (conflict.members.isNotEmpty)
                          fileLink(
                            conflict.file,
                            sessionId: conflict.members.first.sessionId,
                            memberName: conflict.members.first.displayName,
                            suffix: '（${conflict.members.map((m) => m.displayName).join('、')}）',
                            conflictMembers: conflict.members,
                            conflict: true,
                          )
                        else
                          Text('• ${conflict.file}', style: TapText.mono(10.6, height: 15.5, color: c.fg2)),
                      if (widget.onPrefillLeader case final prefill?)
                        Padding(
                          padding: EdgeInsets.only(top: 2 * k),
                          child: TapButton(
                            label: '发给统筹协调',
                            small: true,
                            onPressed: () {
                              final lines = [
                                for (final conflict in report.conflicts)
                                  '- ${conflict.file}（${conflict.members.map((m) => '${m.displayName}:${m.branch}').join('、')}）',
                              ].join('\n');
                              prefill('以下分支存在交叉修改，请协调合并顺序并避免冲突：\n$lines');
                            },
                          ),
                        ),
                    ],
                  ],
                ),
              ),
              Text(
                '成员分支 (${report.branches.length})',
                style: TapText.sans(11.2, weight: FontWeight.w600, color: c.mutedFg),
              ),
              SizedBox(height: 8 * k),
              for (final b in report.branches)
                Container(
                  margin: EdgeInsets.only(bottom: 8 * k),
                  padding: EdgeInsets.all(10 * k),
                  decoration: BoxDecoration(
                    color: c.panelBg,
                    border: Border.all(color: c.border, width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 6 * k,
                    children: [
                      Row(
                        spacing: 6 * k,
                        children: [
                          TeamSeatAvatar(
                            sessionId: b.sessionId,
                            agent: b.agent,
                            team: widget.summary,
                            size: 18 * k,
                            surface: c.panelBg,
                          ),
                          Expanded(
                            child: Text(
                              b.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(12.2, weight: FontWeight.w600, color: c.fg),
                            ),
                          ),
                          if (widget.canVerify && b.hasPendingWork)
                            Builder(
                              builder: (anchor) => TapButton(
                                label: '验证 ▾',
                                small: true,
                                onPressed: () => unawaited(_openBranchVerifyMenu(anchor, b)),
                              ),
                            ),
                          if (b.hasPendingWork)
                            TapButton(
                              label: '合并',
                              small: true,
                              onPressed: widget.merging
                                  ? null
                                  : () => widget.onMergeBranches([b.sessionId], _commitDirty),
                            )
                          else if (b.merged)
                            Text(
                              '已合并',
                              style: TapText.sans(11.0, weight: FontWeight.w600, color: c.success),
                            ),
                        ],
                      ),
                      Text(
                        '${b.branch} → ${b.base}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.mono(10.5, color: c.mutedFg),
                      ),
                      Text('${b.ahead} 个提交 · ${b.files.length} 个改动文件', style: TapText.sans(11.0, color: c.fg2)),
                      // 沒提交的改動預設不合併、成員正在工作時「先提交」會跳過它：標出來。
                      if (b.dirtyCount > 0 || b.working)
                        Wrap(
                          spacing: 6 * k,
                          runSpacing: 4 * k,
                          children: [
                            if (b.dirtyCount > 0) _BranchFlag(text: '${b.dirtyCount} 项未提交的改动', color: c.warning),
                            if (b.working) _BranchFlag(text: '成员正在工作', color: c.brand),
                          ],
                        ),
                      if (b.merged && !b.hasPendingWork)
                        Text('worktree 已保留，归档团队时可清理', style: TapText.sans(10.6, color: c.mutedFg)),
                      for (final file in (_expandedBranchFiles.contains(b.sessionId) ? b.files : b.files.take(6)))
                        fileLink(file, sessionId: b.sessionId, memberName: b.displayName),
                      if (b.files.length > 6)
                        TouchHitPad(
                          enabled: touch,
                          minWidth: 36,
                          minHeight: 36,
                          child: NoSelectTap(
                            onTap: () => setState(() {
                              if (!_expandedBranchFiles.remove(b.sessionId)) _expandedBranchFiles.add(b.sessionId);
                            }),
                            child: Padding(
                              padding: EdgeInsets.symmetric(vertical: 2 * k),
                              child: Text(
                                _expandedBranchFiles.contains(b.sessionId) ? '收起文件列表' : '展开全部 ${b.files.length} 个文件',
                                style: TapText.sans(10.8, weight: FontWeight.w500, color: c.brand),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        if (unmerged.isNotEmpty)
          Container(
            padding: EdgeInsets.all(10 * k),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: c.border, width: k),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8 * k,
              children: [
                // 有沒提交的改動時才問：預設只合併已提交的，選了才替成員提交（工作中、等你處理的跳過）。
                if (unmerged.any((b) => b.dirtyCount > 0))
                  Container(
                    decoration: BoxDecoration(
                      color: c.panelBg,
                      border: Border.all(color: c.border, width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                    ),
                    child: SettingSwitch(
                      title: '合并前提交未提交的改动',
                      note: '默认只合并已提交的改动；开启后先提交成员 worktree 中的改动再合并，正在工作或等待处理的成员会跳过',
                      value: _commitDirty,
                      onChanged: widget.merging ? null : (v) => setState(() => _commitDirty = v),
                    ),
                  ),
                TapButton(
                  label: widget.merging ? '正在按序合并…' : '按顺序全部合并 (${unmerged.length})',
                  icon: TapIcon.gitMerge,
                  primary: true,
                  onPressed: widget.merging ? null : () => widget.onMergeBranches(const [], _commitDirty),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 分支卡上的小標記（沒提交的改動、成員正在工作）。
class _BranchFlag extends StatelessWidget {
  const _BranchFlag({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 1 * k),
      decoration: BoxDecoration(
        color: mix(color, 0.12, c.bg),
        border: Border.all(color: mix(color, 0.35, c.border), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Text(
        text,
        style: TapText.sans(10.6, height: 16.0, weight: FontWeight.w500, color: color),
      ),
    );
  }
}

/// 分支改動／衝突檔案的即時 Diff 彈層（支援跨衝突成員快速切換、檢視 Diff 與跳轉完整檔案預覽）。
class _TeamBranchDiffSheet extends StatefulWidget {
  const _TeamBranchDiffSheet({
    required this.space,
    required this.file,
    required this.initialSessionId,
    required this.initialMemberName,
    this.conflictMembers = const [],
    required this.onOpenFile,
  });

  final ServerSpace space;
  final String file;
  final String initialSessionId;
  final String initialMemberName;
  final List<TeamConflictMember> conflictMembers;
  final ValueChanged<String> onOpenFile;

  @override
  State<_TeamBranchDiffSheet> createState() => _TeamBranchDiffSheetState();
}

class _TeamBranchDiffSheetState extends State<_TeamBranchDiffSheet> {
  late String _sessionId = widget.initialSessionId;
  String? _diffText;
  var _truncated = false;
  var _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final sid = _sessionId;
    setState(() {
      _loading = true;
      _error = null;
      _diffText = null;
      _truncated = false;
    });
    try {
      final body = await widget.space.api.get<Map<String, dynamic>>(
        '/sessions/${Uri.encodeComponent(sid)}/git/diff?path=${Uri.encodeQueryComponent(widget.file)}&base=branch',
      );
      if (!mounted || _sessionId != sid) return;
      setState(() {
        _diffText = body['text'] as String? ?? '';
        _truncated = body['truncated'] == true;
        _loading = false;
      });
    } catch (failure) {
      if (!mounted || _sessionId != sid) return;
      setState(() {
        _error = teamFailure(failure, '读取改动');
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final parsed = _diffText == null ? null : parseUnifiedDiff(_diffText!);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(16 * k, 0, 16 * k, 8 * k),
          child: Row(
            spacing: 8 * k,
            children: [
              Expanded(
                child: widget.conflictMembers.length > 1
                    ? SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 6 * k,
                          children: [
                            for (final m in widget.conflictMembers)
                              TouchHitPad(
                                enabled: touch,
                                minWidth: 36,
                                minHeight: 36,
                                child: FocusTap(
                                  onTap: () {
                                    if (_sessionId == m.sessionId) return;
                                    setState(() => _sessionId = m.sessionId);
                                    unawaited(_load());
                                  },
                                  radius: TapSizes.radiusPill,
                                  unit: k,
                                  child: NoSelectTap(
                                    onTap: () {
                                      if (_sessionId == m.sessionId) return;
                                      setState(() => _sessionId = m.sessionId);
                                      unawaited(_load());
                                    },
                                    child: Container(
                                      padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 4 * k),
                                      decoration: BoxDecoration(
                                        color: _sessionId == m.sessionId ? c.brandSoft : c.muted,
                                        border: Border.all(
                                          color: _sessionId == m.sessionId ? mix(c.brand, 0.35, c.border) : c.border,
                                          width: k,
                                        ),
                                        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                                      ),
                                      child: Text(
                                        m.displayName,
                                        style: TapText.sans(
                                          11.2,
                                          weight: _sessionId == m.sessionId ? FontWeight.w600 : FontWeight.w500,
                                          color: _sessionId == m.sessionId ? c.brand : c.fg2,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      )
                    : Text(
                        widget.file,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.mono(11.2, color: c.mutedFg),
                      ),
              ),
              TapButton(label: '查看完整文件', small: true, onPressed: () => widget.onOpenFile(_sessionId)),
            ],
          ),
        ),
        Container(height: k, color: c.border),
        Expanded(
          child: _loading
              ? Center(
                  child: Text('正在读取分支 Diff…', style: TapText.sans(12.0, color: c.mutedFg)),
                )
              : _error != null
              ? Center(
                  child: Padding(
                    padding: EdgeInsets.all(20 * k),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 10 * k,
                      children: [
                        Text(
                          _error!,
                          textAlign: TextAlign.center,
                          style: TapText.sans(12.0, color: c.destructive),
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 8 * k,
                          children: [
                            TapButton(label: '重试', small: true, onPressed: () => unawaited(_load())),
                            TapButton(label: '查看完整文件', small: true, onPressed: () => widget.onOpenFile(_sessionId)),
                          ],
                        ),
                      ],
                    ),
                  ),
                )
              : parsed == null || parsed.binary
              ? Center(
                  child: Padding(
                    padding: EdgeInsets.all(20 * k),
                    child: Text(
                      parsed?.binary == true ? '二进制文件无法展示文本差异' : '当前分支相对基线暂无文本差异',
                      style: TapText.sans(12.0, color: c.mutedFg),
                    ),
                  ),
                )
              : parsed.hunks.isEmpty
              ? Center(
                  child: Padding(
                    padding: EdgeInsets.all(20 * k),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 10 * k,
                      children: [
                        Text('当前分支相对基线暂无差异记录', style: TapText.sans(12.0, color: c.mutedFg)),
                        TapButton(label: '查看完整文件', small: true, onPressed: () => widget.onOpenFile(_sessionId)),
                      ],
                    ),
                  ),
                )
              : SingleChildScrollView(
                  padding: EdgeInsets.all(12 * k),
                  child: DiffView(hunks: parsed.hunks, truncated: _truncated),
                ),
        ),
      ],
    );
  }
}
