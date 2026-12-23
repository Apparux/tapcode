// 團隊時間線上一則事件的小卡：舊的後端一則一則排的時間線、統籌會話頁裡找不到成員的
// 卡片（已移出的成員要你處理的審批、恢復）共用。系統提示、你的訊息、成員的結論與分派、審批卡與恢復列。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../logic/limits.dart' show Pace;
import '../../logic/settings_nav.dart' show agentLabel;
import '../../logic/team.dart';
import '../../theme/theme.dart';
import '../../theme/css_value.dart' show cssColorOf;
import '../../ui/agent_icon.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/markdown.dart' show MarkdownView;
import '../../ui/theme_part.dart' show PartSurface, PartText, ThemePart;
import '../../ui/ui_scale.dart';
import '../session/addon_field.dart' show FieldAddons;
import 'team_approval_card.dart';
import 'team_bubble.dart';
import 'team_member_progress.dart';
import 'team_member_status.dart';
import 'team_tap.dart';

class TeamEventCard extends StatelessWidget {
  const TeamEventCard({
    super.key,
    required this.event,
    required this.summary,
    required this.quota,
    required this.task,
    required this.showTaskActions,
    required this.approving,
    required this.taskAction,
    required this.agent,
    required this.fieldAddons,
    this.screenAnswerable = true,
    required this.onOpenSession,
    required this.onDecideApproval,
    required this.onRetryTask,
    required this.onStopTask,
    required this.onReassignTask,
    this.onCancelTask,
  });

  final TeamEvent event;
  final TeamSummary summary;
  final List<Pace> quota;

  /// 這張卡片的任務（照 `event.taskId` 找；沒有任務、或任務已不在時是 null）：卡頭的狀態、「停止」與恢復列照它。
  final TeamTask? task;

  /// 這是這個任務最後一張卡片：「停止」與恢復列只放在這一張，舊的卡片不重複出現。
  final bool showTaskActions;

  /// 審批卡正在送出的是哪一顆（見 TeamController.decidingApprovals）。
  final String? approving;

  /// 這個任務正在處理的動作（`retry`、`reassign`、`stop`、`cancel`）：那一顆轉圈，同一個任務的其他按鈕先按不下。
  final String? taskAction;

  /// 成員的 CLI（審批卡用）。
  final String agent;
  final FieldAddons? fieldAddons;
  final ValueChanged<String> onOpenSession;
  final TeamApprovalDecide? onDecideApproval;

  /// 能不能直接作答終端畫面審批（見 [TeamApprovalCard.screenAnswerable]）。
  final bool screenAnswerable;
  final ValueChanged<String> onRetryTask;
  final ValueChanged<String> onStopTask;

  /// 轉派：在按鈕（第一個參數，選單照它的位置浮出）旁列出可以接手的成員。
  final void Function(BuildContext anchor, String taskId) onReassignTask;

  /// 不再處理這個任務；後端沒有這個接口時是 null，恢復列不放「不再处理」。
  final ValueChanged<String>? onCancelTask;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);

    if (event.kind == 'system') {
      return SelectionContainer.disabled(
        child: Center(
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 3 * k),
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
            child: Text(event.text, style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
          ),
        ),
      );
    }

    if (event.kind == 'user_msg') {
      return LayoutBuilder(
        builder: (context, box) {
          final maxWidth = UiScale.mobileOf(context) ? box.maxWidth * 0.88 : math.min(box.maxWidth * 0.86, 620 * k);
          return Align(
            alignment: Alignment.centerRight,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxWidth),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                spacing: 4 * k,
                children: [
                  if (event.text.isNotEmpty)
                    ThemePart(
                      part: 'bubble-user',
                      effects: false,
                      builder: (context, part) {
                        final shadows = TapTheme.of(context).shadows;
                        final lg = TapSizes.radiusLg;
                        final bubbleRadius = lg == TapLengths.official.radiusLg ? 14.0 : math.max(0.0, lg);
                        final radius = part.isEmpty
                            ? BorderRadius.only(
                                topLeft: Radius.circular(bubbleRadius),
                                topRight: Radius.circular(bubbleRadius),
                                bottomLeft: Radius.circular(bubbleRadius),
                                bottomRight: Radius.circular(math.min(4.0, bubbleRadius)),
                              )
                            : BorderRadius.circular(lg);
                        final fg = part.textColor(inherited: c.bubbleFg) ?? c.bubbleFg;
                        final selection = part.custom['--selection-bg'];
                        return DefaultSelectionStyle.merge(
                          selectionColor: selection == null ? null : cssColorOf(selection, dark: part.dark),
                          child: Container(
                            padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 9 * k),
                            decoration: part.isEmpty
                                ? insetBox(
                                    BoxDecoration(
                                      color: c.bubble,
                                      borderRadius: radius,
                                      boxShadow: shadows.bubbleShadow.orNull,
                                    ),
                                    shadows.bubbleInset,
                                  )
                                : PartSurface(
                                    part,
                                    color: c.bubble,
                                    radius: radius,
                                    shadows: shadows.bubbleShadow.orNull,
                                    inset: shadows.bubbleInset,
                                    current: fg,
                                  ).decoration(context),
                            child: DefaultTextStyle.merge(
                              style: PartText.style(part, TapText.sans(13.0, height: 19.5, color: fg)),
                              child: MarkdownView(event.text, color: fg, codeBlockTools: true, shrinkWrap: true),
                            ),
                          ),
                        );
                      },
                    ),
                  if (event.targetName case final target? when target.isNotEmpty)
                    SelectionContainer.disabled(
                      child: Text('发给 $target', style: TapText.sans(10.6, height: 14.0, color: c.brand)),
                    ),
                ],
              ),
            ),
          );
        },
      );
    }

    final member = event.sessionId == null ? null : summary.memberBySession(event.sessionId!);
    // 恢復列、「停止」照這張卡片的任務此刻的狀態，不照成員現在的狀態（成員做下一個任務時，舊任務的卡片不出現按鈕）。
    final taskStatus = task?.status;
    final isBlocked = showTaskActions && taskStatus == 'blocked';
    final isRunning = showTaskActions && taskStatus == 'running';
    final isWaitingApproval = showTaskActions && taskStatus == 'waiting_approval';
    final canStop = showTaskActions && (taskStatus == 'running' || taskStatus == 'waiting_approval');
    final isPendingApproval = event.kind == 'approval' && !event.approvalResolved;
    final Color? accentBar = isPendingApproval || isWaitingApproval
        ? c.warning
        : isBlocked
        ? c.destructive
        : isRunning
        ? c.brand
        : null;
    final assignments = event.payload['assignments'] as List?;
    final promptText = event.taskPrompt?.trim();
    final showPrompt = promptText != null && promptText.isNotEmpty && promptText != event.text.trim();
    final acting = taskAction != null;
    final mobile = UiScale.mobileOf(context);
    final hasProgress = member != null && visibleMemberProgress(member) != null;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10 * k,
      children: [
        SelectionContainer.disabled(
          child: TeamTap(
            label: member == null ? '成员' : '进入「${member.displayName}」的会话',
            onTap: member == null ? null : () => onOpenSession(member.sessionId),
            radius: TapSizes.radiusMd * k,
            child: Container(
              width: 30 * k,
              height: 30 * k,
              decoration: BoxDecoration(
                color: c.panelBg,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              alignment: Alignment.center,
              child: AgentIcon(member?.agent ?? 'claude', size: 17 * k),
            ),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 4 * k,
            children: [
              SelectionContainer.disabled(
                child: Wrap(
                  spacing: 6 * k,
                  runSpacing: 4 * k,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      member?.displayName ?? '成员',
                      style: TapText.sans(12.2, height: 17.0, weight: FontWeight.w600, color: c.fg),
                    ),
                    if (member?.isLeadershipSeat == true)
                      Container(
                        padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1 * k),
                        decoration: BoxDecoration(
                          color: c.brandSoft,
                          borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                        ),
                        child: Text(
                          member!.isDeputyLeader ? '临时统筹' : '统筹',
                          style: TapText.sans(10.2, height: 14.5, weight: FontWeight.w600, color: c.brand),
                        ),
                      ),
                    if (member != null) TeamMemberStatusInline(member: member, quota: quota),
                    if (member != null)
                      Text(agentLabel(member.agent), style: TapText.mono(10.5, height: 15.0, color: c.mutedFg)),
                    if (!mobile && hasProgress) TeamMemberProgressInline(member: member, maxWidth: 320 * k),
                    if (event.kind == 'approval' && event.taskCode != null) ...[
                      Container(
                        padding: EdgeInsets.symmetric(horizontal: 5.5 * k, vertical: 1 * k),
                        decoration: BoxDecoration(
                          color: c.muted,
                          borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                        ),
                        child: Text(
                          event.taskCode!,
                          style: TapText.mono(10.0, weight: FontWeight.w600, color: c.fg2),
                        ),
                      ),
                      if (event.taskTitle != null && event.taskTitle!.isNotEmpty)
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: 220 * k),
                          child: Text(
                            event.taskTitle!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(11.0, color: c.mutedFg),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
              if (mobile && hasProgress) SelectionContainer.disabled(child: TeamMemberProgressInline(member: member)),
              if (event.kind == 'approval') ...[
                SelectionContainer.disabled(
                  child: TeamApprovalCard(
                    event: event,
                    agent: agent,
                    approving: approving,
                    fieldAddons: fieldAddons,
                    onDecide: onDecideApproval,
                    screenAnswerable: screenAnswerable,
                    onOpenSession: member == null && event.sessionId == null
                        ? null
                        : () => onOpenSession(member?.sessionId ?? event.sessionId!),
                  ),
                ),
                if (member != null)
                  SelectionContainer.disabled(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: TapTextButton(label: '进入会话查看上下文', onPressed: () => onOpenSession(member.sessionId)),
                    ),
                  ),
              ] else
                Container(
                  decoration: BoxDecoration(
                    color: c.panelBg,
                    border: Border.all(color: c.border, width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusLg * k, k)),
                    child: Stack(
                      fit: StackFit.passthrough,
                      children: [
                        Padding(
                          padding: EdgeInsets.fromLTRB(accentBar != null ? 14 * k : 12 * k, 12 * k, 12 * k, 12 * k),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 8 * k,
                            children: [
                              if (event.taskCode != null)
                                SelectionContainer.disabled(
                                  child: Row(
                                    spacing: 6 * k,
                                    children: [
                                      Container(
                                        padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1 * k),
                                        decoration: BoxDecoration(
                                          color: c.muted,
                                          borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                                        ),
                                        child: Text(
                                          event.taskCode!,
                                          style: TapText.mono(10.5, weight: FontWeight.w600, color: c.fg2),
                                        ),
                                      ),
                                      Expanded(
                                        child: Text(
                                          event.taskTitle ?? '',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TapText.sans(12.2, weight: FontWeight.w600, color: c.fg),
                                        ),
                                      ),
                                      if (taskStatus != null)
                                        Text(
                                          taskStatusLabel(taskStatus),
                                          style: TapText.sans(
                                            11.0,
                                            weight: FontWeight.w600,
                                            color: switch (taskStatus) {
                                              'blocked' => c.destructive,
                                              'waiting_approval' => c.warning,
                                              'running' => c.success,
                                              'done' => c.fg2,
                                              'cancelled' => c.mutedFg,
                                              _ => c.mutedFg,
                                            },
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              if (event.isTaskProgress)
                                SelectionContainer.disabled(
                                  child: Text(
                                    '最新进度 ${verifyTimeText(event.createdAt)}',
                                    style: TapText.sans(10.8, height: 15.0, color: c.mutedFg),
                                  ),
                                ),
                              if (event.text.isNotEmpty) MarkdownView(event.text, codeBlockTools: true),
                              if (showTaskActions && task?.handoff != null)
                                SelectionContainer.disabled(
                                  child: Row(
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
                                                text: task!.handoff!.hasContent
                                                    ? '${taskHandoffLabel(task!.handoff!)}：'
                                                    : taskHandoffLabel(task!.handoff!),
                                                style: TapText.sans(10.8, height: 15.5, color: c.mutedFg),
                                              ),
                                              if (task!.handoff!.hasContent)
                                                TextSpan(
                                                  text: task!.handoff!.firstLine,
                                                  style: TapText.sans(11.2, height: 15.5, color: c.fg2),
                                                ),
                                            ],
                                          ),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              // 舊的結論卡被後端截短過：文末提示進入會話看全文。
                              if (event.clipped)
                                TeamClippedHint(onOpen: member == null ? null : () => onOpenSession(member.sessionId)),
                              if (showPrompt)
                                Container(
                                  padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
                                  decoration: BoxDecoration(
                                    color: dark ? c.bg : c.surface,
                                    border: Border.all(color: c.border, width: k),
                                    borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                                  ),
                                  child: MarkdownView(promptText, codeBlockTools: true),
                                ),
                              if (teamFilesLabel(event) case final files?)
                                SelectionContainer.disabled(
                                  child: Text(files, style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
                                ),
                              if (assignments != null && assignments.isNotEmpty)
                                SelectionContainer.disabled(
                                  child: Container(
                                    decoration: BoxDecoration(
                                      color: dark ? c.bg : c.surface,
                                      border: Border.all(color: c.border, width: k),
                                      borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                                    ),
                                    child: Column(
                                      children: [
                                        for (final raw in assignments)
                                          if (raw is Map)
                                            TeamTap(
                                              label: '${raw['code'] ?? ''} ${raw['title'] ?? ''}，进入会话',
                                              onTap: raw['sessionId'] is String
                                                  ? () => onOpenSession(raw['sessionId'] as String)
                                                  : null,
                                              child: Padding(
                                                padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
                                                child: Row(
                                                  spacing: 8 * k,
                                                  children: [
                                                    Text(
                                                      '${raw['code'] ?? ''}',
                                                      style: TapText.mono(
                                                        10.5,
                                                        weight: FontWeight.w600,
                                                        color: c.mutedFg,
                                                      ),
                                                    ),
                                                    Expanded(
                                                      child: Text(
                                                        '${raw['title'] ?? ''}',
                                                        maxLines: 1,
                                                        overflow: TextOverflow.ellipsis,
                                                        style: TapText.sans(12.0, color: c.fg),
                                                      ),
                                                    ),
                                                    Text('进入会话', style: TapText.sans(11.0, color: c.brand)),
                                                  ],
                                                ),
                                              ),
                                            ),
                                      ],
                                    ),
                                  ),
                                ),
                              if (isBlocked)
                                SelectionContainer.disabled(
                                  child: TeamTaskRecoveryRow(
                                    taskId: event.taskId!,
                                    taskAction: taskAction,
                                    onRetryTask: onRetryTask,
                                    onReassignTask: onReassignTask,
                                    onCancelTask: onCancelTask,
                                  ),
                                ),
                              if (member != null)
                                SelectionContainer.disabled(
                                  child: Row(
                                    spacing: 8 * k,
                                    children: [
                                      if (canStop)
                                        TapButton(
                                          label: '停止',
                                          icon: TapIcon.square,
                                          small: true,
                                          quietDanger: true,
                                          busy: taskAction == 'stop',
                                          onPressed: acting ? null : () => onStopTask(event.taskId!),
                                        ),
                                      const Spacer(),
                                      TapTextButton(label: '进入会话', onPressed: () => onOpenSession(member.sessionId)),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                        if (accentBar != null)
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
                ),
            ],
          ),
        ),
      ],
    );
  }
}
