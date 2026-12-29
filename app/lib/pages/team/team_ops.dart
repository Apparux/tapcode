// 團隊的共用小件與動作：輸入卡上的收件人標記，以及團隊模式的統籌會話頁與舊的團隊頁共用的動作。
// [TeamOps.context] 每次照 [TeamOps.contextOf] 取那一頁最新的 context，先看 [TeamOps.mounted] 再用：分析工具認不出這個
// 對應，照方法搬來之前（State 自己的 context 與 mounted）的寫法不另外改。
// ignore_for_file: use_build_context_synchronously
import 'dart:async';

import '../../cli/index.dart' show cliOf;
import '../../logic/approval_flow.dart';
import '../../logic/limits.dart' show Pace;
import '../../plugins/composer_addons.dart';
import '../../state/session_requests.dart';
import '../../state/teams.dart';
import '../../state/workspace.dart';
import '../../ui/context_menu.dart';
import '../../ui/sheet.dart';
import '../../ui/toast.dart';
import '../session/addon_field.dart' show FieldAddons;
import 'team_leader_leave_sheet.dart';
import 'team_member_process.dart';
import 'team_sheets.dart';
import 'team_watchdog.dart';

import 'package:flutter/widgets.dart';

import '../../logic/team.dart';
import '../../logic/team_member_detail.dart' show reviewableLeaderTargetText;
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/controls.dart' show TouchHitPad, mix;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/ui_scale.dart';
import 'member_cli_scope.dart' show memberStateText;
import '../../ui/form.dart' show cssPx;

/// 輸入卡工具列左側的輕量可點收件人晶片（`发给 统筹 ▾` / `发给 @后端开发 ×`）：
/// 不另增輸入卡高度；點擊主體可切換收件人，點擊 `×` 可清除開頭 `@成员` 切回統籌。
class TeamTargetBadge extends StatelessWidget {
  const TeamTargetBadge({
    super.key,
    required this.member,
    required this.mentioned,
    this.associatedRequirementId,
    this.onPick,
    this.onClear,
  });

  final TeamMember member;
  final bool mentioned;

  /// 在「需求」分頁發給統籌時預設附帶的當前需求編號（例如 `R14`）；切為全局統籌或 `@成员` 時為 null。
  final String? associatedRequirementId;

  /// 點擊收件人晶片主體以開啟收件人選單（以按鈕在 Overlay 中的矩形為錨點）。
  final ValueChanged<Rect>? onPick;

  /// 指向一般成員時點擊 `×` 清除 `@成员` 切回統籌。
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final interactive = onPick != null;
    final showClear = mentioned && !member.isLeadershipSeat && onClear != null;
    final hasReqScope =
        !mentioned && member.isLeadershipSeat && associatedRequirementId != null && associatedRequirementId!.isNotEmpty;
    final highlightBrand = mentioned || hasReqScope;
    final label = mentioned && !member.isLeadershipSeat
        ? '发给 @${member.displayName}'
        : hasReqScope
        ? '${teamTargetBadgeText(member, mentioned: false)} · ${touch ? associatedRequirementId! : '关联 ${associatedRequirementId!}'}'
        : teamTargetBadgeText(member, mentioned: mentioned);

    final Widget baseChip = Container(
      constraints: BoxConstraints(maxWidth: (hasReqScope ? 216 : 168) * k, minHeight: 22 * k),
      padding: EdgeInsets.symmetric(horizontal: (interactive ? 7 : 4) * k, vertical: 2 * k),
      decoration: interactive
          ? BoxDecoration(
              color: highlightBrand ? mix(c.brand, 0.10, c.bg) : mix(c.muted, 0.72, c.bg),
              border: Border.all(color: highlightBrand ? mix(c.brand, 0.32, c.border) : c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
            )
          : null,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * k,
        children: [
          Opacity(opacity: member.isOnVacation ? 0.65 : 1.0, child: AgentIcon(member.agent, size: 13)),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(
                11.4,
                height: 16.0,
                weight: highlightBrand ? FontWeight.w600 : FontWeight.w500,
                color: highlightBrand ? c.brand : c.fg2,
              ),
            ),
          ),
          if (member.isOnVacation || member.liveState == 'vacation')
            Container(
              padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 0.5 * k),
              decoration: BoxDecoration(
                color: c.warning.withValues(alpha: 0.14),
                border: Border.all(color: c.warning.withValues(alpha: 0.35), width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Text(
                '休假',
                style: TapText.sans(10.0, height: 13.5, weight: FontWeight.w500, color: c.warning),
              ),
            ),
          if (interactive && !showClear)
            TapIconView(TapIcon.chevronDown, size: 11 * k, color: highlightBrand ? c.brand : c.mutedFg),
        ],
      ),
    );

    final Widget chipBody = switch (onPick) {
      final pick? => Builder(
        builder: (anchor) => TouchHitPad(
          enabled: touch,
          minWidth: 36,
          minHeight: 36,
          child: FocusTap(
            onTap: () => pick(overlayRect(anchor)),
            radius: TapSizes.radiusPill,
            unit: k,
            child: Semantics(
              container: true,
              button: true,
              label: '$label，点击切换收件人',
              excludeSemantics: true,
              child: NoSelectTap(
                behavior: HitTestBehavior.opaque,
                onTap: () => pick(overlayRect(anchor)),
                child: baseChip,
              ),
            ),
          ),
        ),
      ),
      null => baseChip,
    };

    if (!showClear) {
      return Padding(
        padding: EdgeInsets.only(left: 4 * k),
        child: chipBody,
      );
    }

    return Padding(
      padding: EdgeInsets.only(left: 4 * k),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 2 * k,
        children: [
          Flexible(child: chipBody),
          TouchHitPad(
            enabled: touch,
            minWidth: 36,
            minHeight: 36,
            child: FocusTap(
              onTap: onClear,
              radius: TapSizes.radiusPill,
              unit: k,
              child: Semantics(
                container: true,
                button: true,
                label: '取消 @${member.displayName}，改为发给统筹',
                excludeSemantics: true,
                child: NoSelectTap(
                  behavior: HitTestBehavior.opaque,
                  onTap: onClear,
                  child: Container(
                    padding: EdgeInsets.all(3 * k),
                    decoration: BoxDecoration(
                      color: mix(c.brand, 0.12, c.bg),
                      borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                    ),
                    child: TapIconView(TapIcon.x, size: 11 * k, color: c.brand),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 句中非開頭提及 `@成员` 時於輸入卡頂部附帶的一行切換條，防止無意中把發給統籌的指示劫持給該成員。
class TeamMidSentenceMentionBanner extends StatelessWidget {
  const TeamMidSentenceMentionBanner({
    super.key,
    required this.member,
    required this.routedToLeader,
    required this.onToggle,
  });

  final TeamMember member;

  /// true 表示已改為發給統籌（保留正文中的 `@成员`）；false 表示目前會發給該成員。
  final bool routedToLeader;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final text = routedToLeader ? '已改为发给统筹（正文保留 @${member.displayName}）' : '句中提及 @${member.displayName}，当前将发给该成员';
    final actionText = routedToLeader ? '改为发给 @${member.displayName}' : '改为发给统筹';
    return Container(
      key: const ValueKey('team-mid-sentence-mention-banner'),
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 5 * k),
      decoration: BoxDecoration(
        color: mix(c.brand, 0.07, c.surface),
        border: Border(
          bottom: BorderSide(color: c.border, width: k),
        ),
      ),
      child: Row(
        spacing: 8 * k,
        children: [
          TapIconView(TapIcon.arrowRightLeft, size: 12 * k, color: c.mutedFg),
          Expanded(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(11.2, height: 15.5, color: c.fg2),
            ),
          ),
          TouchHitPad(
            enabled: touch,
            minWidth: 36,
            minHeight: 36,
            child: FocusTap(
              onTap: onToggle,
              radius: TapSizes.radiusSm * k,
              unit: k,
              child: Semantics(
                container: true,
                button: true,
                label: actionText,
                excludeSemantics: true,
                child: NoSelectTap(
                  behavior: HitTestBehavior.opaque,
                  onTap: onToggle,
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
                    child: Text(
                      actionText,
                      style: TapText.sans(11.2, height: 15.5, weight: FontWeight.w600, color: c.brand),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 在輸入框 @ 休假中成員或休假中原統籌時於輸入卡頂部顯示的提示橫條。
class TeamVacationMentionBanner extends StatelessWidget {
  const TeamVacationMentionBanner({super.key, required this.member, this.message});

  final TeamMember member;
  final String? message;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
      decoration: BoxDecoration(
        color: c.warning.withValues(alpha: 0.10),
        border: Border(
          bottom: BorderSide(color: c.warning.withValues(alpha: 0.28), width: k),
        ),
      ),
      child: Row(
        spacing: 6 * k,
        children: [
          Container(
            width: 6 * k,
            height: 6 * k,
            decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
          ),
          Expanded(
            child: Text(message ?? teamVacationMentionHint, style: TapText.sans(11.4, height: 16.0, color: c.warning)),
          ),
        ],
      ),
    );
  }
}

/// 團隊的動作：審批、任務的重試、停止、取消、轉派、成員的
/// 添加、移出、喚醒、角色說明、合併分支、團隊設定。團隊模式的統籌會話頁與舊的團隊頁共用；提示照 [context] 那一頁顯示。
class TeamOps {
  TeamOps({
    required this.controller,
    required this.space,
    required this.contextOf,
    required this.onOpenSession,
    required this.onArchived,
    this.onMissing,
    this.plugins,
    this.onMerged,
    this.controlContext,
  });

  final TeamController controller;
  final ServerSpace space;

  /// 顯示提示、面板的那一頁（每次照最新的取）。
  final BuildContext Function() contextOf;
  final ValueChanged<String> onOpenSession;
  final VoidCallback onArchived;
  final ValueChanged<String>? onMissing;

  /// 輸入卡與審批卡欄位上的插件（測試用；沒給時照 [composerPlugins]）。
  final List<ComposerPlugin>? plugins;

  /// 合併分支之後（重讀專案的 git 狀態）。
  final VoidCallback? onMerged;

  /// 取得目前統籌會話的輸入權憑證（`page`、`ownerKey`），供統籌休假寫入接口核對。
  final LeaderControlContext? controlContext;

  /// 能不能直接作答終端畫面審批（agy）：要帶統籌會話的輸入權（[controlContext]）；獨立的團隊頁沒有，改成進入會話處理。
  bool get canAnswerScreen => controlContext != null;

  BuildContext get context => contextOf();
  bool get mounted => contextOf().mounted;
  bool get canWatchdog => teamWatchdogSupported(space.capabilities);
  bool get canLeaderLeave => teamLeaderLeaveSupported(space.capabilities);
  bool get canLeaderReviews => teamLeaderReviewsSupported(space.capabilities);
  bool get canReviewInterviews => teamReviewInterviewsSupported(space.capabilities);

  Future<void> openManageSheet(TeamSummary summary) async {
    await showSheet<void>(
      context,
      title: '团队设置与归档',
      width: 500,
      builder: (sheetCtx) => TeamManageSheet(
        controller: controller,
        summary: summary,
        onArchived: (report) {
          if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
          // 結束了哪些會話、清理了哪些 worktree，沒清理的是誰、為什麼（後端也寫在時間線上，但歸檔後團隊頁就關了）。
          if (mounted) {
            final text = archiveResultText(report);
            showToast(context, text.title, note: text.note, duration: const Duration(seconds: 6));
          }
          onArchived();
        },
      ),
    );
  }

  /// 這個成員的 CLI（審批卡的說明、決定走哪一條路）：照成員紀錄，找不到時照會話。
  String agentOf(String sessionId) =>
      controller.summary?.memberBySession(sessionId)?.agent ??
      space.sessions.where((item) => item.id == sessionId).firstOrNull?.agent ??
      '';

  /// 審批卡「拒绝并说明」「其他」欄位上的插件：跟會話頁一樣照成員的 CLI 與會話建（繁體轉換）。
  FieldAddons addonsFor(String sessionId) {
    final agent = agentOf(sessionId);
    return (controller, focus) => [
      for (final plugin in plugins ?? composerPlugins)
        plugin(
          ComposerContext(
            agent: agent,
            controller: controller,
            focusNode: focus,
            sessionId: sessionId,
            api: space.api,
            onMissing: onMissing,
            field: true,
          ),
        ),
    ];
  }

  /// 進入成員的會話；[terminal] 時直接看終端畫面（「在终端里选」）。
  void enterSession(String sessionId, {bool terminal = false}) {
    if (terminal) SessionRequests.instance.requestPanel(sessionId, PanelRequest.terminal);
    onOpenSession(sessionId);
  }

  /// 在群聊內回應成員會話的請求：走哪一條路照 logic/approval_flow.dart 的 [approvalPlan]（跟會話頁同一份）。團隊頁沒有成員的
  /// 終端畫面：「在终端里选」進入成員的會話看終端（等 hook 回了才在終端問的 CLI 先交回 terminal）；在終端裡替你選的提問
  /// 進入會話回答；沒寫理由的拒絕交回之後，hook 停不下來的 CLI（Codex）由後端按中斷鍵停下這一輪。
  ///
  /// 終端畫面審批（agy，`Approval.screen`）由後端核對成員的終端畫面後替你按鍵，帶統籌頁的輸入權（[controlContext]，跟團隊
  /// 發送接口一樣）；失敗照回應的代碼說明（見 logic/approval_flow.dart 的 [approvalFailure]）。
  Future<void> decideApproval(
    TeamEvent event,
    String sessionId,
    Decision decision, {
    String? message,
    Map<String, Object>? answers,
    int? option,
    bool persist = false,
  }) async {
    final approval = event.approval;
    if (approval == null) return;
    final plan = approvalPlan(
      drive: approval.drive,
      cli: cliOf(agentOf(sessionId)),
      decision: decision,
      message: message,
      answered: answers != null,
      screen: approval.screen,
    );
    switch (plan.route) {
      case ApprovalRoute.terminal:
        if (plan.release) {
          try {
            await controller.decideApproval(sessionId: sessionId, approvalId: approval.id, decision: Decision.terminal);
          } catch (failure) {
            if (mounted) showToast(context, teamFailure(failure, '交回终端'));
            return;
          }
        }
        if (mounted) enterSession(sessionId, terminal: true);
        return;
      case ApprovalRoute.skipQuestion || ApprovalRoute.driveAnswers:
        // 要讀成員的終端畫面才選得了：進入會話回答。
        enterSession(sessionId);
        return;
      case ApprovalRoute.handOver:
        break;
    }
    var handed = false;
    try {
      final ctrl = approval.screen ? controlContext?.call() : null;
      final sent = await controller.decideApproval(
        sessionId: sessionId,
        approvalId: approval.id,
        decision: decision,
        message: message,
        answers: answers,
        option: option,
        persist: persist,
        screen: approval.screen,
        control: ctrl == null ? null : (page: ctrl.page, ownerKey: ctrl.ownerKey),
        busy: message != null
            ? 'explain'
            : option != null
            ? 'option:$option'
            : decision.name,
        stopAfter: plan.stopAfter,
        onHandedOver: () => handed = true,
      );
      if (!mounted || !sent) return;
      final label = switch (decision) {
        Decision.allow => '已允许',
        Decision.allowSession => '已在本会话允许同类操作',
        Decision.deny when message != null && message.isNotEmpty => '已拒绝并发送说明，成员将按说明继续',
        Decision.deny => '已拒绝',
        Decision.answer => '已提交回答',
        Decision.terminal => '已改为在终端中处理',
      };
      showToast(context, label);
    } catch (failure) {
      if (!mounted) return;
      // 交回了、停下這一輪沒成功：說清楚是哪一步。
      if (handed) {
        showToast(context, '已拒绝，未能停止成员当前的回合：${teamFailure(failure, '停止')}');
        return;
      }
      final reason = approvalFailure(failure);
      switch (reason.kind) {
        // 已經有一次在處理：卡片保持處理中，不再提示。
        case ApprovalFailureKind.inProgress:
          return;
        // 無法確認、或已經按了一部分：到成員的終端裡看停在哪裡。
        case ApprovalFailureKind.terminal:
          showToast(
            context,
            reason.message,
            duration: const Duration(seconds: 8),
            action: (label: '进入终端', run: () => enterSession(sessionId, terminal: true)),
          );
        case ApprovalFailureKind.other:
          showToast(context, teamFailure(failure, '提交'));
        case _:
          showToast(context, reason.message);
      }
    }
  }

  /// 在統籌頁直接處理成員的啟動信任提示（信任資料夾或信任新的 hook），沿用會話頁的 `/trust`、`/trust-hooks` 接口，
  /// 並比照終端畫面審批帶上統籌串流的輸入權憑證（[controlContext]）。
  Future<void> trustMemberStartup(String sessionId, String startup) async {
    try {
      final ctrl = controlContext?.call();
      final sent = await controller.trustMemberStartup(
        sessionId,
        startup,
        control: ctrl == null ? null : (page: ctrl.page, ownerKey: ctrl.ownerKey),
      );
      if (sent && mounted) {
        showToast(context, startup == 'hooks' ? '已发送信任 hook 确认' : '已发送信任文件夹确认');
      }
    } catch (failure) {
      if (mounted) showToast(context, teamFailure(failure, '确认信任'));
    }
  }

  /// 在統籌頁批量處理同目錄多位成員的啟動信任提示（依序送出，回報成功／失敗筆數）。
  Future<void> trustMembersStartup(List<({String sessionId, String startup})> targets) async {
    if (targets.isEmpty) return;
    final ctrl = controlContext?.call();
    final control = ctrl == null ? null : (page: ctrl.page, ownerKey: ctrl.ownerKey);
    var ok = 0;
    Object? lastFailure;
    for (final target in targets) {
      try {
        final sent = await controller.trustMemberStartup(target.sessionId, target.startup, control: control);
        if (sent) ok++;
      } catch (failure) {
        lastFailure = failure;
      }
    }
    if (!mounted) return;
    if (lastFailure != null && ok == 0) {
      showToast(context, teamFailure(lastFailure, '批量确认信任'));
    } else if (lastFailure != null) {
      showToast(context, '已确认 $ok/${targets.length} 项信任，其余请单独处理');
    } else if (ok > 0) {
      showToast(context, '已批量确认 $ok 项信任');
    }
  }

  /// 往前翻一頁時間線。
  Future<void> loadOlder() async {
    try {
      await controller.loadOlder();
    } catch (failure) {
      if (mounted) showToast(context, teamFailure(failure, '加载'));
    }
  }

  /// 停止指定正在執行中的任務，使其立即轉入可重試或轉派的暫停狀態。
  Future<void> stopTask(String taskId) async {
    try {
      if (await controller.stopTask(taskId) && mounted) showToast(context, '已停止该任务');
    } catch (failure) {
      if (mounted) showToast(context, teamFailure(failure, '停止任务'));
    }
  }

  /// 不再處理這個任務（取消之後仍可重試，所以不另外確認）。
  Future<void> cancelTask(String taskId) async {
    final task = controller.tasks.where((item) => item.id == taskId).firstOrNull;
    try {
      if (await controller.cancelTask(taskId) && mounted) showToast(context, taskCancelledToast(task));
    } catch (failure) {
      if (mounted) showToast(context, teamFailure(failure, '取消任务'));
    }
  }

  /// 重試已暫停或已取消的任務。
  Future<void> retryTask(String taskId) async {
    try {
      if (await controller.retryTask(taskId) && mounted) showToast(context, '已重新派发该任务');
    } catch (failure) {
      if (mounted) showToast(context, teamFailure(failure, '重试任务'));
    }
  }

  /// 轉派：在按鈕旁列出可以接手的成員（[reassignTargets]），選了才送；手機也浮在按鈕旁，不從底部彈出。沒做成時原因寫在選單裡。
  void openReassign(BuildContext anchor, String taskId) {
    final summary = controller.summary;
    if (summary == null || controller.taskActions.containsKey(taskId)) return;
    final task = controller.tasks.where((item) => item.id == taskId).firstOrNull;
    final targets = reassignTargets(summary, task);
    if (targets.isEmpty) {
      showToast(context, '团队中没有其他可以接手的成员');
      return;
    }
    final rect = overlayRect(anchor);
    showContextMenu(
      anchor,
      x: rect.left,
      y: rect.bottom + 4,
      flipY: rect.top - 4,
      items: [
        for (final member in targets)
          MenuEntry(
            id: member.sessionId,
            label: member.displayName,
            hint: memberStateText(context, member),
            run: () async {
              try {
                final done = await controller.reassignTask(taskId, member.sessionId);
                if (done && mounted) showToast(context, '已转派给「${member.displayName}」');
              } catch (failure) {
                // 原因寫在選單裡（丟出去的錯誤由選單顯示），不另外跳提示。
                throw teamFailure(failure, '转派');
              }
            },
          ),
      ],
    );
  }

  /// 當原事故框已因解除或結案而從畫面移除、無法就地呈現 `watchdogErrors` 時，改以提示告知使用者被拒原因。
  void _notifyWatchdogFailureIfOrphan(TeamAttention attention, Object failure, String actionLabel) {
    if (!mounted) return;
    if (apiErrorCode(failure) == 'confirmation_required') return;
    if (!controller.watchdogErrors.containsKey(attention.id)) {
      showToast(context, teamFailure(failure, actionLabel));
    }
  }

  /// 看守動作：確認重複執行風險後重新發送任務（只排入發送佇列，不冒稱已送達）。
  Future<bool> watchdogResend(TeamAttention attention, {String? requestId}) async {
    if (attention.taskId.isEmpty) return false;
    try {
      final res = await controller.watchdogResend(
        taskId: attention.taskId,
        incidentId: attention.id,
        attemptId: attention.attemptId,
        confirmPossibleDuplicate: true,
        requestId: requestId,
      );
      if (res == null) return false;
      if (mounted) showToast(context, '已加入发送队列');
      return true;
    } catch (failure) {
      _notifyWatchdogFailureIfOrphan(attention, failure, '重新发送');
      return false;
    }
  }

  /// 看守動作：提醒成員回報當前任務進度或阻礙。
  Future<void> watchdogRemind(TeamAttention attention) async {
    if (attention.taskId.isEmpty) return;
    try {
      final res = await controller.watchdogRemind(
        taskId: attention.taskId,
        incidentId: attention.id,
        attemptId: attention.attemptId,
      );
      if (res != null && mounted) showToast(context, '已将提醒加入成员队列');
    } catch (failure) {
      _notifyWatchdogFailureIfOrphan(attention, failure, '提醒成员');
    }
  }

  /// 看守動作：在按鈕旁列出可接手成員並走看守轉派路徑（帶 `incidentId` 與 `attemptId`）。
  void openWatchdogReassign(BuildContext anchor, TeamAttention attention) {
    final summary = controller.summary;
    if (summary == null || attention.taskId.isEmpty || controller.taskActions.containsKey(attention.taskId)) return;
    final task = controller.tasks.where((item) => item.id == attention.taskId).firstOrNull;
    final targets = reassignTargets(summary, task, fallbackAssignee: attention.sessionId);
    if (targets.isEmpty) {
      showToast(context, '团队中没有其他可以接手的成员');
      return;
    }
    final rect = overlayRect(anchor);
    showContextMenu(
      anchor,
      x: rect.left,
      y: rect.bottom + 4,
      flipY: rect.top - 4,
      items: [
        for (final member in targets)
          MenuEntry(
            id: member.sessionId,
            label: member.displayName,
            hint: memberStateText(context, member),
            run: () async {
              try {
                final res = await controller.watchdogReassign(
                  taskId: attention.taskId,
                  incidentId: attention.id,
                  attemptId: attention.attemptId,
                  assigneeSessionId: member.sessionId,
                );
                if (res != null && mounted) showToast(context, '已转派给「${member.displayName}」');
              } catch (failure) {
                throw teamFailure(failure, '转派');
              }
            },
          ),
      ],
    );
  }

  /// 看守動作：讀取並顯示本次任務已投影的最後回覆（空內容顯示「没有可显示的输出」）。
  Future<void> openWatchdogLastReply(TeamAttention attention) async {
    if (attention.taskId.isEmpty) return;
    try {
      final reply = await controller.watchdogLastReply(
        taskId: attention.taskId,
        incidentId: attention.id,
        attemptId: attention.attemptId,
      );
      if (reply == null || !mounted) return;
      final summary = controller.summary;
      final task = controller.tasks.where((item) => item.id == attention.taskId).firstOrNull;
      final sid = reply.sessionId.isNotEmpty ? reply.sessionId : (attention.sessionId ?? task?.assigneeSessionId);
      final member = sid == null ? null : summary?.memberBySession(sid);
      final canEnter = member != null && !member.isStandby && !member.sessionId.startsWith('pending:');
      final canRemind = attention.executableActions.contains('remind');
      await showWatchdogLastReplySheet(
        context,
        reply: reply,
        task: task,
        member: member,
        onOpenSession: canEnter ? () => onOpenSession(member.sessionId) : null,
        onRemind: canRemind ? () => unawaited(watchdogRemind(attention)) : null,
      );
    } catch (failure) {
      _notifyWatchdogFailureIfOrphan(attention, failure, '查看最后回复');
    }
  }

  /// 單分支或按順序批量合併團隊成員 worktree 分支。[commitDirty] 是使用者選了「合并前提交未提交的改动」；結果寫出
  /// 沒合併的原因與留在 worktree 裡的改動（[mergeResultText]）。
  Future<void> mergeBranches(List<String> sessionIds, {bool commitDirty = false}) async {
    try {
      final results = await controller.mergeBranches(sessionIds: sessionIds, commitDirty: commitDirty);
      if (!mounted) return;
      final text = mergeResultText(results);
      showToast(context, text.title, note: text.note, duration: const Duration(seconds: 6));
      onMerged?.call();
    } catch (failure) {
      if (mounted) showToast(context, teamFailure(failure, '合并'));
    }
  }

  /// 動態為進行中的團隊新增一名成員並啟動其原生會話。
  Future<void> openAddMemberSheet(TeamSummary summary) async {
    await showSheet<void>(
      context,
      title: '添加团队成员',
      width: 480,
      builder: (sheetCtx) => TeamAddMemberSheet(
        controller: controller,
        summary: summary,
        space: space,
        onAdded: (label) {
          if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
          if (mounted) showToast(context, '已添加成员「$label」');
        },
      ),
    );
  }

  Future<bool> removeMember(TeamMember member, {bool rethrowError = false}) async {
    try {
      await controller.removeMember(member.sessionId);
      if (mounted) showToast(context, '已将「${member.displayName}」移出团队');
      return true;
    } catch (failure) {
      if (rethrowError) rethrow;
      if (mounted) showToast(context, teamFailure(failure, '移除成员'));
      return false;
    }
  }

  /// 手動喚醒待啟動或休眠中的成員會話；若 `openAfter` 為真，喚醒後直接進入原生會話。
  Future<void> wakeMember(TeamMember member, {bool openAfter = false}) async {
    try {
      final realId = await controller.wakeMember(member.sessionId);
      if (!mounted) return;
      showToast(context, member.isStandby ? '已启动成员「${member.displayName}」' : '已恢复成员「${member.displayName}」的会话');
      if (openAfter) {
        onOpenSession(realId);
      }
    } catch (failure) {
      if (mounted) showToast(context, teamFailure(failure, '唤醒成员'));
    }
  }

  /// 打開成員的過程頁（已啟動成員才打開，使用現有的 [openTeamMemberProcess]）。
  void openMemberProcess(TeamMember member, {List<Pace> quota = const []}) {
    if (member.isStandby || member.sessionId.startsWith('pending:') || !mounted) return;
    unawaited(
      openTeamMemberProcess(
        context,
        space: space,
        member: member,
        quota: quota,
        onOpenSession: onOpenSession,
        onMissing: onMissing ?? (_) {},
      ),
    );
  }

  /// 請求統籌評價全部成員（[member] 為 null）或單一成員，並提示結果（含已在等待而未重複送出的成員）。
  Future<TeamReviewRequestResult?> requestReviews(TeamSummary summary, {TeamMember? member}) async {
    try {
      final result = await controller.requestReviews(memberIds: member == null ? null : [member.sessionId]);
      if (result != null && mounted) {
        showToast(context, reviewRequestFeedback(result, controller.summary ?? summary, target: member));
      }
      return result;
    } catch (failure) {
      if (mounted) showToast(context, teamFailure(failure, '请求评价'));
      return null;
    }
  }

  /// 由指定普通成員單獨評價原統籌或臨時統籌（失敗時 rethrow 供詳情卡就地呈現原因）。
  Future<TeamLeaderReviewRequestResult?> requestLeaderReview(TeamMember reviewer, TeamReviewableLeader target) async {
    final result = await controller.requestLeaderReview(
      reviewerSessionId: reviewer.sessionId,
      targetSessionId: target.sessionId,
      termId: target.termId,
    );
    if (result != null && mounted) {
      showToast(context, '已请求「${reviewer.displayName}」评价${reviewableLeaderTargetText(target)}');
    }
    return result;
  }

  /// 對指定角色發起評價後的反思訪談（失敗時 rethrow 供面板就地呈現後端錯誤訊息）。
  Future<TeamReviewInterview?> requestReviewInterview(
    TeamMember target, {
    required List<String> reviewIds,
    String? question,
  }) async {
    final interview = await controller.requestReviewInterview(
      targetSessionId: target.sessionId,
      reviewIds: reviewIds,
      question: question,
    );
    if (interview != null && mounted) {
      showToast(context, '已向「${target.displayName}」发起反思访谈');
    }
    return interview;
  }

  /// 設定成員開始休假或修改回歸時間（失敗時 rethrow 供詳情卡顯示原因）。
  Future<void> setMemberVacation(TeamMember member, {int? until}) async {
    final updating = member.isOnVacation;
    await controller.setMemberVacation(member.sessionId, until: until);
    if (mounted) {
      showToast(context, updating ? '已更新「${member.displayName}」的回归时间' : '已为「${member.displayName}」开启休假');
    }
  }

  /// 手動銷假（失敗時 rethrow 供詳情卡顯示原因）。
  Future<void> endMemberVacation(TeamMember member) async {
    await controller.endMemberVacation(member.sessionId);
    if (mounted) {
      showToast(context, '已为「${member.displayName}」销假');
    }
  }

  /// 打開統籌休假對話框（`capabilities.teamLeaderLeave == true`）。
  Future<void> openLeaderLeaveSheet(TeamSummary summary) async {
    if (!canLeaderLeave || !mounted) return;
    final started = await showLeaderLeaveSheet(
      context,
      space: space,
      controller: controller,
      summary: controller.summary ?? summary,
      onOpenSession: onOpenSession,
      controlContext: controlContext,
    );
    if (started != null && mounted) {
      showToast(context, '已发起统筹休假，正在等待临时统筹确认接任');
    }
  }

  /// 打開統籌銷假對話框（方向 `inbound`）。
  Future<void> openLeaderReturnSheet(TeamSummary summary) async {
    if (!canLeaderLeave || !mounted) return;
    final started = await showLeaderReturnSheet(
      context,
      controller: controller,
      summary: controller.summary ?? summary,
      onOpenSession: onOpenSession,
      controlContext: controlContext,
    );
    if (started != null && mounted) {
      showToast(context, '已发起统筹销假，正在等待原统筹确认回归');
    }
  }

  /// 打開統籌交接詳情對話框（讀取 `GET L/{termId}`）。
  Future<void> openLeaderHandoffDetail(String termId) async {
    if (!canLeaderLeave || termId.isEmpty || !mounted) return;
    await showLeaderHandoffDetailSheet(context, controller: controller, termId: termId, onOpenSession: onOpenSession);
  }

  /// 修改進行中統籌休假的回歸時間或改為手動銷假（`PATCH L/{termId}`；失敗 rethrow 供表單顯示原因）。
  Future<void> updateLeaderLeaveUntil(
    TeamLeaderVacation vacation, {
    required int? until,
    int? expectedRevision,
    String? requestId,
  }) async {
    final ctrl = controlContext?.call();
    await controller.updateLeaderLeaveUntil(
      vacation.id,
      requestId: requestId ?? controller.nextLeaderLeaveRequestId(),
      expectedRevision: expectedRevision ?? vacation.revision,
      until: until,
      page: ctrl?.page,
      ownerKey: ctrl?.ownerKey,
    );
    if (mounted) {
      showToast(context, until == null ? '已改为手动销假' : '已更新统筹回归时间');
    }
  }
}
