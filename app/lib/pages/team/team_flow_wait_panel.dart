// 團隊流程分頁的共同等待決策面板與操作回饋橫幅：
// - 顯示共同等待的問題、補充說明、直接影響（可跨需求點擊定位至節點或需求）與間接影響（另行標為潛在影響，不計入等待件數，不寫成停工）；
// - `decisions == 'sharedWait'` 且具 `resolveWait` 動作時可直接點選選項提交，送出中防連點，無統籌輸入權時停用按鈕並引導切換控制權；
// - `decisions == 'locate'` 或不具備提交能力時只提供查看與定位，不顯示可提交選項按鈕；
// - 提問卡、審批、看守、受阻不使用此面板提交，維持原有定位入口。
import 'package:flutter/widgets.dart';

import '../../logic/team_flow.dart';
import '../../state/team_flow.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TapButton, mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart' show UiScale;
import 'team_tap.dart';

/// 共同等待處理回饋橫幅：於頂部呈現成功選擇、409 已由其他設備處理、缺少輸入權或網路失敗提示；
/// 等待因處理完成或衝突移出 `snapshot.waits` 後仍保留顯示，直到使用者關閉或執行下一次選擇。
class TeamFlowWaitFeedbackBanner extends StatelessWidget {
  const TeamFlowWaitFeedbackBanner({
    super.key,
    required this.feedback,
    required this.onDismiss,
    this.onTakeLeaderControl,
    this.onRetry,
  });

  final FlowWaitFeedback feedback;
  final VoidCallback onDismiss;
  final VoidCallback? onTakeLeaderControl;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    // 遵守琥珀色規則：成功用綠、衝突／無輸入權用說明灰、網路失敗用危險色，皆不使用琥珀色。
    final (icon, fg, bg, border) = switch (feedback.tone) {
      FlowWaitFeedbackTone.success => (
        TapIcon.circleCheck,
        c.success,
        mix(c.success, 0.12, c.bg),
        mix(c.success, 0.35, c.border),
      ),
      FlowWaitFeedbackTone.neutral => (TapIcon.info, c.mutedFg, c.muted, c.border),
      FlowWaitFeedbackTone.error => (
        TapIcon.circleAlert,
        c.destructive,
        mix(c.destructive, 0.10, c.bg),
        mix(c.destructive, 0.35, c.border),
      ),
    };

    return Semantics(
      liveRegion: true,
      container: true,
      explicitChildNodes: true,
      label: feedback.message,
      child: Container(
        key: const ValueKey('team-flow-wait-feedback'),
        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          border: Border.all(color: border, width: k),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: 8 * k,
          children: [
            TapIconView(icon, size: 13.5 * k, color: fg),
            Expanded(
              child: ExcludeSemantics(
                child: Text(feedback.message, style: TapText.sans(11.4, height: 16.0, color: c.fg)),
              ),
            ),
            if (feedback.needsControl && onTakeLeaderControl != null)
              TapButton(
                key: const ValueKey('flow-wait-feedback-take-control'),
                label: '切换到这台',
                small: true,
                outline: true,
                onPressed: onTakeLeaderControl,
              ),
            if (feedback.canRetry && onRetry != null)
              TapButton(
                key: const ValueKey('flow-wait-feedback-retry'),
                label: '重试',
                small: true,
                outline: true,
                onPressed: onRetry,
              ),
            TeamTap(
              key: const ValueKey('flow-wait-feedback-dismiss'),
              label: '关闭提示',
              onTap: onDismiss,
              radius: TapSizes.radiusXs * k,
              minSize: 28 * k,
              child: TapIconView(TapIcon.x, size: 13 * k, color: c.mutedFg),
            ),
          ],
        ),
      ),
    );
  }
}

/// 共同等待決策面板（就地展開於「待你决定」提醒列下方，電腦與手機共用同一結構）。
class TeamFlowDecisionPanel extends StatelessWidget {
  const TeamFlowDecisionPanel({
    super.key,
    required this.snapshot,
    required this.wait,
    required this.nowMs,
    required this.wide,
    required this.actionsDisabled,
    required this.leaderControlAvailable,
    required this.resolving,
    this.resolvingOptionId,
    this.feedback,
    required this.onClose,
    required this.onOpenNode,
    required this.onJumpRequirement,
    required this.onResolve,
    this.onTakeLeaderControl,
    this.onLocateWait,
    this.onLocate,
  });

  final FlowSnapshot snapshot;
  final FlowWait wait;
  final int nowMs;
  final bool wide;
  final bool actionsDisabled;
  final bool leaderControlAvailable;
  final bool resolving;
  final String? resolvingOptionId;
  final FlowWaitFeedback? feedback;
  final VoidCallback onClose;
  final ValueChanged<String> onOpenNode;
  final ValueChanged<String> onJumpRequirement;
  final void Function(FlowWait wait, FlowWaitOption option) onResolve;
  final VoidCallback? onTakeLeaderControl;
  final ValueChanged<FlowWait>? onLocateWait;
  final void Function(String sessionId, int? seq)? onLocate;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final canResolve = flowWaitCanResolveOnPage(snapshot, wait);
    final directTargets = wait.directTargets;
    final potentialTargets = wait.potentialTargets;
    final duration = flowWaitDurationText(wait.since, nowMs);
    final canTapOptions = canResolve && !actionsDisabled && leaderControlAvailable && !resolving;

    final retryOption =
        (feedback != null && feedback!.waitId == wait.id && feedback!.canRetry && feedback!.optionId != null)
        ? wait.options.where((o) => o.id == feedback!.optionId).firstOrNull
        : null;

    VoidCallback? locateCallback;
    if (!canResolve && !actionsDisabled) {
      if (onLocateWait != null && (wait.action?.kind == 'locate' || wait.sourceSessionId != null)) {
        locateCallback = () => onLocateWait!(wait);
      } else if (wait.action?.kind == 'locate' &&
          wait.action?.sessionId != null &&
          wait.action!.sessionId!.isNotEmpty &&
          onLocate != null) {
        locateCallback = () => onLocate!(wait.action!.sessionId!, wait.action!.seq);
      }
    }

    return Semantics(
      container: true,
      label: '决策面板 ${wait.displayLabelAt(now: nowMs)}',
      child: Container(
        key: ValueKey('team-flow-decision-panel:${wait.id}'),
        padding: EdgeInsets.all(11 * k),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          border: Border.all(color: mix(c.warning, 0.45, c.border), width: k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 9 * k,
          children: [
            // 標題列：共同等待編號、等待時長、收起鈕
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              spacing: 8 * k,
              children: [
                Container(
                  padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
                  decoration: BoxDecoration(
                    color: c.warningSoft,
                    borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4 * k,
                    children: [
                      TapIconView(TapIcon.bellRing, size: 11 * k, color: c.warning),
                      Text(
                        wait.displayLabelAt(now: nowMs),
                        style: TapText.sans(10.8, weight: FontWeight.w700, color: c.warning),
                      ),
                    ],
                  ),
                ),
                Text(duration, style: TapText.sans(10.8, color: c.mutedFg)),
                const Spacer(),
                TapButton(
                  key: ValueKey('flow-decision-close:${wait.id}'),
                  label: '收起',
                  small: true,
                  outline: true,
                  onPressed: onClose,
                ),
              ],
            ),

            // 問題與補充說明
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4 * k,
              children: [
                Text(
                  wait.reason.isNotEmpty ? wait.reason : '等待用户决定',
                  style: TapText.sans(13.0, height: 18.5, weight: FontWeight.w600, color: c.fg),
                ),
                if (wait.detail != null && wait.detail!.trim().isNotEmpty)
                  Text(wait.detail!.trim(), style: TapText.sans(11.6, height: 17.0, color: c.fg2)),
              ],
            ),

            // 直接影響區塊（可跨需求點擊定位）
            Column(
              key: ValueKey('flow-decision-direct-section:${wait.id}'),
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 5 * k,
              children: [
                Text(
                  wait.hasUnknownImpact ? '直接影响：关联未知' : '直接影响（${directTargets.length} 项）',
                  style: TapText.sans(11.0, weight: FontWeight.w600, color: c.fg2),
                ),
                if (!wait.hasUnknownImpact)
                  Wrap(
                    spacing: 6 * k,
                    runSpacing: 5 * k,
                    children: [
                      for (var i = 0; i < directTargets.length; i++)
                        _ImpactTargetChip(
                          key: ValueKey('flow-decision-direct:${wait.id}:$i'),
                          info: flowWaitTargetInfo(snapshot, directTargets[i]),
                          isPotential: false,
                          actionsDisabled: actionsDisabled,
                          onOpenNode: onOpenNode,
                          onJumpRequirement: onJumpRequirement,
                        ),
                    ],
                  ),
              ],
            ),

            // 間接影響區塊（另行標為潛在影響，不計入等待件數，不寫成停工）
            if (potentialTargets.isNotEmpty)
              Container(
                key: ValueKey('flow-decision-potential-section:${wait.id}'),
                padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
                decoration: BoxDecoration(
                  color: c.muted,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  border: Border.all(color: c.border, width: k),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 5 * k,
                  children: [
                    Wrap(
                      spacing: 6 * k,
                      runSpacing: 2 * k,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          '间接影响（${potentialTargets.length} 项 · 潜在）',
                          style: TapText.sans(10.8, weight: FontWeight.w600, color: c.fg2),
                        ),
                        Text('不计入待决定件数，不表示当前已停工', style: TapText.sans(10.4, color: c.mutedFg)),
                      ],
                    ),
                    Wrap(
                      spacing: 6 * k,
                      runSpacing: 5 * k,
                      children: [
                        for (var i = 0; i < potentialTargets.length; i++)
                          _ImpactTargetChip(
                            key: ValueKey('flow-decision-potential:${wait.id}:$i'),
                            info: flowWaitTargetInfo(snapshot, potentialTargets[i]),
                            isPotential: true,
                            actionsDisabled: actionsDisabled,
                            onOpenNode: onOpenNode,
                            onJumpRequirement: onJumpRequirement,
                          ),
                      ],
                    ),
                  ],
                ),
              ),

            Container(height: k, color: c.border),

            // 選項與提交區塊
            if (canResolve) ...[
              if (!leaderControlAvailable)
                _ControlHintBar(
                  key: ValueKey('flow-decision-no-control:${wait.id}'),
                  message: '当前设备未持有统筹输入权，请先切换到这台后再选择',
                  actionLabel: onTakeLeaderControl != null ? '切换到这台' : null,
                  onAction: onTakeLeaderControl,
                )
              else if (actionsDisabled)
                const _ControlHintBar(message: '当前连接已断开或数据已过期，暂无法提交选择'),
              if (retryOption != null && feedback != null)
                _ControlHintBar(
                  key: ValueKey('flow-decision-retry-bar:${wait.id}'),
                  message: feedback!.message,
                  danger: true,
                  actionLabel: resolving ? null : '重试',
                  onAction: resolving ? null : () => onResolve(wait, retryOption),
                ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6 * k,
                children: [
                  Text('选择处理方式（提交后仅通知统筹，不自动启动任务）', style: TapText.sans(10.8, color: c.mutedFg)),
                  if (wide)
                    Wrap(
                      spacing: 8 * k,
                      runSpacing: 6 * k,
                      children: [
                        for (final opt in wait.options)
                          if (opt.id != null && opt.id!.isNotEmpty && opt.label.isNotEmpty)
                            _DecisionOptionButton(
                              key: ValueKey('flow-wait-option:${wait.id}:${opt.id}'),
                              option: opt,
                              enabled: canTapOptions,
                              busy: resolving && resolvingOptionId == opt.id,
                              disabledReason: !leaderControlAvailable
                                  ? '需要统筹输入权'
                                  : (actionsDisabled ? '当前暂不可操作' : (resolving ? '正在提交' : null)),
                              minHeight: touch ? 38 * k : 32 * k,
                              fullWidth: false,
                              onTap: () => onResolve(wait, opt),
                            ),
                      ],
                    )
                  else
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 6 * k,
                      children: [
                        for (final opt in wait.options)
                          if (opt.id != null && opt.id!.isNotEmpty && opt.label.isNotEmpty)
                            _DecisionOptionButton(
                              key: ValueKey('flow-wait-option:${wait.id}:${opt.id}'),
                              option: opt,
                              enabled: canTapOptions,
                              busy: resolving && resolvingOptionId == opt.id,
                              disabledReason: !leaderControlAvailable
                                  ? '需要统筹输入权'
                                  : (actionsDisabled ? '当前暂不可操作' : (resolving ? '正在提交' : null)),
                              minHeight: 38 * k,
                              fullWidth: true,
                              onTap: () => onResolve(wait, opt),
                            ),
                      ],
                    ),
                ],
              ),
            ] else ...[
              // decisions == 'locate' 或此等待無 resolveWait 動作：僅唯讀展示選項並提供定位，不提供提交按鈕。
              Column(
                key: ValueKey('flow-decision-locate-only:${wait.id}'),
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 6 * k,
                children: [
                  if (wait.options.isNotEmpty)
                    Wrap(
                      spacing: 6 * k,
                      runSpacing: 4 * k,
                      children: [
                        for (final opt in wait.options)
                          if (opt.label.isNotEmpty)
                            Container(
                              padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 3 * k),
                              decoration: BoxDecoration(
                                color: c.muted,
                                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                                border: Border.all(color: c.border, width: k),
                              ),
                              child: Text(opt.label, style: TapText.sans(11.0, color: c.fg2)),
                            ),
                      ],
                    ),
                  Row(
                    spacing: 8 * k,
                    children: [
                      Expanded(
                        child: Text('当前仅支持查看与定位，请前往原对话回复统筹', style: TapText.sans(10.8, color: c.mutedFg)),
                      ),
                      if (locateCallback != null)
                        TapButton(
                          key: ValueKey('flow-decision-locate:${wait.id}'),
                          label: '定位原对话',
                          small: true,
                          outline: true,
                          onPressed: locateCallback,
                        ),
                    ],
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ImpactTargetChip extends StatelessWidget {
  const _ImpactTargetChip({
    super.key,
    required this.info,
    required this.isPotential,
    required this.actionsDisabled,
    required this.onOpenNode,
    required this.onJumpRequirement,
  });

  final FlowWaitTargetInfo info;
  final bool isPotential;
  final bool actionsDisabled;
  final ValueChanged<String> onOpenNode;
  final ValueChanged<String> onJumpRequirement;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final viaSuffix = isPotential && info.via.isNotEmpty ? '（经 ${info.via.join(' → ')}）' : '';
    final text = '${info.label}$viaSuffix';

    VoidCallback? tap;
    if (!actionsDisabled && !info.outsideSnapshot) {
      if (info.nodeId != null) {
        tap = () => onOpenNode(info.nodeId!);
      } else if (info.requirementId != null) {
        tap = () => onJumpRequirement(info.requirementId!);
      }
    }

    final pill = Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 3 * k),
      decoration: BoxDecoration(
        color: isPotential ? c.surface : c.muted,
        borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * k,
        children: [
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(
                11.0,
                weight: isPotential ? FontWeight.w400 : FontWeight.w500,
                color: info.outsideSnapshot ? c.mutedFg : (isPotential ? c.fg2 : c.fg),
              ),
            ),
          ),
          if (tap != null) TapIconView(TapIcon.arrowUpRight, size: 10.5 * k, color: c.mutedFg),
        ],
      ),
    );

    if (tap == null) return pill;
    return TeamTap(
      label: '${isPotential ? '定位潜在影响' : '定位直接影响'} $text',
      onTap: tap,
      radius: TapSizes.radiusXs * k,
      child: pill,
    );
  }
}

class _ControlHintBar extends StatelessWidget {
  const _ControlHintBar({super.key, required this.message, this.danger = false, this.actionLabel, this.onAction});

  final String message;
  final bool danger;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final bg = danger ? mix(c.destructive, 0.10, c.bg) : c.muted;
    final border = danger ? mix(c.destructive, 0.35, c.border) : c.border;
    final iconColor = danger ? c.destructive : c.mutedFg;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 6 * k),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: border, width: k),
      ),
      child: Row(
        spacing: 8 * k,
        children: [
          TapIconView(danger ? TapIcon.circleAlert : TapIcon.info, size: 13 * k, color: iconColor),
          Expanded(
            child: Text(message, style: TapText.sans(11.2, height: 15.5, color: danger ? c.fg : c.fg2)),
          ),
          if (actionLabel != null && onAction != null)
            TapButton(label: actionLabel!, small: true, outline: true, onPressed: onAction),
        ],
      ),
    );
  }
}

class _DecisionOptionButton extends StatelessWidget {
  const _DecisionOptionButton({
    super.key,
    required this.option,
    required this.enabled,
    required this.busy,
    required this.minHeight,
    required this.fullWidth,
    required this.onTap,
    this.disabledReason,
  });

  final FlowWaitOption option;
  final bool enabled;
  final bool busy;
  final double minHeight;
  final bool fullWidth;
  final VoidCallback onTap;
  final String? disabledReason;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final desc = option.description?.trim();
    final hasDesc = desc != null && desc.isNotEmpty;
    final label = busy
        ? '正在提交：${option.label}'
        : '选择 ${option.label}${!enabled && disabledReason != null ? '（$disabledReason）' : ''}';

    final content = Opacity(
      opacity: enabled || busy ? 1.0 : 0.48,
      child: Container(
        constraints: BoxConstraints(minHeight: minHeight),
        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
        decoration: BoxDecoration(
          color: busy ? c.brandSoft : (enabled ? mix(c.brand, 0.06, c.surface) : c.muted),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          border: Border.all(color: busy ? c.brand : (enabled ? mix(c.brand, 0.42, c.border) : c.border), width: k),
        ),
        child: Row(
          mainAxisSize: fullWidth ? MainAxisSize.max : MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: 6 * k,
          children: [
            if (busy)
              TapIconView(TapIcon.refreshCw, size: 12.5 * k, color: c.brand)
            else
              TapIconView(TapIcon.circleCheck, size: 12.5 * k, color: enabled ? c.brand : c.mutedFg),
            Flexible(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2 * k,
                children: [
                  Text(
                    busy ? '${option.label}（正在提交…）' : option.label,
                    style: TapText.sans(11.8, weight: FontWeight.w600, color: enabled || busy ? c.fg : c.mutedFg),
                  ),
                  if (hasDesc) Text(desc, style: TapText.sans(10.6, height: 14.5, color: c.mutedFg)),
                ],
              ),
            ),
          ],
        ),
      ),
    );

    if (!enabled) {
      return Semantics(
        button: true,
        enabled: false,
        label: label,
        child: ExcludeSemantics(child: content),
      );
    }

    return TeamTap(label: label, onTap: onTap, radius: TapSizes.radiusSm * k, child: content);
  }
}
