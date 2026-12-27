// 團隊看守：
// - 團隊設定與新建面板的「异常提醒」期限檔位選擇器（标准／宽松）；
// - 統籌通知投遞受阻橫條（「统筹未运行，通知已暂存」等）；
// - 任務卡、檢查器與時間線共用的異常狀態與動作框（查看最后回复、重新发送含重複執行確認、提醒成员、转派、查看审批）；
// - 「查看最后回复」面板（空內容顯示「没有可显示的输出」）。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../logic/limits.dart' show Pace;
import '../../logic/team.dart';
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/markdown.dart' show MarkdownView;
import '../../ui/sheet.dart';
import '../../ui/toast.dart' show showToast;
import '../../ui/ui_scale.dart';
import 'team_bubble.dart' show TeamClippedHint;
import 'team_lead.dart' show TeamLeadScope;
import 'team_member_status.dart';
import 'team_tap.dart';

/// 團隊設定與新建團隊面板共用的「异常提醒」期限檔位選擇器（契約第六節：`standard` 與 `relaxed`）。
class TeamWatchdogProfilePicker extends StatelessWidget {
  const TeamWatchdogProfilePicker({super.key, required this.value, required this.onChanged});

  final String value;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6 * k,
      children: [
        Text('异常提醒', style: TapText.sans(12.5, height: 18.5, color: c.fg)),
        Text(teamWatchdogProfileNote, style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
        Wrap(
          spacing: 6 * k,
          runSpacing: 6 * k,
          children: [
            for (final preset in teamWatchdogProfiles)
              TeamChoice(label: preset.label, selected: value == preset.id, onTap: () => onChanged(preset.id)),
          ],
        ),
      ],
    );
  }
}

/// 判斷 App 目前是否處於背景生命週期（測試未設狀態時視為在前景）。
bool isWatchdogLifecycleBackground([AppLifecycleState? state]) =>
    switch (state ?? WidgetsBinding.instance.lifecycleState) {
      AppLifecycleState.inactive || AppLifecycleState.hidden || AppLifecycleState.paused => true,
      _ => false,
    };

/// 團隊級統籌通知阻擋橫條（如「统筹未运行，通知已暂存」；窄寬度時按鈕換至下方，避免標題在詞中間斷行）。
class TeamLeaderWatchdogBanner extends StatelessWidget {
  const TeamLeaderWatchdogBanner({
    super.key,
    required this.info,
    this.wakingLeader = false,
    this.onWakeLeader,
    this.onInspectMembers,
    this.onInspectQueue,
  });

  final LeaderWatchdogBanner info;
  final bool wakingLeader;
  final VoidCallback? onWakeLeader;
  final VoidCallback? onInspectMembers;
  final VoidCallback? onInspectQueue;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final accent = info.critical ? c.destructive : c.warning;
    Widget? actionButton;
    if (info.canWakeLeader && onWakeLeader != null) {
      actionButton = TapButton(
        label: wakingLeader ? '正在恢复…' : '恢复统筹',
        small: true,
        busy: wakingLeader,
        onPressed: wakingLeader ? null : onWakeLeader,
      );
    } else if (info.canInspectMembers && onInspectMembers != null) {
      actionButton = TapButton(label: '查看成员', small: true, onPressed: onInspectMembers);
    } else if (info.canInspectQueue && onInspectQueue != null) {
      actionButton = TapButton(label: '查看队列', small: true, onPressed: onInspectQueue);
    }

    Widget textRow() => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8 * k,
      children: [
        Padding(
          padding: EdgeInsets.only(top: 1.5 * k),
          child: TapIconView(TapIcon.circleAlert, size: 14, color: accent),
        ),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 2 * k,
            children: [
              Text(
                info.title,
                style: TapText.sans(11.8, height: 16.5, weight: FontWeight.w600, color: accent),
              ),
              if (info.detail case final detail? when detail.isNotEmpty)
                Text(detail, style: TapText.sans(11.0, height: 15.5, color: c.fg2)),
            ],
          ),
        ),
      ],
    );

    return Container(
      key: const ValueKey('leader-watchdog-banner'),
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
      decoration: BoxDecoration(
        color: mix(accent, 0.08, c.bg),
        border: Border.all(color: mix(accent, 0.32, c.border), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (actionButton == null) return textRow();
          // 在「团队现场」窄框或手機窄螢幕上，按鈕放到文字下方靠右，讓橫幅標題保持完整一行不斷詞。
          if (constraints.maxWidth < 360 * k) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * k,
              children: [
                textRow(),
                Align(alignment: Alignment.centerRight, child: actionButton),
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: 8 * k,
            children: [
              Expanded(child: textRow()),
              actionButton,
            ],
          );
        },
      ),
    );
  }
}

/// 單一任務看守異常的說明與可執行動作區塊（任務卡、檢查器任務列與時間線看守卡共用）。
class TeamWatchdogBox extends StatefulWidget {
  const TeamWatchdogBox({
    super.key,
    required this.attention,
    this.noticeRounds,
    this.deliveredAt,
    this.now,
    this.taskAction,
    this.loadingLastReply = false,
    this.errorText,
    this.nextRequestId,
    this.onViewLastReply,
    this.onResend,
    this.onRemind,
    this.onReassign,
    this.onViewApproval,
    this.onCancelTask,
    this.embedded = false,
  });

  /// 放在「团队动态」的紅底泡泡裡：底色與外框由泡泡提供，字用一般文字色（紅字放在紅色淡底上對比不足）。
  final bool embedded;
  final TeamAttention attention;
  final TeamTaskNoticeRounds? noticeRounds;
  final int? deliveredAt;
  final int? now;

  /// 目前此任務正在送出的寫入動作（`resend`、`remind`、`reassign`、`cancel` 等）。
  final String? taskAction;
  final bool loadingLastReply;
  final String? errorText;

  /// 產生重送請求的唯一 `requestId`，同一點擊跨確認沿用。
  final String Function()? nextRequestId;

  final ValueChanged<TeamAttention>? onViewLastReply;
  final Future<bool> Function(TeamAttention attention, {String? requestId})? onResend;
  final ValueChanged<TeamAttention>? onRemind;
  final void Function(BuildContext anchor, TeamAttention attention)? onReassign;
  final ValueChanged<TeamAttention>? onViewApproval;
  final ValueChanged<String>? onCancelTask;

  @override
  State<TeamWatchdogBox> createState() => _TeamWatchdogBoxState();
}

class _TeamWatchdogBoxState extends State<TeamWatchdogBox> with WidgetsBindingObserver {
  var _confirmingResend = false;
  var _confirmingCancel = false;
  String? _pendingRequestId;
  Timer? _clockTimer;
  var _tickerEnabled = true;
  var _inBackground = isWatchdogLifecycleBackground();

  bool get _needsLiveTick =>
      _tickerEnabled &&
      !_inBackground &&
      widget.now == null &&
      (widget.attention.kind == 'noProgress' || widget.attention.kind == 'notStarted');

  void _syncClockTimer() {
    if (_needsLiveTick && _clockTimer == null) {
      _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (!mounted || !_tickerEnabled || isWatchdogLifecycleBackground()) {
          _inBackground = isWatchdogLifecycleBackground();
          _syncClockTimer();
          return;
        }
        setState(() {});
      });
    } else if (!_needsLiveTick && _clockTimer != null) {
      _clockTimer?.cancel();
      _clockTimer = null;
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
    _syncClockTimer();
    if (becameVisible && _needsLiveTick && mounted) {
      setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nextBg = isWatchdogLifecycleBackground(state);
    if (nextBg == _inBackground) return;
    _inBackground = nextBg;
    _syncClockTimer();
    if (!nextBg && _needsLiveTick && mounted) {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(covariant TeamWatchdogBox old) {
    super.didUpdateWidget(old);
    if (old.attention.id != widget.attention.id || old.attention.attemptId != widget.attention.attemptId) {
      _confirmingResend = false;
      _confirmingCancel = false;
      _pendingRequestId = null;
    }
    _syncClockTimer();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clockTimer?.cancel();
    super.dispose();
  }

  void _openResendConfirm() {
    setState(() {
      _confirmingResend = true;
      _confirmingCancel = false;
      _pendingRequestId ??= widget.nextRequestId?.call();
    });
  }

  void _openCancelConfirm() {
    setState(() {
      _confirmingCancel = true;
      _confirmingResend = false;
    });
  }

  void _cancelCancelConfirm() {
    if (widget.taskAction == 'cancel') return;
    setState(() => _confirmingCancel = false);
  }

  void _confirmCancelTask() {
    final cancel = widget.onCancelTask;
    if (cancel == null || widget.taskAction != null || widget.attention.taskId.isEmpty) return;
    setState(() => _confirmingCancel = false);
    cancel(widget.attention.taskId);
  }

  void _cancelResendConfirm() {
    if (widget.taskAction == 'resend') return;
    setState(() {
      _confirmingResend = false;
      _pendingRequestId = null;
    });
  }

  Future<void> _confirmResend() async {
    final handler = widget.onResend;
    if (handler == null || widget.taskAction != null) return;
    final reqId = _pendingRequestId ?? widget.nextRequestId?.call();
    _pendingRequestId = reqId;
    final ok = await handler(widget.attention, requestId: reqId);
    if (!mounted) return;
    if (ok) {
      setState(() {
        _confirmingResend = false;
        _pendingRequestId = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final att = widget.attention;
    final accent = att.isCritical ? c.destructive : c.warning;
    final nowMs = widget.now ?? clock.now().millisecondsSinceEpoch;
    final fullSummary = attentionSummaryText(att, now: nowMs, deliveredAt: widget.deliveredAt);
    // 泡泡的標頭已寫編號，內文不重複「任务 T01：」。
    final summaryLine = widget.embedded ? fullSummary.replaceFirst(RegExp(r'任务 \S+?：'), '') : fullSummary;
    final confirmedNotWritten = att.kind == 'sendFailed' && att.evidenceLevel == 'confirmed';
    final delivery = attentionDeliveryText(att.deliveryState);
    final rounds = widget.noticeRounds;
    final metaParts = <String>[
      if (rounds != null && rounds.used > 0) '验收通知 ${rounds.used}/${rounds.limit} 轮',
      ?delivery,
    ];
    final acting = widget.taskAction != null;
    final actions = att.executableActions;
    final actionButtons = <Widget>[
      for (final action in actions)
        switch (action) {
          'viewLastReply' when widget.onViewLastReply != null => TapButton(
            label: watchdogActionLabel(action),
            small: true,
            busy: widget.loadingLastReply,
            onPressed: widget.loadingLastReply ? null : () => widget.onViewLastReply!(att),
          ),
          'resend' when widget.onResend != null => TapButton(
            label: watchdogActionLabel(action),
            small: true,
            busy: !_confirmingResend && widget.taskAction == 'resend',
            onPressed: acting || _confirmingResend ? null : _openResendConfirm,
          ),
          'remind' when widget.onRemind != null => TapButton(
            label: watchdogActionLabel(action),
            small: true,
            busy: widget.taskAction == 'remind',
            onPressed: acting ? null : () => widget.onRemind!(att),
          ),
          'reassign' when widget.onReassign != null => Builder(
            builder: (anchor) => TapButton(
              label: watchdogActionLabel(action),
              small: true,
              busy: widget.taskAction == 'reassign',
              onPressed: acting ? null : () => widget.onReassign!(anchor, att),
            ),
          ),
          'viewApproval' when widget.onViewApproval != null => TapButton(
            label: watchdogActionLabel(action),
            small: true,
            onPressed: () => widget.onViewApproval!(att),
          ),
          _ => const SizedBox.shrink(),
        },
      if (widget.onCancelTask != null && att.taskId.isNotEmpty)
        TapButton(
          label: '不再处理',
          small: true,
          quietDanger: true,
          busy: !_confirmingCancel && widget.taskAction == 'cancel',
          onPressed: acting || _confirmingCancel ? null : _openCancelConfirm,
        ),
    ].where((w) => w is! SizedBox).toList();

    // 攔截異常框內的點擊，避免在收起的任務卡上誤觸外層「查看过程」跳頁。
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: Container(
        key: ValueKey('watchdog-box-surface:${att.id}'),
        margin: widget.embedded ? EdgeInsets.zero : EdgeInsets.only(top: 3 * k),
        padding: widget.embedded ? EdgeInsets.zero : EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
        decoration: widget.embedded
            ? null
            : BoxDecoration(
                color: mix(accent, 0.08, c.bg),
                border: Border.all(color: mix(accent, 0.32, c.border), width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6 * k,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6 * k,
              children: [
                if (!widget.embedded)
                  Padding(
                    padding: EdgeInsets.only(top: 1.5 * k),
                    child: TapIconView(TapIcon.circleAlert, size: 13, color: accent),
                  ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 2 * k,
                    children: [
                      Text(
                        summaryLine,
                        style: widget.embedded
                            ? TapText.sans(12.2, height: 18.0, color: c.fg)
                            : TapText.sans(11.6, height: 16.5, weight: FontWeight.w600, color: accent),
                      ),
                      if (metaParts.isNotEmpty)
                        Text(metaParts.join(' · '), style: TapText.sans(10.8, height: 15.0, color: c.mutedFg)),
                    ],
                  ),
                ),
              ],
            ),
            if (actionButtons.isNotEmpty) Wrap(spacing: 8 * k, runSpacing: 6 * k, children: actionButtons),
            if (_confirmingResend)
              Container(
                key: ValueKey('watchdog-resend-confirm:${att.id}'),
                padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
                decoration: BoxDecoration(
                  color: c.bg,
                  border: Border.all(color: mix(c.warning, 0.4, c.border), width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6 * k,
                  children: [
                    Text(
                      confirmedNotWritten ? '确认重新发送此任务？' : '原消息可能已执行，确认重新发送？',
                      style: TapText.sans(11.8, height: 17.0, weight: FontWeight.w600, color: c.fg),
                    ),
                    Text(
                      confirmedNotWritten
                          ? '任务消息此前未能写入成员终端，确认后将按原任务内容重新派发。'
                          : '重新发送将按原任务内容新建一次派发。若成员正在处理原消息，可能导致重复修改或重复执行命令。',
                      style: TapText.sans(11.2, height: 16.5, color: c.fg2),
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      spacing: 8 * k,
                      children: [
                        TapButton(label: '取消', small: true, onPressed: acting ? null : _cancelResendConfirm),
                        TapButton(
                          label: '确认重新发送',
                          primary: true,
                          small: true,
                          busy: widget.taskAction == 'resend',
                          onPressed: acting ? null : () => unawaited(_confirmResend()),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            if (_confirmingCancel)
              Container(
                key: ValueKey('watchdog-cancel-confirm:${att.id}'),
                padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
                decoration: BoxDecoration(
                  color: c.bg,
                  border: Border.all(color: mix(c.destructive, 0.4, c.border), width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6 * k,
                  children: [
                    Text(
                      '确认不再处理此任务？',
                      style: TapText.sans(11.8, height: 17.0, weight: FontWeight.w600, color: c.fg),
                    ),
                    Text('任务将移至「已取消」分组，不再继续提醒；后续仍可在检查器中重试。', style: TapText.sans(11.2, height: 16.5, color: c.fg2)),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      spacing: 8 * k,
                      children: [
                        TapButton(label: '取消', small: true, onPressed: acting ? null : _cancelCancelConfirm),
                        TapButton(
                          label: '确认不再处理',
                          quietDanger: true,
                          small: true,
                          busy: widget.taskAction == 'cancel',
                          onPressed: acting ? null : _confirmCancelTask,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            if (widget.errorText case final err? when err.isNotEmpty)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 5 * k,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: 1.5 * k),
                    child: TapIconView(TapIcon.circleAlert, size: 12.5, color: c.destructive),
                  ),
                  Expanded(
                    child: Text(err, style: TapText.sans(11.2, height: 16.0, color: c.destructive)),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

/// 時間線上獨立渲染的 `team_watchdog` 事件卡片（已移出成員、無任務卡片或後備時間線使用）。
class TeamWatchdogEventCard extends StatelessWidget {
  const TeamWatchdogEventCard({
    super.key,
    required this.event,
    required this.summary,
    required this.quota,
    this.task,
    this.now,
    this.taskAction,
    this.loadingLastReply = false,
    this.errorText,
    this.nextRequestId,
    this.onOpenSession,
    this.onViewLastReply,
    this.onResend,
    this.onRemind,
    this.onReassign,
    this.onViewApproval,
    this.onCancelTask,
  });

  final TeamEvent event;
  final TeamSummary summary;
  final List<Pace> quota;
  final TeamTask? task;
  final int? now;
  final String? taskAction;
  final bool loadingLastReply;
  final String? errorText;
  final String Function()? nextRequestId;
  final ValueChanged<String>? onOpenSession;
  final ValueChanged<TeamAttention>? onViewLastReply;
  final Future<bool> Function(TeamAttention attention, {String? requestId})? onResend;
  final ValueChanged<TeamAttention>? onRemind;
  final void Function(BuildContext anchor, TeamAttention attention)? onReassign;
  final ValueChanged<TeamAttention>? onViewApproval;
  final ValueChanged<String>? onCancelTask;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final sid = event.sessionId ?? event.watchdogAttention?.sessionId ?? task?.assigneeSessionId;
    final member = sid == null ? null : summary.memberBySession(sid);
    final code = task?.code ?? event.taskCode;
    final title = task?.title ?? event.taskTitle;
    final att = resolveWatchdogEventAttention(event, task);

    if (att == null) {
      final raw = event.text.trim();
      final label = [
        if (member != null) member.displayName,
        if (code != null && code.isNotEmpty) code,
        raw.isNotEmpty ? raw : '异常已解除',
        if (!raw.contains('解除')) '已解除',
      ].join(' · ');
      return SelectionContainer.disabled(
        child: Center(
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 3.5 * k),
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
            child: Text(label, style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
          ),
        ),
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10 * k,
      children: [
        SelectionContainer.disabled(
          child: TeamTap(
            label: member == null ? '成员' : '进入「${member.displayName}」的会话',
            onTap: member == null || onOpenSession == null ? null : () => onOpenSession!(member.sessionId),
            radius: TapSizes.radiusMd * k,
            child: Container(
              width: 30 * k,
              height: 30 * k,
              decoration: BoxDecoration(
                color: c.bg,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              alignment: Alignment.center,
              child: AgentIcon(member?.agent ?? 'claude', size: 17),
            ),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 4 * k,
            children: [
              SelectionContainer.disabled(
                child: Wrap(
                  spacing: 6 * k,
                  runSpacing: 2 * k,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      member?.displayName ?? '已移出的成员',
                      style: TapText.sans(12.2, height: 17.0, weight: FontWeight.w600, color: c.fg),
                    ),
                    if (code != null && code.isNotEmpty)
                      Text(
                        code,
                        style: TapText.mono(10.5, height: 15.0, weight: FontWeight.w600, color: c.mutedFg),
                      ),
                    if (title != null && title.isNotEmpty)
                      Text(title, style: TapText.sans(11.6, height: 16.5, color: c.fg2)),
                    if (member != null) TeamMemberStatusInline(member: member, quota: quota),
                  ],
                ),
              ),
              if (event.text.trim().isNotEmpty)
                Text(event.text.trim(), style: TapText.sans(11.6, height: 16.5, color: c.fg2)),
              TeamWatchdogBox(
                key: ValueKey('watchdog-box:${att.id}'),
                attention: att,
                noticeRounds: (task?.attention?.id == att.id ? task?.noticeRounds : null) ?? event.watchdogNoticeRounds,
                deliveredAt: task?.deliveredAt,
                now: now,
                taskAction: taskAction,
                loadingLastReply: loadingLastReply,
                errorText: errorText,
                nextRequestId: nextRequestId,
                onViewLastReply: onViewLastReply,
                onResend: onResend,
                onRemind: onRemind,
                onReassign: onReassign,
                onViewApproval: onViewApproval,
                onCancelTask: onCancelTask,
              ),
              if (member != null && att.taskId.isEmpty)
                Builder(
                  builder: (context) {
                    final leadScope = TeamLeadScope.read(context);
                    final canEnter = !member.isStandby && !member.sessionId.startsWith('pending:');
                    if (!canEnter && (leadScope == null || member.isLeadershipSeat)) {
                      return const SizedBox.shrink();
                    }
                    return Wrap(
                      spacing: 6 * k,
                      runSpacing: 6 * k,
                      children: [
                        if (canEnter && onOpenSession != null)
                          TapButton(label: '进入成员会话', small: true, onPressed: () => onOpenSession!(member.sessionId)),
                        if (leadScope != null && !member.isLeadershipSeat)
                          TapButton(
                            label: '@ 提醒成员',
                            small: true,
                            onPressed: () => leadScope.mentionMember(member, taskCode: code),
                          ),
                      ],
                    );
                  },
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 打開「查看最后回复」面板（手機自右推入整頁，電腦置中對話框；空輸出顯示「没有可显示的输出」）。
Future<void> showWatchdogLastReplySheet(
  BuildContext context, {
  required TeamWatchdogLastReply reply,
  TeamTask? task,
  TeamMember? member,
  VoidCallback? onOpenSession,
  VoidCallback? onRemind,
}) {
  final heading = [
    if (member != null && member.displayName.isNotEmpty) member.displayName,
    if (task != null && task.code.isNotEmpty) task.code,
    if (task != null && task.title.isNotEmpty) task.title,
  ].join(' · ');
  return showSheet<void>(
    context,
    title: '最后回复',
    width: 560,
    builder: (sheetCtx) {
      final c = TapTheme.colorsOf(sheetCtx);
      final k = cssPx(sheetCtx);
      final mobile = UiScale.mobileOf(sheetCtx);
      final safeBottom = MediaQuery.viewPaddingOf(sheetCtx).bottom;
      final trimmed = reply.text.trim();
      final timeLabel = reply.at > 0 ? verifyTimeText(reply.at) : null;
      return Column(
        mainAxisSize: mobile ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (heading.isNotEmpty || timeLabel != null)
            Container(
              padding: EdgeInsets.symmetric(horizontal: 18 * k, vertical: 10 * k),
              decoration: BoxDecoration(
                color: c.surface,
                border: Border(
                  bottom: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Wrap(
                spacing: 8 * k,
                runSpacing: 4 * k,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (heading.isNotEmpty)
                    Text(
                      heading,
                      style: TapText.sans(12.0, height: 17.0, weight: FontWeight.w600, color: c.fg),
                    ),
                  if (timeLabel != null)
                    Text('记录时间 $timeLabel', style: TapText.mono(10.8, height: 15.5, color: c.mutedFg)),
                ],
              ),
            ),
          Flexible(
            fit: mobile ? FlexFit.tight : FlexFit.loose,
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(18 * k, 16 * k, 18 * k, 16 * k),
              child: trimmed.isEmpty
                  ? Container(
                      padding: EdgeInsets.symmetric(vertical: 28 * k, horizontal: 16 * k),
                      alignment: Alignment.center,
                      child: Text('没有可显示的输出', style: TapText.sans(12.5, height: 18.0, color: c.mutedFg)),
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 10 * k,
                      children: [
                        SelectionArea(child: MarkdownView(trimmed, codeBlockTools: true, shrinkWrap: true)),
                        if (reply.truncated)
                          TeamClippedHint(
                            onOpen: onOpenSession == null
                                ? null
                                : () {
                                    Navigator.of(sheetCtx).pop();
                                    onOpenSession();
                                  },
                          ),
                      ],
                    ),
            ),
          ),
          Container(
            padding: EdgeInsets.fromLTRB(18 * k, 10 * k, 18 * k, 12 * k + (mobile ? safeBottom : 0)),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: c.border, width: k),
              ),
            ),
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: 8 * k,
              runSpacing: 6 * k,
              children: [
                if (trimmed.isNotEmpty)
                  TapButton(
                    label: '复制',
                    icon: TapIcon.copy,
                    onPressed: () {
                      unawaited(Clipboard.setData(ClipboardData(text: trimmed)));
                      showToast(sheetCtx, '已复制回复');
                    },
                  ),
                if (onRemind != null)
                  TapButton(
                    label: '提醒成员',
                    onPressed: () {
                      Navigator.of(sheetCtx).pop();
                      onRemind();
                    },
                  ),
                if (onOpenSession != null)
                  TapButton(
                    label: '进入成员会话',
                    onPressed: () {
                      Navigator.of(sheetCtx).pop();
                      onOpenSession();
                    },
                  ),
                TapButton(label: '关闭', primary: true, onPressed: () => Navigator.of(sheetCtx).pop()),
              ],
            ),
          ),
        ],
      );
    },
  );
}
