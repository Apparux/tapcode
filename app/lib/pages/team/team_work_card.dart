// 統籌對話裡的成員卡片：
// 照對話裡子代理的卡片（conversation.dart 的 `_SubagentCard`）做，左邊是成員的像素角色，右邊「查看过程」。一張卡是一個任務
// 或你 @ 成員直接發的一則訊息（logic/team_session.dart 的 [TeamWorkCard]）。
// - 收著：標題（成員、任務代號與標題、狀態）、正在執行的命令（完整、照原文換行）、最新一則回覆的第一行（完整可換行、不加省略號）、
//   等你處理的提示、回覆數與時間、上下文與額度圖示。
// - 「展开回复」：在卡片裡看這張卡的全部回覆（全文 Markdown，有最大高度，電腦 320、手機 260，在框裡捲動）
//   與紀錄（完成、暫停、轉派、已處理的審批…，全文）。
// - 成員此刻的狀態、命令、上下文與額度只畫在他目前的那一張卡上（[TeamWorkCard.current]），不放到舊卡片上。
// - 沒處理的審批與暫停的任務不在卡片裡處理（放在對話最下面，跟統籌的審批一起），卡片寫一行提示；已取消的任務在卡片上有「重试」。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../logic/limits.dart' show Pace;
import '../../logic/team.dart';
import '../../logic/team_session.dart';
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/context_menu.dart';
import '../../ui/controls.dart' show TouchHitPad, mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/press_fill.dart';
import '../../ui/ui_scale.dart';
import '../../ui/no_select_tap.dart';
import 'team_bubble.dart' show TeamClippedHint, TeamBubbleReplies, TeamTaskRecoveryRow;
import 'team_member_status.dart';
import 'team_watchdog.dart';
import 'member_cli_scope.dart' show memberStateText, memberStateTint;

class TeamWorkCardView extends StatefulWidget {
  const TeamWorkCardView({
    super.key,
    required this.card,
    required this.member,
    required this.now,
    this.quota = const [],
    this.onOpenProcess,
    this.onOpenSession,
    this.onPending,
    this.onStop,
    this.onCancel,
    this.onRetry,
    this.onReassign,
    this.taskAction,
    this.today,
    this.canWatchdog = false,
    this.liveWatchdogClock = false,
    this.loadingLastReplies = const {},
    this.watchdogErrors = const {},
    this.nextWatchdogRequestId,
    this.onWatchdogLastReply,
    this.onWatchdogResend,
    this.onWatchdogRemind,
    this.onWatchdogReassign,
    this.onWatchdogApproval,
    this.onMention,
    this.compactHistory = false,
  });

  final TeamWorkCard card;

  /// 卡片的成員（已移出團隊時是 null）。
  final TeamMember? member;
  final List<Pace> quota;

  /// 現在（毫秒）；[today] 給測試固定今天。
  final int now;
  final DateTime? today;

  /// 「查看过程」與點卡片（成員還沒啟動、已移出時是 null）。
  final VoidCallback? onOpenProcess;

  /// 點成員名稱：直接進入他的完整會話。
  final VoidCallback? onOpenSession;

  /// 「在下方处理」：捲到對話最下面那一張審批或恢復列。
  final VoidCallback? onPending;

  /// 任務在跑時「⋯」裡的「停止」「不再处理」；沒給的不放。
  final ValueChanged<String>? onStop;
  final ValueChanged<String>? onCancel;

  /// 已取消的任務：「重试此任务」「转派给其他成员」。
  final ValueChanged<String>? onRetry;
  final void Function(BuildContext anchor, String taskId)? onReassign;

  /// 這個任務正在處理的動作（`retry`、`reassign`、`stop`、`cancel`、`resend`、`remind`）。
  final String? taskAction;

  /// 後端宣告 `capabilities.teamWatchdog` 時啟用看守異常展示與動作。
  final bool canWatchdog;

  /// 在真實會話頁中讓看守分鐘數跟隨時鐘每 30 秒自動更新（直接傳固定 [now] 的單元測試保持 false）。
  final bool liveWatchdogClock;
  final Set<String> loadingLastReplies;
  final Map<String, String> watchdogErrors;
  final String Function()? nextWatchdogRequestId;
  final ValueChanged<TeamAttention>? onWatchdogLastReply;
  final Future<bool> Function(TeamAttention attention, {String? requestId})? onWatchdogResend;
  final ValueChanged<TeamAttention>? onWatchdogRemind;
  final void Function(BuildContext anchor, TeamAttention attention)? onWatchdogReassign;
  final ValueChanged<TeamAttention>? onWatchdogApproval;

  /// 點擊「@ 追问」以 `@成员` 帶入輸入框追問此工作卡。
  final VoidCallback? onMention;

  /// 已完成的歷史卡片在收合狀態下採更緊湊的視覺收斂，突出上方進行中與異常工作。
  final bool compactHistory;

  @override
  State<TeamWorkCardView> createState() => _TeamWorkCardViewState();
}

class _TeamWorkCardViewState extends State<TeamWorkCardView> with WidgetsBindingObserver {
  var _open = false;
  var _hover = false;
  Timer? _watchdogTimer;
  var _tickerEnabled = true;
  var _inBackground = isWatchdogLifecycleBackground();

  List<TeamAttention> _activeAttentions() {
    if (!widget.canWatchdog) return const [];
    final task = widget.card.task;
    if (task != null && (task.status == 'done' || task.status == 'cancelled' || task.attention == null)) {
      return const [];
    }
    final openApprovals = <String>{
      for (final ev in widget.card.approvals)
        if (!ev.approvalResolved && ev.approvalId != null) ev.approvalId!,
    };
    final out = <TeamAttention>[];
    final seen = <String>{};
    void addIfValid(TeamAttention? att) {
      if (att == null) return;
      if (att.kind == 'awaitingApproval' && openApprovals.contains(att.approvalId)) return;
      final key = att.id.isNotEmpty ? att.id : '${att.kind}:${att.attemptId}';
      if (seen.add(key)) out.add(att);
    }

    if (task != null) addIfValid(task.attention);
    for (final ev in latestWatchdogOnly(widget.card.log)) {
      addIfValid(resolveWatchdogEventAttention(ev, task));
    }
    return out;
  }

  void _syncWatchdogTimer() {
    final active =
        _tickerEnabled &&
        !_inBackground &&
        widget.liveWatchdogClock &&
        _activeAttentions().any((att) => att.kind == 'noProgress' || att.kind == 'notStarted');
    if (active && _watchdogTimer == null) {
      _watchdogTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (!mounted || !_tickerEnabled || isWatchdogLifecycleBackground()) {
          _inBackground = isWatchdogLifecycleBackground();
          _syncWatchdogTimer();
          return;
        }
        setState(() {});
      });
    } else if (!active && _watchdogTimer != null) {
      _watchdogTimer?.cancel();
      _watchdogTimer = null;
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextTicker = TickerMode.valuesOf(context).enabled;
    final becameVisible = !_tickerEnabled && nextTicker;
    _tickerEnabled = nextTicker;
    _syncWatchdogTimer();
    if (becameVisible && widget.liveWatchdogClock && mounted) {
      setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nextBg = isWatchdogLifecycleBackground(state);
    if (nextBg == _inBackground) return;
    _inBackground = nextBg;
    _syncWatchdogTimer();
    if (!nextBg && _tickerEnabled && widget.liveWatchdogClock && mounted) {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(covariant TeamWorkCardView old) {
    super.didUpdateWidget(old);
    _syncWatchdogTimer();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _watchdogTimer?.cancel();
    super.dispose();
  }

  /// 狀態那一格寫什麼、什麼顏色：有看守異常時優先顯示異常標題；否則目前的卡寫成員狀態，任務卡寫任務狀態。
  (String, Color)? _state(TapColors c, TeamAttention? attention, int watchdogNow) {
    if (attention != null) {
      return (attentionTitle(attention, now: watchdogNow), attention.isCritical ? c.destructive : c.warning);
    }
    final card = widget.card;
    final member = widget.member;
    if (card.current && member != null && (member.isWorking || member.isBlocked || member.isQuotaExhausted)) {
      return (memberStateText(context, member), memberStateTint(context, c, member));
    }
    final status = card.task?.status;
    if (status == null) return null;
    return (
      taskStatusLabel(status),
      switch (status) {
        'blocked' => c.destructive,
        'waiting_approval' => c.warning,
        'running' => c.success,
        'done' => c.fg2,
        _ => c.mutedFg,
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final touch = UiScale.touchOf(context);
    final compact = widget.compactHistory && !_open;
    final card = widget.card;
    final member = widget.member;
    final name = member?.displayName ?? '已移出的成员';
    final live = card.current && member != null;
    final activity = live && member.isWorking ? member.activity : null;
    final latest = card.latestReply;
    final firstLine = latest == null ? '' : progressPreviewLine(latest.text);
    final watchdogNow = widget.liveWatchdogClock ? clock.now().millisecondsSinceEpoch : widget.now;
    final attentions = _activeAttentions();
    final attention = attentions.firstOrNull;
    final status = _state(c, attention, watchdogNow);
    final time = teamWorkTimeText(card, now: widget.now, today: widget.today);
    final files = card.replies.map((entry) => entry.conclusion ?? entry.event).map(teamFilesLabel).nonNulls.lastOrNull;
    final taskId = card.taskId;
    final taskStatus = card.task?.status;
    final running = const {'running', 'waiting_approval', 'pending'}.contains(taskStatus);
    final menu = taskId != null && running && (widget.onStop != null || widget.onCancel != null);
    final paused = taskStatus == 'blocked';
    String? lastPauseIncidentId;
    for (var i = card.log.length - 1; i >= 0; i--) {
      final ev = card.log[i];
      if (ev.kind == 'task_blocked' || ev.kind == 'recovery') {
        lastPauseIncidentId = ev.incidentId;
        break;
      }
    }
    final showPauseHint =
        paused &&
        !(widget.canWatchdog &&
            isPauseCoveredByWatchdog(
              pauseIncidentId: lastPauseIncidentId,
              taskStatus: taskStatus,
              watchdogIncidentIds: {
                for (final att in attentions)
                  if (att.id.isNotEmpty) att.id,
              },
              hasRoundLimitOnTask: attentions.any((att) => att.kind == 'roundLimit'),
            ));
    final showApprovalHint = card.waitingApproval && !attentions.any((att) => att.kind == 'awaitingApproval');
    final canOpen = widget.onOpenProcess != null;
    final hasMore = card.replies.isNotEmpty || card.log.isNotEmpty || card.approvals.any((e) => e.approvalResolved);
    final meta = TapText.sans(10.6786, height: 14.4161, color: c.mutedFg);
    final body = TapText.sans(12.0714, height: 17.5036, color: c.fg2);

    final title = Wrap(
      spacing: 6 * k,
      runSpacing: 2 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Semantics(
          button: widget.onOpenSession != null,
          label: widget.onOpenSession == null ? null : '进入「$name」的会话',
          excludeSemantics: widget.onOpenSession != null,
          child: PressFill(
            onTap: widget.onOpenSession,
            radius: TapSizes.radiusXs * k,
            excludeFromSemantics: widget.onOpenSession != null,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 2 * k),
              child: Text(
                name,
                style: TapText.sans(12.0714, height: 16.2964, weight: FontWeight.w600, color: c.fg),
              ),
            ),
          ),
        ),
        if (card.taskCode case final code? when code.isNotEmpty)
          Text(
            code,
            style: TapText.mono(10.5, height: 15.0, weight: FontWeight.w600, color: c.mutedFg),
          ),
        if (card.taskTitle case final text? when text.isNotEmpty)
          Text(text, style: TapText.sans(12.0714, height: 16.2964, color: c.fg))
        else if (card.kind == TeamWorkKind.direct)
          Text('直接消息', style: TapText.sans(11.6, height: 16.2964, color: c.mutedFg)),
        if (status != null)
          Text(
            status.$1,
            style: TapText.sans(11.0, height: 16.2964, weight: FontWeight.w600, color: status.$2),
          ),
      ],
    );

    // 「查看过程」與任務操作：電腦放在右邊一欄（照子代理的卡片）；手機放進最下面那一行，正文用滿整個寬度。
    final trailing = <Widget>[
      if (canOpen)
        Semantics(
          button: true,
          label: '查看「$name」的过程',
          excludeSemantics: true,
          child: PressFill(
            onTap: widget.onOpenProcess,
            radius: TapSizes.radiusSm * k,
            excludeFromSemantics: true,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 2 * k),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 2 * k,
                children: [
                  Text('查看过程', style: TapText.sans(11.6071, height: 15.6696, color: c.brand)),
                  TapIconView(TapIcon.chevronRight, size: 14 * k, color: c.brand),
                ],
              ),
            ),
          ),
        )
      else if (member != null && member.isStandby)
        Text('未启动', style: meta),
      if (menu) _menu(c, k, taskId),
    ];

    final rows = <Widget>[
      title,
      if (activity != null && activity.text.trim().isNotEmpty)
        _command(c, dark, k, activity.text.trimRight(), activity.truncated),
      if (taskShowsLatestProgress(card.task))
        Text.rich(
          key: ValueKey('work-card-progress:${card.task!.id}'),
          TextSpan(
            children: [
              TextSpan(
                text: '${taskLatestProgressLabel(card.task!.latestProgress!, now: widget.today)}：',
                style: meta,
              ),
              TextSpan(
                text: singleLineTaskSummary(card.task!.latestProgress!.text),
                style: compact ? body.copyWith(color: c.mutedFg) : body,
              ),
            ],
          ),
          maxLines: compact ? 1 : 2,
          overflow: TextOverflow.ellipsis,
        ),
      if (!compact && taskShowsHandoff(card.task))
        Row(
          key: ValueKey('work-card-handoff:${card.task!.id}'),
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 5 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 2 * k),
              child: TapIconView(TapIcon.fileText, size: 12 * k, color: c.mutedFg),
            ),
            Expanded(
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: card.task!.handoff!.hasContent
                          ? '${taskHandoffLabel(card.task!.handoff!, now: widget.today)}：'
                          : taskHandoffLabel(card.task!.handoff!, now: widget.today),
                      style: meta,
                    ),
                    if (card.task!.handoff!.hasContent)
                      TextSpan(
                        text: card.task!.handoff!.firstLine,
                        style: TapText.sans(11.4, height: 16.0, color: c.fg2),
                      ),
                  ],
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      if (firstLine.isNotEmpty)
        Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: '最新回复 ${verifyTimeText(latest!.createdAt, now: widget.today)}：',
                style: meta,
              ),
              TextSpan(
                text: firstLine,
                style: compact ? body.copyWith(color: c.mutedFg) : body,
              ),
            ],
          ),
          maxLines: compact ? 1 : null,
          overflow: compact ? TextOverflow.ellipsis : TextOverflow.clip,
        ),
      for (final att in attentions)
        TeamWatchdogBox(
          key: ValueKey('watchdog-box:${att.id}'),
          attention: att,
          noticeRounds: card.task?.attention?.id == att.id ? card.task?.noticeRounds : null,
          deliveredAt: card.task?.deliveredAt,
          now: widget.liveWatchdogClock ? null : widget.now,
          taskAction: widget.taskAction,
          loadingLastReply: widget.loadingLastReplies.contains(att.id),
          errorText: widget.watchdogErrors[att.id],
          nextRequestId: widget.nextWatchdogRequestId,
          onViewLastReply: widget.onWatchdogLastReply,
          onResend: widget.onWatchdogResend,
          onRemind: widget.onWatchdogRemind,
          onReassign: widget.onWatchdogReassign,
          onViewApproval: widget.onWatchdogApproval ?? (widget.onPending == null ? null : (_) => widget.onPending!()),
        ),
      if (showApprovalHint || showPauseHint)
        Semantics(
          button: widget.onPending != null,
          label: showApprovalHint ? '等你批准，在下方处理' : '任务已暂停，在下方处理',
          excludeSemantics: widget.onPending != null,
          child: PressFill(
            onTap: widget.onPending,
            radius: TapSizes.radiusSm * k,
            excludeFromSemantics: widget.onPending != null,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 2 * k, vertical: 1 * k),
              child: Text(
                showApprovalHint ? '等你批准 · 在下方处理' : '任务已暂停 · 在下方处理',
                style: TapText.sans(
                  11.6,
                  height: 16.0,
                  weight: FontWeight.w600,
                  color: showApprovalHint ? c.warning : c.destructive,
                ),
              ),
            ),
          ),
        ),
      Wrap(
        spacing: 8 * k,
        runSpacing: 2 * k,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (card.replies.isNotEmpty) Text('${card.replies.length} 条回复', style: meta),
          ?(time == null ? null : Text(time, style: meta)),
          ?(files == null ? null : Text(files, style: meta)),
          if (live) TeamMemberStatusInline(member: member, quota: widget.quota),
          if (hasMore)
            TouchHitPad(
              enabled: touch,
              minWidth: 36,
              minHeight: 36,
              child: Semantics(
                button: true,
                label: _open ? '收起回复' : '展开回复',
                excludeSemantics: true,
                child: PressFill(
                  onTap: () => setState(() => _open = !_open),
                  radius: TapSizes.radiusSm * k,
                  excludeFromSemantics: true,
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 1 * k),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 2 * k,
                      children: [
                        Text(_open ? '收起回复' : '展开回复', style: meta.copyWith(color: c.brand)),
                        TapIconView(_open ? TapIcon.chevronUp : TapIcon.chevronDown, size: 12 * k, color: c.brand),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (widget.onMention case final onMention?)
            TouchHitPad(
              enabled: touch,
              minWidth: 36,
              minHeight: 36,
              child: Semantics(
                button: true,
                label: '@$name 追问',
                excludeSemantics: true,
                child: PressFill(
                  onTap: onMention,
                  radius: TapSizes.radiusSm * k,
                  excludeFromSemantics: true,
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4 * k),
                    child: Text(
                      '@ 追问',
                      style: meta.copyWith(color: c.brand, fontWeight: tapWeight(FontWeight.w500)),
                    ),
                  ),
                ),
              ),
            ),
          if (mobile) ...trailing,
        ],
      ),
      if (_open) ..._details(c, k, mobile),
      if (taskId != null && taskStatus == 'cancelled' && widget.onRetry != null && widget.onReassign != null)
        TeamTaskRecoveryRow(
          taskId: taskId,
          taskAction: widget.taskAction,
          label: '任务已取消',
          onRetryTask: widget.onRetry!,
          onReassignTask: widget.onReassign!,
        ),
    ];

    final working = live && member.isWorking;
    final outerRadius = TapSizes.radiusMd * k;
    final Color? accentBar = attention != null
        ? (attention.isCritical ? c.destructive : c.warning)
        : card.waitingApproval
        ? c.warning
        : paused
        ? c.destructive
        : working
        ? c.brand
        : null;
    final content = Padding(
      padding: EdgeInsets.fromLTRB(
        accentBar != null ? 14 * k : 12 * k,
        (compact ? 6.5 : 9) * k,
        12 * k,
        (compact ? 6.5 : 9) * k,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: (compact ? 8 : 10) * k,
        children: [
          Container(
            width: (compact ? 24 : 28) * k,
            height: (compact ? 24 : 28) * k,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
            child: Opacity(
              opacity: member == null ? 0.5 : (compact ? 0.85 : 1),
              child: AgentIcon(member?.agent ?? 'claude', size: (compact ? 15 : 17) * k),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: (compact ? 2 : 3) * k,
              children: rows,
            ),
          ),
          if (!mobile) Column(crossAxisAlignment: CrossAxisAlignment.end, spacing: 4 * k, children: trailing),
        ],
      ),
    );
    final baseFill = compact ? mix(c.panelBg, 0.72, c.surface) : c.panelBg;
    final box = Container(
      decoration: BoxDecoration(
        color: canOpen && _hover ? c.muted : baseFill,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(outerRadius),
      ),
      child: accentBar == null
          ? content
          : ClipRRect(
              borderRadius: BorderRadius.circular(innerRadius(outerRadius, k)),
              child: Stack(
                fit: StackFit.passthrough,
                children: [
                  content,
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    width: 3 * k,
                    child: IgnorePointer(
                      child: DecoratedBox(decoration: BoxDecoration(color: accentBar)),
                    ),
                  ),
                ],
              ),
            ),
    );
    final cardTap = _open ? null : widget.onOpenProcess;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 4 * k),
      child: Semantics(
        container: true,
        label: '成员「$name」${card.taskCode == null ? '' : ' ${card.taskCode}'}',
        child: FocusTap(
          onTap: cardTap,
          radius: TapSizes.radiusMd * k,
          unit: k,
          child: MouseRegion(
            cursor: canOpen ? SystemMouseCursors.click : MouseCursor.defer,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            // 收著時點卡片也打開過程（照子代理的卡片）；展開後裡面的回覆要能選字，只留「查看过程」。
            child: NoSelectTap(onTap: cardTap, child: box),
          ),
        ),
      ),
    );
  }

  /// 正在執行的命令：等寬、照原文換行、完整；很長時在這一段裡捲動（最高 160），後端只存了前面一段時文末提示進入會話。
  Widget _command(TapColors c, bool dark, double k, String text, bool truncated) => Container(
    padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
    decoration: BoxDecoration(
      color: dark ? c.bg : c.surface,
      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 3 * k,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 2 * k),
              child: TapIconView(TapIcon.squareTerminal, size: 12 * k, color: c.mutedFg),
            ),
            Expanded(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: 160 * k),
                child: SingleChildScrollView(
                  child: Text(text, style: TapText.mono(11.0, height: 16.0, color: c.fg2)),
                ),
              ),
            ),
          ],
        ),
        if (truncated) TeamClippedHint(onOpen: widget.onOpenSession),
      ],
    ),
  );

  /// 展開：這張卡的全部回覆（全文，有最大高度），接著紀錄與已處理的審批（全文）。
  List<Widget> _details(TapColors c, double k, bool mobile) {
    final card = widget.card;
    final lines = [
      ...card.log,
      for (final event in card.approvals)
        if (event.approvalResolved) event,
    ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return [
      if (card.replies.isNotEmpty)
        Container(
          padding: EdgeInsets.only(top: 6 * k),
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: c.border, width: k),
            ),
          ),
          child: TeamBubbleReplies(
            entries: card.replies,
            maxHeight: (mobile ? 260 : 320) * k,
            onOpenSession: widget.onOpenSession,
          ),
        ),
      for (final event in lines)
        Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: '${verifyTimeText(event.createdAt, now: widget.today)}  ',
                style: TapText.mono(10.5, height: 16.0, color: c.mutedFg),
              ),
              TextSpan(
                text: teamWorkLogText(event),
                style: TapText.sans(11.6, height: 16.0, color: c.fg2),
              ),
            ],
          ),
        ),
    ];
  }

  Widget _menu(TapColors c, double k, String taskId) => Builder(
    builder: (anchor) => Semantics(
      button: true,
      label: '任务操作',
      excludeSemantics: true,
      child: PressFill(
        radius: TapSizes.radiusSm * k,
        excludeFromSemantics: true,
        onTap: () {
          final rect = overlayRect(anchor);
          showContextMenu(
            anchor,
            x: rect.left,
            y: rect.bottom + 4 * k,
            flipY: rect.top - 4 * k,
            items: [
              if (widget.onStop case final stop?) MenuEntry(id: 'stop', label: '停止', run: () async => stop(taskId)),
              if (widget.onCancel case final cancel?)
                MenuEntry(id: 'cancel', label: '不再处理', run: () async => cancel(taskId)),
            ],
          );
        },
        child: Padding(
          padding: EdgeInsets.all(2 * k),
          child: TapIconView(TapIcon.ellipsis, size: 14 * k, color: c.mutedFg),
        ),
      ),
    ),
  );
}

/// 卡片紀錄裡的一行（全文）：審批寫決定與工具，其他照事件的字。
String teamWorkLogText(TeamEvent event) {
  if (event.kind == 'approval') {
    final decision = switch (event.approvalDecision) {
      'allow' => '已允许',
      'allowSession' || 'allow_session' => '已在本会话允许同类操作',
      'deny' => '已拒绝',
      'answer' => '已回答',
      'terminal' => '已改为在终端中处理',
      'uncertain' => '结果未确认，待在终端确认',
      _ => '已处理',
    };
    final what = [?event.approvalTool, ?event.approvalSummary].join(' ');
    final note = event.approvalDecisionMessage;
    return [decision, if (what.isNotEmpty) what, if (note != null && note.isNotEmpty) '说明：$note'].join(' · ');
  }
  if (event.isWatchdog) {
    final raw = event.text.trim();
    if (event.watchdogResolved) {
      if (raw.isEmpty) return '异常已解除';
      return raw.contains('解除') ? raw : '$raw · 已解除';
    }
    if (raw.isNotEmpty) return raw;
    if (event.watchdogAttention case final att?) return attentionSummaryText(att);
    return '需要关注';
  }
  if (event.isTaskProgress) {
    final text = event.text.trim();
    return text.isNotEmpty ? '进度：$text' : '已汇报进度';
  }
  final text = event.text.trim();
  if (text.isNotEmpty) return text;
  return switch (event.kind) {
    'task_done' => '任务已完成',
    'task_blocked' => '任务已暂停',
    'task_cancelled' => '任务已取消',
    'recovery' => '任务等待恢复',
    _ => event.kind,
  };
}
