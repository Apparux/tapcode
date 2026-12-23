// 團隊流程的需求列與獨立展開檢視：
// - 空階段降噪：`stages == 'derived'` 且全部需求的「方案」「开发」皆未記錄時收窄合併這兩欄，
//   釋放寬度給「当前任务」（直接展示執行者與任務編號，多人時前 2 位加 +N）與「审查」；有記錄或 explicit 時自動恢復完整欄位；
// - 泳道表降噪：電腦端採單一外框泳道表與細分隔線，關注列以左側強調邊條標示；
//   琥珀僅用於「待你决定／等你回應」，失敗與受阻用危險色，執行中用品牌色，其餘去框；
// - 展開分支路徑：逐行展開以 `branches[]` 呈現並行分支（節點照整份快照查表，無顯式依賴不畫箭頭）、
//   固定標明「下一步：未记录」及緊湊批次節點明細列。
import 'package:flutter/widgets.dart';

import '../../logic/team_flow.dart';
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/controls.dart' show TapButton, mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/title_tip.dart';
import 'team_tap.dart';

/// 電腦版泳道表的欄位規格（表頭與各需求列共用，確保欄位垂直對齊）。
class FlowDesktopColumn {
  const FlowDesktopColumn({required this.flex, required this.title, this.stage, this.mergedEmpty = false});

  final int flex;
  final String title;
  final FlowStageKey? stage;
  final bool mergedEmpty;
}

/// 依快照狀態與是否收窄空階段，計算電腦版泳道表各欄比例（方案 2 + S11）。
List<FlowDesktopColumn> flowDesktopColumns(FlowSnapshot snapshot, {required bool collapseEmptyStages}) {
  final derived = snapshot.capabilities.stagesDerived;
  final hasOther = snapshot.hasAnyOtherStage;
  if (collapseEmptyStages) {
    return [
      const FlowDesktopColumn(flex: 8, title: '方案 / 开发', mergedEmpty: true),
      if (hasOther) const FlowDesktopColumn(flex: 20, title: '当前任务', stage: FlowStageKey.other),
      const FlowDesktopColumn(flex: 16, title: '审查', stage: FlowStageKey.review),
      const FlowDesktopColumn(flex: 14, title: '整合验证', stage: FlowStageKey.verify),
      const FlowDesktopColumn(flex: 11, title: '交付', stage: FlowStageKey.deliver),
    ];
  }
  return [
    const FlowDesktopColumn(flex: 12, title: '方案', stage: FlowStageKey.plan),
    const FlowDesktopColumn(flex: 14, title: '开发', stage: FlowStageKey.develop),
    const FlowDesktopColumn(flex: 15, title: '审查', stage: FlowStageKey.review),
    const FlowDesktopColumn(flex: 14, title: '整合验证', stage: FlowStageKey.verify),
    const FlowDesktopColumn(flex: 11, title: '交付', stage: FlowStageKey.deliver),
    if (hasOther)
      FlowDesktopColumn(
        flex: 16,
        title: flowStageTitle(FlowStageKey.other, derived: derived),
        stage: FlowStageKey.other,
      ),
  ];
}

/// 電腦版需求欄 flex 權重（表頭與列共用）。
const flowDesktopReqFlex = 28;

/// 單項需求的流程列（收合概覽＋獨立展開明細）。
class TeamFlowRow extends StatelessWidget {
  const TeamFlowRow({
    super.key,
    required this.snapshot,
    required this.requirement,
    required this.columns,
    required this.collapseEmptyStages,
    required this.wide,
    required this.compact,
    required this.expanded,
    required this.actionsDisabled,
    required this.onToggleExpand,
    this.isLast = false,
    this.nodeKeyFor,
    this.highlightedNodeId,
    this.onOpenNode,
    this.onOpenWait,
    this.onLocateWait,
    this.onAskLeader,
    this.onLocate,
    this.onOpenMember,
    this.onJumpRequirement,
  });

  final FlowSnapshot snapshot;
  final FlowRequirement requirement;
  final List<FlowDesktopColumn> columns;
  final bool collapseEmptyStages;
  final bool wide;
  final bool compact;
  final bool expanded;
  final bool actionsDisabled;
  final bool isLast;
  final VoidCallback onToggleExpand;
  final GlobalKey Function(String nodeId)? nodeKeyFor;
  final String? highlightedNodeId;
  final ValueChanged<String>? onOpenNode;
  final ValueChanged<String>? onOpenWait;
  final ValueChanged<FlowWait>? onLocateWait;
  final ValueChanged<String>? onAskLeader;
  final void Function(String sessionId, int? seq)? onLocate;
  final ValueChanged<String>? onOpenMember;
  final ValueChanged<String>? onJumpRequirement;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    // 只有待決定用琥珀；失敗與受阻用危險色；其餘無強調色條。
    final accentColor = switch (requirement.attention) {
      'userPending' => c.warning,
      'failed' || 'blocked' => c.destructive,
      _ => const Color(0x00000000),
    };

    final inner = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (wide)
          _DesktopSummaryRow(
            snapshot: snapshot,
            requirement: requirement,
            columns: columns,
            compact: compact,
            expanded: expanded,
            actionsDisabled: actionsDisabled,
            onToggleExpand: onToggleExpand,
            onOpenNode: onOpenNode,
            onOpenWait: onOpenWait,
            onLocateWait: onLocateWait,
          )
        else
          _MobileSummaryCard(
            snapshot: snapshot,
            requirement: requirement,
            compact: compact,
            expanded: expanded,
            actionsDisabled: actionsDisabled,
            onToggleExpand: onToggleExpand,
            onOpenNode: onOpenNode,
            onOpenWait: onOpenWait,
            onLocateWait: onLocateWait,
          ),
        if (expanded)
          _ExpandedRequirementBody(
            snapshot: snapshot,
            requirement: requirement,
            wide: wide,
            collapseEmptyStages: collapseEmptyStages,
            actionsDisabled: actionsDisabled,
            nodeKeyFor: nodeKeyFor,
            highlightedNodeId: highlightedNodeId,
            onOpenNode: onOpenNode,
            onOpenWait: onOpenWait,
            onLocateWait: onLocateWait,
            onAskLeader: onAskLeader,
            onLocate: onLocate,
            onOpenMember: onOpenMember,
            onJumpRequirement: onJumpRequirement,
          ),
      ],
    );

    if (wide) {
      // 方案 3：電腦版置於單一外框泳道表內，列間以細底線分隔，關注列改用左側 3px 強調邊條。
      return Container(
        key: ValueKey('flow-req:${requirement.id}'),
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(color: accentColor, width: 3 * k),
            bottom: isLast ? BorderSide.none : BorderSide(color: c.border, width: k),
          ),
        ),
        child: inner,
      );
    }

    // 方案 3：手機版維持單張輕量卡片，關注列於左側加強調邊條，無粗重紅／橘全框。
    return ClipRRect(
      key: ValueKey('flow-req:${requirement.id}'),
      borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      child: Container(
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
          border: Border.all(color: c.border, width: k),
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(color: accentColor, width: accentColor.a > 0 ? 3 * k : 0),
            ),
          ),
          child: inner,
        ),
      ),
    );
  }
}

class _DesktopSummaryRow extends StatelessWidget {
  const _DesktopSummaryRow({
    required this.snapshot,
    required this.requirement,
    required this.columns,
    required this.compact,
    required this.expanded,
    required this.actionsDisabled,
    required this.onToggleExpand,
    this.onOpenNode,
    this.onOpenWait,
    this.onLocateWait,
  });

  final FlowSnapshot snapshot;
  final FlowRequirement requirement;
  final List<FlowDesktopColumn> columns;
  final bool compact;
  final bool expanded;
  final bool actionsDisabled;
  final VoidCallback onToggleExpand;
  final ValueChanged<String>? onOpenNode;
  final ValueChanged<String>? onOpenWait;
  final ValueChanged<FlowWait>? onLocateWait;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final vPad = (compact ? 7 : 9) * k;
    final summaryLine = flowRequirementSummaryLine(requirement, snapshot);
    final nextText = flowRequirementNextText(requirement, snapshot);

    return Padding(
      padding: EdgeInsets.fromLTRB(8 * k, vPad, 10 * k, vPad),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          Expanded(
            flex: flowDesktopReqFlex,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: compact ? 3 * k : 4 * k,
              children: [
                TeamTap(
                  key: ValueKey('flow-req-toggle:${requirement.id}'),
                  label: '${expanded ? '收起' : '展开'}需求 ${requirement.id} ${requirement.title}',
                  onTap: onToggleExpand,
                  radius: TapSizes.radiusSm * k,
                  excludeSemantics: false,
                  child: Padding(
                    padding: EdgeInsets.symmetric(vertical: 1.5 * k),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: compact ? 2 * k : 4 * k,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          spacing: 6 * k,
                          children: [
                            TapIconView(
                              expanded ? TapIcon.chevronDown : TapIcon.chevronRight,
                              size: 13.5 * k,
                              color: c.mutedFg,
                            ),
                            _ReqIdPill(id: requirement.id),
                            Expanded(
                              child: Text(
                                requirement.title,
                                maxLines: compact ? 1 : 2,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(compact ? 12.2 : 12.6, weight: FontWeight.w600, color: c.fg),
                              ),
                            ),
                          ],
                        ),
                        if (!compact && summaryLine.isNotEmpty)
                          Padding(
                            padding: EdgeInsets.only(left: 20 * k),
                            child: Text(
                              summaryLine,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(11.2, height: 15.5, color: c.mutedFg),
                            ),
                          ),
                        if (!compact && !expanded && nextText != null)
                          Padding(
                            padding: EdgeInsets.only(left: 20 * k),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              spacing: 4 * k,
                              children: [
                                TapIconView(TapIcon.arrowRight, size: 10.5 * k, color: c.mutedFg),
                                Expanded(
                                  child: Text(
                                    '下一步：$nextText',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TapText.sans(10.8, height: 15.0, color: c.fg2),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.only(left: 20 * k),
                  child: Wrap(
                    spacing: 5 * k,
                    runSpacing: 4 * k,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      _AttentionBadge(attention: requirement.attention),
                      if (requirement.activeStageCount > 1) _MutedTag(text: '${requirement.activeStageCount} 个阶段并行'),
                      for (final wid in requirement.waitIds)
                        _NodeWaitChip(
                          wait: snapshot.waitById(wid),
                          waitId: wid,
                          blockedReasons: snapshot.capabilities.blockedReasons,
                          actionsDisabled: actionsDisabled,
                          onOpenWait: onOpenWait,
                          onLocateWait: onLocateWait,
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          for (final col in columns)
            Expanded(
              flex: col.flex,
              child: col.mergedEmpty
                  ? _MergedEmptyStageCell(compact: compact)
                  : _StageCellWidget(
                      snapshot: snapshot,
                      requirement: requirement,
                      stage: col.stage!,
                      columnTitle: col.title,
                      compact: compact,
                      onOpenNode: onOpenNode,
                      onToggleExpand: onToggleExpand,
                    ),
            ),
        ],
      ),
    );
  }
}

/// 方案 2：當所有需求的「方案」「开发」皆未記錄時收窄合併的靜默格，明確寫「未记录」、不偽造、不佔寬度。
class _MergedEmptyStageCell extends StatelessWidget {
  const _MergedEmptyStageCell({required this.compact});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return TitleTip(
      message: '方案与开发阶段尚未记录',
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: (compact ? 4 : 6) * k),
        child: Text(
          '未记录',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TapText.sans(11.0, color: mix(c.mutedFg, 0.72, c.bg)),
        ),
      ),
    );
  }
}

class _MobileSummaryCard extends StatelessWidget {
  const _MobileSummaryCard({
    required this.snapshot,
    required this.requirement,
    required this.compact,
    required this.expanded,
    required this.actionsDisabled,
    required this.onToggleExpand,
    this.onOpenNode,
    this.onOpenWait,
    this.onLocateWait,
  });

  final FlowSnapshot snapshot;
  final FlowRequirement requirement;
  final bool compact;
  final bool expanded;
  final bool actionsDisabled;
  final VoidCallback onToggleExpand;
  final ValueChanged<String>? onOpenNode;
  final ValueChanged<String>? onOpenWait;
  final ValueChanged<FlowWait>? onLocateWait;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final summaryLine = flowRequirementSummaryLine(requirement, snapshot);
    final nextText = flowRequirementNextText(requirement, snapshot);
    final derived = snapshot.capabilities.stagesDerived;
    final allStages = [...flowPrimaryStages, if (requirement.hasOtherStage) FlowStageKey.other];
    // 方案 2：手機預設只展示有實質狀態的階段，「未记录／尚未启动／不适用」於展開明細中交代；
    // 按批次與輪次比對驗證時，若批次已在整合中而本輪尚未啟動驗證，手機也明確展示「整合验证 · 尚未启动」。
    final integratingUnverified =
        snapshot.capabilities.verifyBatchRound && requirement.batches.any((b) => b.home && b.status == 'integrating');
    final visibleStages = [
      for (final stage in allStages)
        if (flowStageSubstantiveForMobile(requirement.stageOf(stage)) ||
            (stage == FlowStageKey.verify && integratingUnverified && requirement.stageOf(stage).state == 'notStarted'))
          stage,
    ];

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: (compact ? 6 : 8) * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: (compact ? 4 : 6) * k,
        children: [
          TeamTap(
            key: ValueKey('flow-req-toggle:${requirement.id}'),
            label: '${expanded ? '收起' : '展开'}需求 ${requirement.id} ${requirement.title}',
            onTap: onToggleExpand,
            radius: TapSizes.radiusSm * k,
            excludeSemantics: false,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 3 * k,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: 5 * k,
                  children: [
                    TapIconView(
                      expanded ? TapIcon.chevronDown : TapIcon.chevronRight,
                      size: 13.5 * k,
                      color: c.mutedFg,
                    ),
                    _ReqIdPill(id: requirement.id),
                    Expanded(
                      child: Text(
                        requirement.title,
                        maxLines: compact ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(12.4, weight: FontWeight.w600, color: c.fg),
                      ),
                    ),
                    _AttentionBadge(attention: requirement.attention),
                  ],
                ),
                if (!compact && summaryLine.isNotEmpty)
                  Padding(
                    padding: EdgeInsets.only(left: 19 * k),
                    child: Text(
                      summaryLine,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.0, height: 15.0, color: c.mutedFg),
                    ),
                  ),
                if (!compact && !expanded && nextText != null)
                  Padding(
                    padding: EdgeInsets.only(left: 19 * k),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 4 * k,
                      children: [
                        TapIconView(TapIcon.arrowRight, size: 10.5 * k, color: c.mutedFg),
                        Expanded(
                          child: Text(
                            '下一步：$nextText',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(10.8, height: 15.0, color: c.fg2),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          // 階段摘要以 Wrap 自動換行，杜絕手機橫向捲動；去雙層框減輕視覺重量（方案 2、3）。
          if (visibleStages.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(left: 19 * k),
              child: Wrap(
                spacing: 6 * k,
                runSpacing: 4 * k,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final stage in visibleStages)
                    _MobileStagePill(
                      snapshot: snapshot,
                      requirement: requirement,
                      stage: stage,
                      derived: derived,
                      compact: compact,
                      onTap: () {
                        final cell = requirement.stageOf(stage);
                        if (cell.nodes.length == 1 && onOpenNode != null) {
                          onOpenNode!(cell.nodes.first);
                        } else {
                          onToggleExpand();
                        }
                      },
                    ),
                ],
              ),
            )
          else
            Padding(
              padding: EdgeInsets.only(left: 19 * k),
              child: Text('阶段记录为空，展开查看详情', style: TapText.sans(10.8, color: c.mutedFg)),
            ),
          if (requirement.waitIds.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(left: 19 * k),
              child: Wrap(
                spacing: 5 * k,
                runSpacing: 4 * k,
                children: [
                  for (final wid in requirement.waitIds)
                    _NodeWaitChip(
                      wait: snapshot.waitById(wid),
                      waitId: wid,
                      blockedReasons: snapshot.capabilities.blockedReasons,
                      actionsDisabled: actionsDisabled,
                      onOpenWait: onOpenWait,
                      onLocateWait: onLocateWait,
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _StageCellWidget extends StatelessWidget {
  const _StageCellWidget({
    required this.snapshot,
    required this.requirement,
    required this.stage,
    required this.columnTitle,
    required this.compact,
    required this.onToggleExpand,
    this.onOpenNode,
  });

  final FlowSnapshot snapshot;
  final FlowRequirement requirement;
  final FlowStageKey stage;
  final String columnTitle;
  final bool compact;
  final VoidCallback onToggleExpand;
  final ValueChanged<String>? onOpenNode;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final cell = requirement.stageOf(stage);
    final fullText = flowStageCellText(cell, requirement, stage);
    final displayText = flowStageCellText(cell, requirement, stage, compact: compact);
    final waitingOnUser = flowStageCellWaitingOnUser(cell, snapshot);
    final visual = _stageVisual(c, cell.state, waitingOnUser: waitingOnUser);
    final singleNode = cell.nodes.length == 1 ? snapshot.nodeById(cell.nodes.first) : null;
    final customNames = flowStageCustomNames(cell, snapshot);
    final shownCustomNames = customNames.where((name) => name != columnTitle).toList();
    final actors =
        (stage == FlowStageKey.other ||
            stage == FlowStageKey.develop ||
            stage == FlowStageKey.plan ||
            snapshot.capabilities.stagesExplicit ||
            (stage == FlowStageKey.review && snapshot.capabilities.reviewTargets))
        ? flowStageActors(cell, snapshot)
        : const <FlowStageActor>[];
    final showActors = actors.isNotEmpty && (stage == FlowStageKey.other || !compact);
    final maxActors = compact ? 1 : 2;
    final visibleActors = showActors ? actors.take(maxActors).toList() : const [];
    final extraActors = showActors && actors.length > maxActors ? actors.length - maxActors : 0;

    final steps = [
      for (final s in flowStageSteps(cell, snapshot))
        if (s.state != 'notApplicable' || (s.name != null && s.name!.trim().isNotEmpty)) s,
    ];
    final maxSteps = compact ? 1 : 2;
    final visibleSteps = steps.take(maxSteps).toList();
    final extraSteps = steps.length > maxSteps ? steps.length - maxSteps : 0;
    final verifyMeta = stage == FlowStageKey.verify ? flowVerifyCellMeta(requirement, snapshot) : null;

    final tappable = cell.nodes.isNotEmpty || (verifyMeta != null && verifyMeta.historyCount > 0);
    // 方案 3：只有待決定（琥珀）、失敗與受阻（危險色）、執行中（品牌色）帶薄染底色，其餘去框。
    final content = Container(
      padding: EdgeInsets.symmetric(horizontal: visual.tinted ? 7 * k : 4 * k, vertical: (compact ? 3.5 : 5) * k),
      decoration: visual.tinted
          ? BoxDecoration(
              color: visual.bg,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              border: visual.border != null ? Border.all(color: visual.border!, width: k) : null,
            )
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        spacing: 2.5 * k,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: 4 * k,
            children: [
              if (visual.icon != null) TapIconView(visual.icon!, size: 11.5 * k, color: visual.fg),
              Expanded(
                child: Text(
                  displayText,
                  // 審查部分通過在緊湊模式採用較短單位（如「2 过 · 6 未审」）並允許多行折行，確保數字不被省略號截斷。
                  maxLines: stage == FlowStageKey.review && cell.state == 'partial' ? 3 : 2,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(
                    11.2,
                    height: 15.0,
                    weight: visual.tinted || cell.state == 'done' || cell.state == 'passed'
                        ? FontWeight.w600
                        : FontWeight.w500,
                    color: visual.fg,
                  ),
                ),
              ),
            ],
          ),
          if (shownCustomNames.isNotEmpty)
            Text(
              shownCustomNames.join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(10.2, height: 14.0, weight: FontWeight.w500, color: c.fg2),
            ),
          if (!compact && verifyMeta != null && verifyMeta.subLabel != null)
            Text(
              verifyMeta.subLabel!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(10.2, height: 14.0, color: c.mutedFg),
            ),
          if (visibleActors.isNotEmpty)
            for (var i = 0; i < visibleActors.length; i++)
              () {
                final actor = visibleActors[i];
                final isDanger = _actorIsStartFailed(actor) || actor.state == 'failed';
                final dimmed = _actorIsDimmed(actor);
                final suffix = _actorVisualSuffix(actor, cellState: cell.state, singleActor: actors.length == 1);
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4 * k,
                  children: [
                    if (actor.agent != null && actor.agent!.isNotEmpty)
                      Opacity(
                        opacity: dimmed ? 0.65 : 1.0,
                        child: AgentIcon(actor.agent!, size: 11.5 * k),
                      ),
                    Expanded(
                      child: Text(
                        '${actor.memberName}'
                        '${actor.taskCode != null && actor.taskCode!.isNotEmpty ? ' · ${actor.taskCode!}' : ''}'
                        '${actor.reviewTargetLabel != null ? ' · ${actor.reviewTargetLabel!}' : ''}'
                        '$suffix'
                        '${i == visibleActors.length - 1 && extraActors > 0 ? ' +$extraActors' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(
                          10.4,
                          color: isDanger
                              ? c.destructive
                              : dimmed
                              ? c.mutedFg
                              : c.fg2,
                        ),
                      ),
                    ),
                  ],
                );
              }(),
          if (visibleSteps.isNotEmpty)
            for (var i = 0; i < visibleSteps.length; i++)
              () {
                final step = visibleSteps[i];
                final stepCode = step.stepId;
                final stepText = (stepCode != null && stepCode.isNotEmpty && !step.displayTitle.startsWith(stepCode))
                    ? '$stepCode ${step.displayTitle}'
                    : step.displayTitle;
                final isUnknown = step.state == 'unknown' && step.stateReason == 'taskUnknown';
                return Text(
                  '$stepText${isUnknown ? '（关联未知）' : ''}'
                  '${i == visibleSteps.length - 1 && extraSteps > 0 ? ' +$extraSteps' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(10.2, height: 14.0, color: c.mutedFg),
                );
              }(),
        ],
      ),
    );

    final tooltipActors = actors
        .map(
          (a) =>
              '${a.memberName}${a.taskCode != null && a.taskCode!.isNotEmpty ? ' (${a.taskCode})' : ''}'
              '${a.reviewTargetLabel != null ? '（${a.reviewTargetLabel!}）' : ''}'
              '${_actorSemanticSuffix(a, cellState: cell.state, singleActor: actors.length == 1)}',
        )
        .join('、');
    final tooltipSteps = steps
        .map((s) {
          final code = s.stepId;
          final base = (code != null && code.isNotEmpty && !s.displayTitle.startsWith(code))
              ? '$code ${s.displayTitle}'
              : s.displayTitle;
          return '$base（${flowNodeStateLabel(s)}）';
        })
        .join('、');
    final headTitle = shownCustomNames.isNotEmpty ? '$columnTitle（${shownCustomNames.join('、')}）' : columnTitle;
    final tipParts = <String>[
      '$headTitle：$fullText',
      if (verifyMeta?.semanticLabel != null) verifyMeta!.semanticLabel!,
      if (tooltipActors.isNotEmpty) tooltipActors,
      if (tooltipSteps.isNotEmpty) tooltipSteps,
    ];
    final tipped = TitleTip(message: tipParts.join(' · '), child: content);

    final semanticActors = _formatSemanticActors(actors, cellState: cell.state);
    final semanticParts = <String>[
      '${requirement.id} $headTitle：$fullText',
      if (verifyMeta?.semanticLabel != null) verifyMeta!.semanticLabel!,
      if (semanticActors.isNotEmpty) semanticActors,
      if (tooltipSteps.isNotEmpty) tooltipSteps,
    ];
    final semanticLabel = semanticParts.join(' · ');

    if (!tappable) return tipped;
    return TeamTap(
      label: semanticLabel,
      onTap: () {
        if (singleNode != null && onOpenNode != null) {
          onOpenNode!(singleNode.id);
        } else {
          onToggleExpand();
        }
      },
      radius: TapSizes.radiusSm * k,
      child: tipped,
    );
  }
}

bool _actorIsStartFailed(FlowStageActor a) => a.state == 'queued' && a.stateReason == 'startFailed';

bool _actorIsDimmed(FlowStageActor a) {
  if (a.running || _actorIsStartFailed(a) || a.state == 'failed' || a.state == 'blocked' || a.state == 'waiting') {
    return false;
  }
  return a.state == 'queued' ||
      a.state == 'assigned' ||
      a.state == 'done' ||
      a.state == 'passed' ||
      a.state == 'cancelled' ||
      a.state == 'interrupted' ||
      a.state == 'incomplete' ||
      a.state == 'unknown';
}

/// 唯一成員的狀態與格子本身狀態完全一致時不再重複顯示後綴（例如「已分配 · 小雨 T7」不重寫「（已分配）」）。
/// 啟動失敗屬於須處理的異常，即使格子寫「排队中」也一律保留「（启动失败）」。
bool _actorMatchesCellState(FlowStageActor a, String cellState) {
  if (_actorIsStartFailed(a)) return false;
  return switch (a.state) {
    'running' => cellState == 'running',
    'queued' => cellState == 'queued',
    'assigned' => cellState == 'assigned',
    'waiting' => cellState == 'waiting',
    'blocked' => cellState == 'blocked',
    'failed' => cellState == 'failed',
    'done' || 'passed' => cellState == 'done' || cellState == 'passed',
    'cancelled' => cellState == 'cancelled',
    'interrupted' => cellState == 'interrupted',
    'incomplete' => cellState == 'incomplete',
    'unknown' => cellState == 'unknown',
    _ => false,
  };
}

/// 階段格畫面用的成員狀態後綴：區分排隊、已分配、啟動失敗、受阻、等待、已取消與未知；執行中與已完成（已淡化）畫面不另加字。
String _actorVisualSuffix(FlowStageActor a, {required String cellState, required bool singleActor}) {
  if (singleActor && _actorMatchesCellState(a, cellState)) return '';
  if (_actorIsStartFailed(a)) return '（启动失败）';
  return switch (a.state) {
    'queued' => '（排队）',
    'assigned' => '（已分配）',
    'blocked' => '（受阻）',
    'failed' => '（失败）',
    'waiting' => '（等待）',
    'cancelled' => '（已取消）',
    'interrupted' => '（已中断）',
    'incomplete' => '（未完成）',
    'unknown' => '（未知）',
    'running' || 'done' || 'passed' => '',
    _ => '（未知）',
  };
}

/// 階段格讀屏與懸停提示用的成員狀態後綴：列出每位成員的明確狀態（含已完成、已取消、執行中、未知、啟動失敗），
/// 僅在唯一成員與格子狀態相同時省略重複字。
String _actorSemanticSuffix(FlowStageActor a, {required String cellState, required bool singleActor}) {
  if (singleActor && _actorMatchesCellState(a, cellState)) return '';
  if (_actorIsStartFailed(a)) return '（启动失败）';
  return switch (a.state) {
    'running' => '（执行中）',
    'queued' => '（排队）',
    'assigned' => '（已分配）',
    'blocked' => '（受阻）',
    'failed' => '（失败）',
    'waiting' => '（等待）',
    'done' || 'passed' => '（已完成）',
    'cancelled' => '（已取消）',
    'interrupted' => '（已中断）',
    'incomplete' => '（未完成）',
    'unknown' => '（未知）',
    _ => '（未知）',
  };
}

/// 階段格讀屏用的全部成員列表（不含 +N 縮略），電腦與手機採同一套寫法。
String _formatSemanticActors(List<FlowStageActor> actors, {required String cellState}) {
  final single = actors.length == 1;
  return actors
      .map(
        (a) =>
            '${a.memberName}${a.taskCode != null && a.taskCode!.isNotEmpty ? ' ${a.taskCode}' : ''}'
            '${a.reviewTargetLabel != null ? '（${a.reviewTargetLabel!}）' : ''}'
            '${_actorSemanticSuffix(a, cellState: cellState, singleActor: single)}',
      )
      .join('、');
}

class _MobileStagePill extends StatelessWidget {
  const _MobileStagePill({
    required this.snapshot,
    required this.requirement,
    required this.stage,
    required this.derived,
    required this.compact,
    required this.onTap,
  });

  final FlowSnapshot snapshot;
  final FlowRequirement requirement;
  final FlowStageKey stage;
  final bool derived;
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final cell = requirement.stageOf(stage);
    final text = flowStageCellText(cell, requirement, stage);
    final waitingOnUser = flowStageCellWaitingOnUser(cell, snapshot);
    final visual = _stageVisual(c, cell.state, waitingOnUser: waitingOnUser);
    final baseStageName = stage == FlowStageKey.other && derived ? '当前任务' : flowStageTitle(stage, derived: derived);
    final customNames = flowStageCustomNames(cell, snapshot).where((name) => name != baseStageName).toList();
    final stageName = customNames.isNotEmpty ? '$baseStageName（${customNames.join('、')}）' : baseStageName;
    final actors =
        (stage == FlowStageKey.other ||
            snapshot.capabilities.stagesExplicit ||
            (stage == FlowStageKey.review && snapshot.capabilities.reviewTargets))
        ? flowStageActors(cell, snapshot)
        : const <FlowStageActor>[];
    final steps = [
      for (final s in flowStageSteps(cell, snapshot))
        if (s.state != 'notApplicable' || (s.name != null && s.name!.trim().isNotEmpty)) s,
    ];
    // 手機膠囊代表成員略過已取消任務；無其他成員時優先顯示首個計畫步驟，兩者皆空才退回既有成員。
    final activeActors = actors.where((a) => a.state != 'cancelled').toList();
    final repActor = activeActors.isNotEmpty
        ? activeActors.first
        : (steps.isEmpty && actors.isNotEmpty ? actors.first : null);
    final actorHint = repActor != null
        ? ' · ${repActor.memberName}${repActor.taskCode != null && repActor.taskCode!.isNotEmpty ? ' ${repActor.taskCode}' : ''}'
              '${repActor.reviewTargetLabel != null ? ' · ${repActor.reviewTargetLabel!}' : ''}'
              '${_actorVisualSuffix(repActor, cellState: cell.state, singleActor: actors.length == 1)}'
              '${actors.length > 1 ? ' +${actors.length - 1}' : ''}'
        : steps.isNotEmpty
        ? ' · ${steps.first.displayTitle}${steps.length > 1 ? ' +${steps.length - 1}' : ''}'
        : '';
    final verifyMeta = stage == FlowStageKey.verify ? flowVerifyCellMeta(requirement, snapshot) : null;
    final verifyHint = (actorHint.isEmpty && verifyMeta?.roundLabel != null) ? ' · ${verifyMeta!.roundLabel!}' : '';
    final semanticActors = _formatSemanticActors(actors, cellState: cell.state);
    final semanticSteps = steps
        .map((s) {
          final code = s.stepId;
          final base = (code != null && code.isNotEmpty && !s.displayTitle.startsWith(code))
              ? '$code ${s.displayTitle}'
              : s.displayTitle;
          return '$base（${flowNodeStateLabel(s)}）';
        })
        .join('、');
    final semanticParts = <String>[
      '${requirement.id} $stageName：$text',
      if (verifyMeta?.semanticLabel != null) verifyMeta!.semanticLabel!,
      if (semanticActors.isNotEmpty) semanticActors,
      if (semanticSteps.isNotEmpty) semanticSteps,
    ];
    final semanticLabel = semanticParts.join(' · ');

    // 方案 3：手機膠囊拿掉雙層邊框；僅「待你决定／失败／受阻／执行中」帶薄染底色，其餘以乾淨圖示＋文字呈現。
    return TeamTap(
      label: semanticLabel,
      onTap: onTap,
      radius: TapSizes.radiusSm * k,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: visual.tinted ? 6.5 * k : 3 * k, vertical: (compact ? 2.5 : 3.5) * k),
        decoration: visual.tinted
            ? BoxDecoration(color: visual.bg, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k))
            : null,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 3.5 * k,
          children: [
            if (visual.icon != null) TapIconView(visual.icon!, size: 11 * k, color: visual.fg),
            Flexible(
              child: Text(
                '$stageName · $text$actorHint$verifyHint',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(
                  10.8,
                  weight: visual.tinted || cell.state == 'done' || cell.state == 'passed'
                      ? FontWeight.w600
                      : FontWeight.w500,
                  color: visual.fg,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ExpandedRequirementBody extends StatelessWidget {
  const _ExpandedRequirementBody({
    required this.snapshot,
    required this.requirement,
    required this.wide,
    required this.collapseEmptyStages,
    required this.actionsDisabled,
    this.nodeKeyFor,
    this.highlightedNodeId,
    this.onOpenNode,
    this.onOpenWait,
    this.onLocateWait,
    this.onAskLeader,
    this.onLocate,
    this.onOpenMember,
    this.onJumpRequirement,
  });

  final FlowSnapshot snapshot;
  final FlowRequirement requirement;
  final bool wide;
  final bool collapseEmptyStages;
  final bool actionsDisabled;
  final GlobalKey Function(String nodeId)? nodeKeyFor;
  final String? highlightedNodeId;
  final ValueChanged<String>? onOpenNode;
  final ValueChanged<String>? onOpenWait;
  final ValueChanged<FlowWait>? onLocateWait;
  final ValueChanged<String>? onAskLeader;
  final void Function(String sessionId, int? seq)? onLocate;
  final ValueChanged<String>? onOpenMember;
  final ValueChanged<String>? onJumpRequirement;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final groups = groupRequirementNodesByBatch(requirement);
    final explicitDeps = snapshot.capabilities.explicitDependencies;
    final reqDeps = explicitDeps
        ? dependenciesForRequirement(snapshot, requirement.id)
        : (incoming: const <FlowDependency>[], outgoing: const <FlowDependency>[]);
    final nextSteps = flowRequirementNextSteps(requirement, snapshot);
    final nextText = flowRequirementNextText(requirement, snapshot);
    final unrecordedStages = [
      for (final stage in flowPrimaryStages)
        if (requirement.stageOf(stage).state == 'notRecorded' && requirement.stageOf(stage).nodes.isEmpty)
          flowStageTitle(stage, derived: snapshot.capabilities.stagesDerived),
    ];
    final notApplicableStages = [
      for (final stage in flowPrimaryStages)
        if (requirement.stageOf(stage).state == 'notApplicable')
          flowStageTitle(stage, derived: snapshot.capabilities.stagesDerived),
    ];

    return Container(
      key: ValueKey('flow-req-detail:${requirement.id}'),
      decoration: BoxDecoration(
        color: mix(c.muted, 0.40, c.bg),
        border: Border(
          top: BorderSide(color: c.border, width: k),
        ),
      ),
      padding: EdgeInsets.fromLTRB(wide ? 28 * k : 10 * k, 8 * k, 10 * k, 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Wrap(
            spacing: 6 * k,
            runSpacing: 5 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _MutedTag(
                text:
                    '任务 ${requirement.counts.tasks}（进行 ${requirement.counts.open} / 完成 ${requirement.counts.done}'
                    '${requirement.counts.cancelled > 0 ? ' / 取消 ${requirement.counts.cancelled}' : ''}'
                    '${requirement.counts.reworks > 0 ? ' / 返工 ${requirement.counts.reworks} 次' : ''}）',
              ),
              if (requirement.rework.reworkTasks > 0 && requirement.rework.reworkTasks != requirement.rework.reworks)
                _MutedTag(text: '返工任务 ${requirement.rework.reworkTasks} 项'),
              if (requirement.rework.retries > 0) _MutedTag(text: '累计重试 ${requirement.rework.retries} 次'),
              if (requirement.rework.unknownChains > 0) _MutedTag(text: '${requirement.rework.unknownChains} 项返工来源未知'),
              // 手機版與收窄空欄時在展開明細裡明確交代未記錄與不適用階段，不隱藏資料缺口。
              if ((!wide || collapseEmptyStages) && unrecordedStages.isNotEmpty)
                _MutedTag(text: '未记录阶段：${unrecordedStages.join('、')}'),
              if (notApplicableStages.isNotEmpty) _MutedTag(text: '不适用阶段：${notApplicableStages.join('、')}'),
              if (!explicitDeps)
                const _MutedTag(text: '按批次分组（依赖未记录）')
              else if (reqDeps.incoming.isEmpty && reqDeps.outgoing.isEmpty)
                const _MutedTag(text: '此需求暂无依赖记录'),
              // 下一步：有計畫步驟時顯示實際下一步（首步在快照內可點擊定位），否則明確寫「下一步：未记录」。
              if (nextText != null)
                _NotePill(
                  text: '下一步：$nextText',
                  semanticsLabel: '定位下一步 $nextText',
                  onTap: (!actionsDisabled && nextSteps.first.node != null && onOpenNode != null)
                      ? () => onOpenNode!(nextSteps.first.id)
                      : null,
                )
              else
                const _MutedTag(text: '下一步：未记录'),
            ],
          ),
          if (snapshot.capabilities.deliveryRecords && requirement.milestones != null)
            FlowMilestonesSection(
              requirementId: requirement.id,
              milestones: requirement.milestones!,
              deliveries: flowDeliveriesForMilestones(snapshot, requirement.id, requirement.milestones!),
            ),
          if (explicitDeps && (reqDeps.incoming.isNotEmpty || reqDeps.outgoing.isNotEmpty))
            _DependenciesSection(
              snapshot: snapshot,
              requirementId: requirement.id,
              incoming: reqDeps.incoming,
              outgoing: reqDeps.outgoing,
              actionsDisabled: actionsDisabled,
              onOpenNode: onOpenNode,
              onOpenWait: onOpenWait,
              onJumpRequirement: onJumpRequirement,
            ),
          // 並行分支路徑（節點一律照整份 FlowSnapshot.nodeById 查表；無顯式依賴不畫箭頭）。
          if (requirement.branches.isNotEmpty)
            _BranchesSection(
              snapshot: snapshot,
              branches: requirement.branches,
              explicitDeps: explicitDeps,
              onOpenNode: onOpenNode,
            ),
          if (groups.isEmpty)
            Text('此需求尚未记录任务或步骤。', style: TapText.sans(11.4, color: c.mutedFg))
          else
            for (final group in groups)
              _BatchGroupSection(
                snapshot: snapshot,
                group: group,
                requirementId: requirement.id,
                explicitDeps: explicitDeps,
                actionsDisabled: actionsDisabled,
                nodeKeyFor: nodeKeyFor,
                highlightedNodeId: highlightedNodeId,
                onOpenNode: onOpenNode,
                onOpenWait: onOpenWait,
                onLocateWait: onLocateWait,
                onLocate: onLocate,
                onOpenMember: onOpenMember,
                onJumpRequirement: onJumpRequirement,
              ),
          if (snapshot.capabilities.verifyBatchRound && flowRequirementVerifyHistory(requirement).isNotEmpty)
            _VerifyHistorySection(requirementId: requirement.id, entries: flowRequirementVerifyHistory(requirement)),
          if (onAskLeader != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TapButton(
                label: '向统筹询问此需求',
                icon: TapIcon.messageSquare,
                small: true,
                outline: true,
                onPressed: actionsDisabled ? null : () => onAskLeader!('关于 ${requirement.id}（${requirement.title}）：'),
              ),
            ),
        ],
      ),
    );
  }
}

/// 明確記錄的依賴區塊（協議第 15 節）：以「本需求在等」與「在等本需求」分組，每列均以等的一方在前寫成整句
/// 「A 等待 B 完成／审查通过／合入／作出决定 · 状态」，不使用方向貼標或「后解锁」字樣，讀屏與畫面順序一致。
class _DependenciesSection extends StatelessWidget {
  const _DependenciesSection({
    required this.snapshot,
    required this.requirementId,
    required this.incoming,
    required this.outgoing,
    required this.actionsDisabled,
    this.onOpenNode,
    this.onOpenWait,
    this.onJumpRequirement,
  });

  final FlowSnapshot snapshot;
  final String requirementId;
  final List<FlowDependency> incoming;
  final List<FlowDependency> outgoing;
  final bool actionsDisabled;
  final ValueChanged<String>? onOpenNode;
  final ValueChanged<String>? onOpenWait;
  final ValueChanged<String>? onJumpRequirement;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final total = incoming.length + outgoing.length;

    return Container(
      key: ValueKey('flow-req-deps:$requirementId'),
      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 7 * k),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 5 * k,
        children: [
          Row(
            spacing: 5 * k,
            children: [
              TapIconView(TapIcon.workflow, size: 12.5 * k, color: c.mutedFg),
              Text(
                '依赖关系（$total）',
                style: TapText.sans(11.2, weight: FontWeight.w600, color: c.fg2),
              ),
            ],
          ),
          if (incoming.isNotEmpty) ...[
            Text(
              '本需求在等（${incoming.length}）',
              style: TapText.sans(10.4, weight: FontWeight.w600, color: c.mutedFg),
            ),
            for (var i = 0; i < incoming.length; i++)
              _DependencyLine(
                snapshot: snapshot,
                dep: incoming[i],
                fallbackKey: 'in-$i',
                requirementId: requirementId,
                isIncoming: true,
                actionsDisabled: actionsDisabled,
                onOpenNode: onOpenNode,
                onOpenWait: onOpenWait,
                onJumpRequirement: onJumpRequirement,
              ),
          ],
          if (outgoing.isNotEmpty) ...[
            if (incoming.isNotEmpty) SizedBox(height: 2 * k),
            Text(
              '在等本需求（${outgoing.length}）',
              style: TapText.sans(10.4, weight: FontWeight.w600, color: c.mutedFg),
            ),
            for (var i = 0; i < outgoing.length; i++)
              _DependencyLine(
                snapshot: snapshot,
                dep: outgoing[i],
                fallbackKey: 'out-$i',
                requirementId: requirementId,
                isIncoming: false,
                actionsDisabled: actionsDisabled,
                onOpenNode: onOpenNode,
                onOpenWait: onOpenWait,
                onJumpRequirement: onJumpRequirement,
              ),
          ],
        ],
      ),
    );
  }
}

/// 組合「對象 + 條件動詞」自然書面語：對象以英數字結尾時留一個空白（例如「T40 审查通过」），中文結尾直接相接（「S1 方案评审完成」）。
String _joinTargetWithWhen(String target, String whenLabel) {
  final sep = RegExp(r'[A-Za-z0-9]$').hasMatch(target) ? ' ' : '';
  return '$target$sep$whenLabel';
}

class _DependencyLine extends StatelessWidget {
  const _DependencyLine({
    required this.snapshot,
    required this.dep,
    required this.fallbackKey,
    required this.requirementId,
    required this.isIncoming,
    required this.actionsDisabled,
    this.onOpenNode,
    this.onOpenWait,
    this.onJumpRequirement,
  });

  final FlowSnapshot snapshot;
  final FlowDependency dep;
  final String fallbackKey;
  final String requirementId;
  final bool isIncoming;
  final bool actionsDisabled;
  final ValueChanged<String>? onOpenNode;
  final ValueChanged<String>? onOpenWait;
  final ValueChanged<String>? onJumpRequirement;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final depKey = dep.id.isNotEmpty ? dep.id : fallbackKey;
    final beforeInfo = flowDependencyEndInfo(
      snapshot,
      id: dep.before,
      anchor: dep.beforeAnchor,
      ref: dep.beforeRef,
      requirementId: dep.beforeRequirementId,
      state: dep.beforeState,
    );
    final afterInfo = flowDependencyEndInfo(
      snapshot,
      id: dep.after,
      anchor: dep.afterAnchor,
      ref: dep.afterRef,
      requirementId: dep.afterRequirementId,
    );
    final whenLabel = flowDependencyWhenLabel(dep.when);
    final selfDep = isFlowSelfDependency(snapshot, dep);
    final statusLabel = flowDependencyStatusLabel(dep.satisfied, beforeState: dep.beforeState, selfDependency: selfDep);
    final ok = !selfDep && dep.satisfied == true;
    final pending = !selfDep && dep.satisfied == false;
    // 未滿足依賴、前置已取消、不計入與關聯未知一律採中性色，不搶「待你决定」的琥珀色。
    final statusFg = ok ? c.success : (pending ? c.fg2 : c.mutedFg);
    final statusBg = ok ? mix(c.success, 0.12, c.bg) : c.muted;

    String displayEndText(FlowDependencyEndInfo info) {
      final crossReq = info.targetRequirementId != null && info.targetRequirementId != requirementId;
      final prefix = crossReq && !info.label.startsWith(info.targetRequirementId!)
          ? '${info.targetRequirementId!} · '
          : '';
      return '$prefix${info.label}';
    }

    final afterText = afterInfo.unknown ? '未知工作' : displayEndText(afterInfo);
    final beforeText = displayEndText(beforeInfo);
    final unknownPredPhrase = beforeInfo.unknown ? flowDependencyUnknownPredecessorPhrase(dep.when) : null;

    Widget endWidget(FlowDependencyEndInfo info, String text, {required bool isRemoteSide}) {
      final crossReq = info.targetRequirementId != null && info.targetRequirementId != requirementId;
      VoidCallback? tap;
      String? tapLabel;
      String? tapTarget;
      if (!actionsDisabled && !info.unknown && !info.outsideSnapshot) {
        if (info.anchorWaitId != null && onOpenWait != null) {
          tap = () => onOpenWait!(info.anchorWaitId!);
          tapLabel = '定位共同等待 $text';
          tapTarget = info.anchorWaitId;
        } else if (crossReq && onJumpRequirement != null) {
          tap = () => onJumpRequirement!(info.targetRequirementId!);
          tapLabel = '定位跨需求依赖 $text';
          tapTarget = info.targetRequirementId;
        } else if (isRemoteSide && info.anchorNodeId != null && onOpenNode != null) {
          tap = () => onOpenNode!(info.anchorNodeId!);
          tapLabel = '查看依赖节点 $text';
          tapTarget = info.anchorNodeId;
        }
      }
      final chip = Container(
        padding: EdgeInsets.symmetric(horizontal: 5.5 * k, vertical: 1.5 * k),
        decoration: BoxDecoration(
          color: c.muted,
          borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
          border: tap != null ? Border.all(color: c.border, width: k) : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 3 * k,
          children: [
            Flexible(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(10.6, weight: FontWeight.w500, color: info.unknown ? c.mutedFg : c.fg),
              ),
            ),
            if (tap != null) TapIconView(TapIcon.arrowUpRight, size: 10 * k, color: c.mutedFg),
          ],
        ),
      );
      if (tap == null) return ExcludeSemantics(child: chip);
      return TeamTap(
        key: ValueKey('flow-dep-jump:$depKey:${tapTarget ?? ''}'),
        label: tapLabel!,
        onTap: tap,
        radius: TapSizes.radiusXs * k,
        child: chip,
      );
    }

    // 整句讀屏標籤與畫面閱讀順序完全一致（等的一方在前，不寫「前置／后续」與「后解锁」）；
    // 前置無法讀取時改寫為通順整句（如「S2 安装测试 等待的决定已无法读取 · 关联未知」），避免出現「等待 关联未知 作出决定」。
    // 非互動文字排除重複朗讀，可點擊目標保留為獨立子按鈕節點。
    final sentenceLabel = selfDep
        ? (afterText == beforeText
              ? '$afterText 依赖两端是同一项工作 · $statusLabel'
              : '$afterText 与 $beforeText 依赖两端是同一项工作 · $statusLabel')
        : unknownPredPhrase != null
        ? '$afterText $unknownPredPhrase · $statusLabel'
        : '$afterText 等待 ${_joinTargetWithWhen(beforeText, whenLabel)} · $statusLabel';

    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: sentenceLabel,
      child: Wrap(
        key: ValueKey('flow-dep:$depKey'),
        spacing: 5 * k,
        runSpacing: 4 * k,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (selfDep) ...[
            endWidget(afterInfo, afterText, isRemoteSide: !isIncoming),
            if (beforeText != afterText) ...[
              ExcludeSemantics(
                child: Text('与', style: TapText.sans(10.6, color: c.mutedFg)),
              ),
              endWidget(beforeInfo, beforeText, isRemoteSide: isIncoming),
            ],
            ExcludeSemantics(
              child: Text('依赖两端是同一项工作', style: TapText.sans(10.6, color: c.mutedFg)),
            ),
          ] else if (unknownPredPhrase != null) ...[
            endWidget(afterInfo, afterText, isRemoteSide: !isIncoming),
            ExcludeSemantics(
              child: Text(unknownPredPhrase, style: TapText.sans(10.6, color: c.mutedFg)),
            ),
          ] else ...[
            endWidget(afterInfo, afterText, isRemoteSide: !isIncoming),
            ExcludeSemantics(
              child: Text('等待', style: TapText.sans(10.6, color: c.mutedFg)),
            ),
            endWidget(beforeInfo, beforeText, isRemoteSide: isIncoming),
            ExcludeSemantics(
              child: Text(whenLabel, style: TapText.sans(10.6, color: c.mutedFg)),
            ),
          ],
          ExcludeSemantics(
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 5.5 * k, vertical: 1.5 * k),
              decoration: BoxDecoration(color: statusBg, borderRadius: BorderRadius.circular(TapSizes.radiusXs * k)),
              child: Text(
                statusLabel,
                style: TapText.sans(10.4, weight: FontWeight.w600, color: statusFg),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 並行分支路徑區塊（一行一條分支，節點跨全快照查表，無顯式依賴用「·」分隔而不畫箭頭）。
class _BranchesSection extends StatelessWidget {
  const _BranchesSection({required this.snapshot, required this.branches, required this.explicitDeps, this.onOpenNode});

  final FlowSnapshot snapshot;
  final List<FlowBranch> branches;
  final bool explicitDeps;
  final ValueChanged<String>? onOpenNode;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    return Container(
      key: const ValueKey('flow-req-branches'),
      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 7 * k),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 5 * k,
        children: [
          Row(
            spacing: 5 * k,
            children: [
              TapIconView(TapIcon.gitBranch, size: 12.5 * k, color: c.mutedFg),
              Text(
                '并行分支（${branches.length}）',
                style: TapText.sans(11.2, weight: FontWeight.w600, color: c.fg2),
              ),
            ],
          ),
          for (var i = 0; i < branches.length; i++)
            _BranchLine(
              snapshot: snapshot,
              index: i,
              branch: branches[i],
              explicitDeps: explicitDeps,
              onOpenNode: onOpenNode,
            ),
        ],
      ),
    );
  }
}

class _BranchLine extends StatelessWidget {
  const _BranchLine({
    required this.snapshot,
    required this.index,
    required this.branch,
    required this.explicitDeps,
    this.onOpenNode,
  });

  final FlowSnapshot snapshot;
  final int index;
  final FlowBranch branch;
  final bool explicitDeps;
  final ValueChanged<String>? onOpenNode;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    // 優先取 path；若 path 空則回退 root／tip，並一律照整份快照查表（不在快照則明確標「不在当前快照」）。
    final ids = branch.path.isNotEmpty
        ? branch.path
        : [if (branch.root.isNotEmpty) branch.root, if (branch.tip.isNotEmpty && branch.tip != branch.root) branch.tip];
    final stateLabel = flowBranchStateLabel(branch.state);
    final stateColor = switch (branch.state) {
      'passed' => c.success,
      'rework' => c.fg2,
      _ => c.mutedFg,
    };
    final sep = explicitDeps ? '→' : '·';
    final tipInfo = branch.tip.isNotEmpty ? flowResolveNodeLabel(snapshot, branch.tip) : null;

    return Wrap(
      key: ValueKey('flow-branch:${branch.tip.isNotEmpty ? branch.tip : index}'),
      spacing: 5 * k,
      runSpacing: 4 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          '分支 ${index + 1}',
          style: TapText.sans(10.8, weight: FontWeight.w600, color: c.mutedFg),
        ),
        if (branch.round != null && branch.round! >= 2) _MutedTag(text: '第 ${branch.round} 轮'),
        for (var j = 0; j < ids.length; j++) ...[
          if (j > 0) Text(sep, style: TapText.sans(10.8, color: c.mutedFg)),
          _BranchNodeChip(snapshot: snapshot, nodeId: ids[j], onOpenNode: onOpenNode),
        ],
        if (ids.isEmpty && tipInfo != null)
          _BranchNodeChip(snapshot: snapshot, nodeId: branch.tip, onOpenNode: onOpenNode),
        Container(
          padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 1.5 * k),
          decoration: BoxDecoration(
            color: branch.state == 'passed' ? mix(c.success, 0.12, c.bg) : c.muted,
            borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
          ),
          child: Text(
            stateLabel,
            style: TapText.sans(10.4, weight: FontWeight.w600, color: stateColor),
          ),
        ),
      ],
    );
  }
}

class _BranchNodeChip extends StatelessWidget {
  const _BranchNodeChip({required this.snapshot, required this.nodeId, this.onOpenNode});

  final FlowSnapshot snapshot;
  final String nodeId;
  final ValueChanged<String>? onOpenNode;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final info = flowResolveNodeLabel(snapshot, nodeId);
    final node = info.node;
    final visual = node != null
        ? _stageVisual(c, node.state, waitingOnUser: flowNodeWaitingOnUser(node))
        : (icon: TapIcon.circleDashed, fg: c.mutedFg, bg: const Color(0x00000000), border: null, tinted: false);
    final ownerName = node?.owner?.name;
    final text = ownerName != null && ownerName.isNotEmpty ? '${info.shortLabel}（$ownerName）' : info.shortLabel;
    final body = Container(
      padding: EdgeInsets.symmetric(horizontal: 5.5 * k, vertical: 2 * k),
      decoration: BoxDecoration(
        color: visual.tinted ? visual.bg : c.muted,
        borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 3 * k,
        children: [
          if (visual.icon != null) TapIconView(visual.icon!, size: 10.5 * k, color: visual.fg),
          Text(
            text,
            style: TapText.sans(10.6, weight: FontWeight.w500, color: visual.tinted ? visual.fg : c.fg),
          ),
          if (info.inSnapshot && onOpenNode != null) TapIconView(TapIcon.arrowUpRight, size: 10 * k, color: c.mutedFg),
        ],
      ),
    );
    if (!info.inSnapshot || onOpenNode == null) return body;
    return TeamTap(
      label: '定位分支节点 ${info.label}',
      onTap: () => onOpenNode!(nodeId),
      radius: TapSizes.radiusXs * k,
      child: body,
    );
  }
}

class _BatchGroupSection extends StatelessWidget {
  const _BatchGroupSection({
    required this.snapshot,
    required this.group,
    required this.requirementId,
    required this.explicitDeps,
    required this.actionsDisabled,
    this.nodeKeyFor,
    this.highlightedNodeId,
    this.onOpenNode,
    this.onOpenWait,
    this.onLocateWait,
    this.onLocate,
    this.onOpenMember,
    this.onJumpRequirement,
  });

  final FlowSnapshot snapshot;
  final FlowBatchGroup group;
  final String requirementId;
  final bool explicitDeps;
  final bool actionsDisabled;
  final GlobalKey Function(String nodeId)? nodeKeyFor;
  final String? highlightedNodeId;
  final ValueChanged<String>? onOpenNode;
  final ValueChanged<String>? onOpenWait;
  final ValueChanged<FlowWait>? onLocateWait;
  final void Function(String sessionId, int? seq)? onLocate;
  final ValueChanged<String>? onOpenMember;
  final ValueChanged<String>? onJumpRequirement;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4 * k,
      children: [
        Row(
          spacing: 5 * k,
          children: [
            TapIconView(
              group.batch?.current == true
                  ? TapIcon.layers
                  : group.label == '计划步骤'
                  ? TapIcon.listChecks
                  : TapIcon.gitBranch,
              size: 12.5 * k,
              color: group.batch?.current == true ? c.brand : c.mutedFg,
            ),
            Expanded(
              child: Text(
                group.label,
                style: TapText.sans(11.2, weight: FontWeight.w600, color: group.batch?.current == true ? c.fg : c.fg2),
              ),
            ),
          ],
        ),
        Container(
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            border: Border.all(color: c.border, width: k),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < group.nodes.length; i++)
                KeyedSubtree(
                  key: nodeKeyFor?.call(group.nodes[i].id),
                  child: FlowNodeCard(
                    snapshot: snapshot,
                    node: group.nodes[i],
                    requirementId: requirementId,
                    explicitDeps: explicitDeps,
                    actionsDisabled: actionsDisabled,
                    highlighted: highlightedNodeId == group.nodes[i].id,
                    inList: true,
                    isLast: i == group.nodes.length - 1,
                    onOpenNode: onOpenNode,
                    onOpenWait: onOpenWait,
                    onLocateWait: onLocateWait,
                    onLocate: onLocate,
                    onOpenMember: onOpenMember,
                    onJumpRequirement: onJumpRequirement,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 單個流程節點明細列（展開需求內採緊湊明細列，未歸屬任務同樣複用，支援 task／review／verify／merge／step）。
class FlowNodeCard extends StatelessWidget {
  const FlowNodeCard({
    super.key,
    required this.snapshot,
    required this.node,
    required this.explicitDeps,
    this.requirementId,
    this.actionsDisabled = false,
    this.highlighted = false,
    this.inList = false,
    this.isLast = true,
    this.onOpenNode,
    this.onOpenWait,
    this.onLocateWait,
    this.onLocate,
    this.onOpenMember,
    this.onJumpRequirement,
  });

  final FlowSnapshot snapshot;
  final FlowNode node;
  final bool explicitDeps;
  final String? requirementId;
  final bool actionsDisabled;
  final bool highlighted;
  final bool inList;
  final bool isLast;
  final ValueChanged<String>? onOpenNode;
  final ValueChanged<String>? onOpenWait;
  final ValueChanged<FlowWait>? onLocateWait;
  final void Function(String sessionId, int? seq)? onLocate;
  final ValueChanged<String>? onOpenMember;
  final ValueChanged<String>? onJumpRequirement;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final visual = _stageVisual(c, node.state, waitingOnUser: flowNodeWaitingOnUser(node));
    final baseStageLabel = (node.stage == FlowStageKey.other && node.stageSource == 'notRecorded')
        ? '未标阶段'
        : flowStageTitle(node.stage, derived: snapshot.capabilities.stagesDerived);
    final customStageName = node.stageSource == 'explicit' ? node.stageName?.trim() : null;
    final stageLabel = (customStageName != null && customStageName.isNotEmpty)
        ? (customStageName == baseStageLabel ? customStageName : '$baseStageLabel · $customStageName')
        : baseStageLabel;
    final stateLabel = flowNodeStateLabel(node);
    final reasonLabel = flowStateReasonLabel(node.stateReason);
    final reworkText = flowReworkSummary(node);
    final reviewTarget = flowReviewTargetInfo(snapshot, node);
    final owner = node.owner;
    final ownerAgent = owner?.agent ?? snapshot.memberById(owner?.memberId)?.agent;
    final sameAnchorDeps = explicitDeps ? sameAnchorDependenciesFor(snapshot, node.id) : const <FlowDependency>[];
    final incoming = explicitDeps ? incomingDependenciesFor(snapshot, node.id) : const <FlowDependency>[];
    final outgoing = explicitDeps ? outgoingDependenciesFor(snapshot, node.id) : const <FlowDependency>[];
    final codeBadge = node.isStep ? node.stepId : node.taskCode;
    final stepLinkedTask = node.isStep && node.taskCode != null && node.taskCode!.isNotEmpty ? node.taskCode! : null;
    final verifyRoundTag =
        (node.kind == 'verify' && node.match == 'batchRound' && node.round != null && node.round! > 0)
        ? '第 ${node.round} 轮'
        : null;

    final hasMeta =
        (owner != null && owner.name.isNotEmpty) ||
        stepLinkedTask != null ||
        reviewTarget != null ||
        reworkText != null ||
        verifyRoundTag != null ||
        (reasonLabel.isNotEmpty && node.state != 'running' && !stateLabel.contains(reasonLabel)) ||
        (node.commit != null && node.commit!.isNotEmpty) ||
        (node.mergedCommit != null && node.mergedCommit!.isNotEmpty) ||
        (node.review != null && node.review!.verdict.isNotEmpty) ||
        (node.kind == 'review' && node.reviewCounts != null && node.reviewCounts!.hasAny) ||
        node.hasBatchRequirementMismatch;

    final body = Container(
      key: ValueKey('flow-node:${node.id}'),
      padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 6 * k),
      decoration: inList
          ? BoxDecoration(
              color: highlighted ? mix(c.brand, 0.10, c.surface) : null,
              border: Border(
                left: highlighted ? BorderSide(color: c.brand, width: 2.5 * k) : BorderSide.none,
                bottom: isLast ? BorderSide.none : BorderSide(color: c.border, width: k),
              ),
            )
          : BoxDecoration(
              color: highlighted ? mix(c.brand, 0.10, c.surface) : c.surface,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              border: Border.all(
                color: highlighted
                    ? mix(c.brand, 0.55, c.border)
                    : (visual.tinted && visual.border != null ? visual.border! : c.border),
                width: highlighted ? 1.5 * k : k,
              ),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4 * k,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: 6 * k,
            children: [
              _MutedTag(text: stageLabel),
              if (codeBadge != null && codeBadge.isNotEmpty)
                Text(
                  codeBadge,
                  style: TapText.mono(10.8, weight: FontWeight.w600, color: c.fg2),
                ),
              Expanded(
                child: Text(
                  node.displayTitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(11.8, weight: FontWeight.w600, color: c.fg),
                ),
              ),
              Container(
                padding: EdgeInsets.symmetric(horizontal: visual.tinted ? 6 * k : 3 * k, vertical: 1.5 * k),
                decoration: visual.tinted
                    ? BoxDecoration(color: visual.bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill))
                    : null,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 3.5 * k,
                  children: [
                    if (visual.icon != null) TapIconView(visual.icon!, size: 10.5 * k, color: visual.fg),
                    Text(
                      stateLabel,
                      style: TapText.sans(10.6, weight: FontWeight.w600, color: visual.fg),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (hasMeta)
            Wrap(
              spacing: 6 * k,
              runSpacing: 4 * k,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (owner != null && owner.name.isNotEmpty)
                  _OwnerChip(
                    owner: owner,
                    agent: ownerAgent,
                    onTap: (onOpenMember != null && owner.memberId.isNotEmpty)
                        ? () => onOpenMember!(owner.memberId)
                        : null,
                  ),
                if (stepLinkedTask != null)
                  _NotePill(
                    text: '关联任务 $stepLinkedTask',
                    semanticsLabel: '定位关联任务 $stepLinkedTask',
                    onTap:
                        (!actionsDisabled && node.taskNode != null && node.taskNode!.isNotEmpty && onOpenNode != null)
                        ? () => onOpenNode!(node.taskNode!)
                        : null,
                  ),
                if (reviewTarget != null)
                  _NotePill(
                    key: ValueKey('flow-node-review-target:${node.id}'),
                    text: reviewTarget.label,
                    semanticsLabel: reviewTarget.targetNodeId != null
                        ? '定位被审任务 ${reviewTarget.code ?? reviewTarget.label}'
                        : reviewTarget.label,
                    onTap: (!actionsDisabled && reviewTarget.targetNodeId != null && onOpenNode != null)
                        ? () => onOpenNode!(reviewTarget.targetNodeId!)
                        : null,
                  ),
                if (reworkText != null)
                  _NotePill(
                    text: reworkText,
                    semanticsLabel: '定位返工来源 $reworkText',
                    onTap: (node.reworkOf != null && node.reworkOf!.isNotEmpty && onOpenNode != null)
                        ? () => onOpenNode!(node.reworkOf!)
                        : null,
                  ),
                if (verifyRoundTag != null) _MutedTag(text: verifyRoundTag),
                if (reasonLabel.isNotEmpty && node.state != 'running' && !stateLabel.contains(reasonLabel))
                  _MutedTag(text: reasonLabel),
                if (node.commit != null && node.commit!.isNotEmpty) _MutedTag(text: '提交 ${node.commit!}', mono: true),
                if (node.mergedCommit != null && node.mergedCommit!.isNotEmpty)
                  _MutedTag(text: '合入 ${node.mergedCommit!}', mono: true),
                if (node.review != null && node.review!.verdict.isNotEmpty)
                  _MutedTag(text: node.review!.verdict == 'pass' ? '审查通过' : '审查要求修改'),
                if (node.kind == 'review' && node.reviewCounts != null && node.reviewCounts!.hasAny)
                  _MutedTag(
                    text:
                        '必修 ${node.reviewCounts!.must} / 应修 ${node.reviewCounts!.should} / 可选 ${node.reviewCounts!.optional}',
                  ),
                if (node.hasBatchRequirementMismatch) const _NotePill(text: '所属批次与任务需求不一致'),
              ],
            ),
          if (node.waitReason != null && node.waitReason!.isNotEmpty)
            Text(node.waitReason!, style: TapText.sans(11.0, color: c.mutedFg)),
          if (node.failedTests.isNotEmpty)
            Text(
              '失败项：${node.failedTests.take(3).join('、')}'
              '${node.failedTests.length > 3 ? ' 等 ${node.failedTests.length} 项' : ''}',
              style: TapText.sans(11.0, color: c.destructive),
            ),
          if (explicitDeps && (sameAnchorDeps.isNotEmpty || incoming.isNotEmpty || outgoing.isNotEmpty))
            Wrap(
              spacing: 5 * k,
              runSpacing: 4 * k,
              children: [
                for (var i = 0; i < sameAnchorDeps.length; i++)
                  _SelfDepBadge(
                    key: ValueKey(
                      'flow-node-self-dep:${node.id}:${sameAnchorDeps[i].id.isNotEmpty ? sameAnchorDeps[i].id : 'idx-$i'}',
                    ),
                    snapshot: snapshot,
                    dep: sameAnchorDeps[i],
                  ),
                for (final dep in incoming)
                  _buildDepBadge(
                    snapshot: snapshot,
                    isIncoming: true,
                    localStepLabel: _localStepShortLabel(
                      snapshot,
                      nodeId: node.id,
                      endId: dep.after,
                      endRef: dep.afterRef,
                    ),
                    dep: dep,
                    info: flowDependencyEndInfo(
                      snapshot,
                      id: dep.before,
                      anchor: dep.beforeAnchor,
                      ref: dep.beforeRef,
                      requirementId: dep.beforeRequirementId,
                      state: dep.beforeState,
                    ),
                    currentReqId: requirementId ?? node.requirementId,
                    actionsDisabled: actionsDisabled,
                    onOpenNode: onOpenNode,
                    onOpenWait: onOpenWait,
                    onJumpRequirement: onJumpRequirement,
                  ),
                for (final dep in outgoing)
                  _buildDepBadge(
                    snapshot: snapshot,
                    isIncoming: false,
                    localStepLabel: _localStepShortLabel(
                      snapshot,
                      nodeId: node.id,
                      endId: dep.before,
                      endRef: dep.beforeRef,
                    ),
                    dep: dep,
                    info: flowDependencyEndInfo(
                      snapshot,
                      id: dep.after,
                      anchor: dep.afterAnchor,
                      ref: dep.afterRef,
                      requirementId: dep.afterRequirementId,
                    ),
                    currentReqId: requirementId ?? node.requirementId,
                    actionsDisabled: actionsDisabled,
                    onOpenNode: onOpenNode,
                    onOpenWait: onOpenWait,
                    onJumpRequirement: onJumpRequirement,
                  ),
              ],
            ),
          if (node.waitIds.isNotEmpty)
            Wrap(
              spacing: 5 * k,
              runSpacing: 4 * k,
              children: [
                for (final wid in node.waitIds)
                  _NodeWaitChip(
                    wait: snapshot.waitById(wid),
                    waitId: wid,
                    blockedReasons: snapshot.capabilities.blockedReasons,
                    actionsDisabled: actionsDisabled,
                    onOpenWait: onOpenWait,
                    onLocateWait: onLocateWait,
                  ),
              ],
            ),
        ],
      ),
    );

    if (onOpenNode == null) return body;
    return TeamTap(
      label: '查看节点 ${node.displayTitle}（$stateLabel）',
      onTap: () => onOpenNode!(node.id),
      radius: inList ? 0 : TapSizes.radiusSm * k,
      excludeSemantics: false,
      child: body,
    );
  }
}

/// 當依賴一端是接到任務的步驟（`beforeAnchor`／`afterAnchor` 落在本任務上，而 `before`／`after` 是步驟）時，
/// 仍照協議第 15 節在節點提示句裡保留步驟簡稱，否則回傳 null。
String? _localStepShortLabel(FlowSnapshot snapshot, {required String nodeId, String? endId, String? endRef}) {
  if (endId == nodeId) return null;
  if (endId != null && endId.isNotEmpty) {
    return flowResolveNodeLabel(snapshot, endId).shortLabel;
  }
  if (endRef != null && endRef.isNotEmpty) {
    if (endRef.startsWith('step:')) return endRef.substring('step:'.length);
    if (endRef.startsWith('task:')) return endRef.substring('task:'.length);
    return endRef;
  }
  return null;
}

Widget _buildDepBadge({
  required FlowSnapshot snapshot,
  required bool isIncoming,
  required String? localStepLabel,
  required FlowDependency dep,
  required FlowDependencyEndInfo info,
  required String? currentReqId,
  required bool actionsDisabled,
  ValueChanged<String>? onOpenNode,
  ValueChanged<String>? onOpenWait,
  ValueChanged<String>? onJumpRequirement,
}) {
  final crossReq = info.targetRequirementId != null && info.targetRequirementId != currentReqId;
  final target = crossReq && !info.label.startsWith(info.targetRequirementId!)
      ? '${info.targetRequirementId!} · ${info.label}'
      : info.label;
  final whenLabel = flowDependencyWhenLabel(dep.when);
  final statusLabel = flowDependencyStatusLabel(dep.satisfied, beforeState: dep.beforeState);
  // 節點卡片小標籤統一採「等的一方在前」自然句型：
  // - 本節點在等別人：「等待 S1 方案评审完成 · 已满足」或「S8 等待 T47 完成 · 未满足」（前置無法讀取時改為通順整句）；
  // - 別人在等本節點：「S9 弱网回归 等待 S8 完成 · 未满足」或「T46 首轮开发 等待此项完成 · 已满足」。
  final sentence = isIncoming
      ? (info.unknown
            ? '${localStepLabel != null ? '$localStepLabel ' : ''}${flowDependencyUnknownPredecessorPhrase(dep.when)} · $statusLabel'
            : '${localStepLabel != null ? '$localStepLabel ' : ''}等待 ${_joinTargetWithWhen(target, whenLabel)} · $statusLabel')
      : '${info.unknown ? '未知工作' : target} 等待 ${_joinTargetWithWhen(localStepLabel ?? '此项', whenLabel)} · $statusLabel';
  VoidCallback? onTap;
  if (!actionsDisabled && !info.unknown && !info.outsideSnapshot) {
    if (info.anchorWaitId != null && onOpenWait != null) {
      onTap = () => onOpenWait(info.anchorWaitId!);
    } else if (crossReq && onJumpRequirement != null) {
      onTap = () => onJumpRequirement(info.targetRequirementId!);
    } else if (info.anchorNodeId != null && onOpenNode != null) {
      onTap = () => onOpenNode(info.anchorNodeId!);
    }
  }
  return _DepBadge(sentence: sentence, satisfied: dep.satisfied, onTap: onTap);
}

class _SelfDepBadge extends StatelessWidget {
  const _SelfDepBadge({super.key, required this.snapshot, required this.dep});

  final FlowSnapshot snapshot;
  final FlowDependency dep;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final beforeInfo = flowDependencyEndInfo(
      snapshot,
      id: dep.before,
      anchor: dep.beforeAnchor,
      ref: dep.beforeRef,
      requirementId: dep.beforeRequirementId,
    );
    final afterInfo = flowDependencyEndInfo(
      snapshot,
      id: dep.after,
      anchor: dep.afterAnchor,
      ref: dep.afterRef,
      requirementId: dep.afterRequirementId,
    );
    final pair = beforeInfo.label != afterInfo.label ? '${afterInfo.label} 与 ${beforeInfo.label}' : '';
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
      decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
      child: Text(
        pair.isEmpty ? '依赖两端是同一项工作 · 不计入' : '$pair 依赖两端是同一项工作 · 不计入',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TapText.sans(10.6, color: c.mutedFg),
      ),
    );
  }
}

class _OwnerChip extends StatelessWidget {
  const _OwnerChip({required this.owner, this.agent, this.onTap});

  final FlowOwner owner;
  final String? agent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final inner = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4 * k,
      children: [
        if (agent != null && agent!.isNotEmpty) AgentIcon(agent!, size: 12.5 * k),
        Text(
          owner.name,
          style: TapText.sans(11.0, weight: FontWeight.w500, color: c.fg2),
        ),
      ],
    );
    if (onTap == null) return inner;
    return TeamTap(
      label: '成员 ${owner.name}',
      onTap: onTap,
      radius: TapSizes.radiusSm * k,
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 1.5 * k),
        child: inner,
      ),
    );
  }
}

class _DepBadge extends StatelessWidget {
  const _DepBadge({required this.sentence, this.satisfied, this.onTap});

  final String sentence;
  final bool? satisfied;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final ok = satisfied == true;
    final pending = satisfied == false;
    // 未滿足依賴、前置已取消與關聯未知不是「等你決定」，使用中性說明灰而非琥珀色。
    final fg = ok ? c.success : (pending ? c.fg2 : c.mutedFg);
    final body = Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
      decoration: BoxDecoration(
        color: ok ? mix(c.success, 0.12, c.bg) : c.muted,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: onTap != null ? Border.all(color: c.border, width: k) : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 3 * k,
        children: [
          Flexible(
            child: Text(
              sentence,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(10.6, color: fg),
            ),
          ),
          if (onTap != null) TapIconView(TapIcon.arrowUpRight, size: 10 * k, color: fg),
        ],
      ),
    );
    if (onTap == null) return body;
    return TeamTap(label: '定位 $sentence', onTap: onTap, radius: TapSizes.radiusSm * k, child: body);
  }
}

class _NodeWaitChip extends StatelessWidget {
  const _NodeWaitChip({
    required this.waitId,
    this.wait,
    this.blockedReasons = false,
    this.actionsDisabled = false,
    this.onOpenWait,
    this.onLocateWait,
  });

  final String waitId;
  final FlowWait? wait;
  final bool blockedReasons;
  final bool actionsDisabled;
  final ValueChanged<String>? onOpenWait;
  final ValueChanged<FlowWait>? onLocateWait;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final w = wait;
    final head = w?.displayLabelAt(blockedReasons: blockedReasons);
    final label = w != null ? '$head${w.reason.isNotEmpty ? ' · ${w.reason}' : ''}' : '等待 $waitId';
    // 區分「等你決定（琥珀）」「任务受阻（危險紅）」「一般看守異常（說明灰）」。
    final bool isUserPending = w?.userPending == true;
    final bool isBlocked = !isUserPending && w?.kind == 'blocked';
    final (icon, fg, bg, border) = isUserPending
        ? (TapIcon.bellRing, c.warning, c.warningSoft, mix(c.warning, 0.40, c.border))
        : isBlocked
        ? (TapIcon.circleStop, c.destructive, mix(c.destructive, 0.12, c.bg), mix(c.destructive, 0.35, c.border))
        : (TapIcon.circleAlert, c.fg2, c.muted, c.border);

    VoidCallback? tap;
    if (!actionsDisabled) {
      if (onOpenWait != null) {
        tap = () => onOpenWait!(waitId);
      } else if (w != null && onLocateWait != null && (w.action != null || w.sourceNodeId != null)) {
        tap = () => onLocateWait!(w);
      }
    }

    final pill = Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: (isUserPending || isBlocked) ? Border.all(color: border, width: k) : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * k,
        children: [
          TapIconView(icon, size: 10.5 * k, color: fg),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(10.6, weight: FontWeight.w500, color: fg),
            ),
          ),
        ],
      ),
    );
    if (tap == null) return pill;
    return TeamTap(label: '查看等待 $label', onTap: tap, radius: TapSizes.radiusSm * k, child: pill);
  }
}

class _ReqIdPill extends StatelessWidget {
  const _ReqIdPill({required this.id});

  final String id;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 1 * k),
      decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusXs * k)),
      child: Text(
        id,
        style: TapText.mono(10.6, weight: FontWeight.w600, color: c.fg2),
      ),
    );
  }
}

class _AttentionBadge extends StatelessWidget {
  const _AttentionBadge({required this.attention});

  final String attention;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    // 琥珀僅給 userPending；failed 與 blocked 用危險色；running 用品牌色；settled 用成功綠；其餘說明灰。
    final (icon, fg, bg) = switch (attention) {
      'userPending' => (TapIcon.bellRing, c.warning, c.warningSoft),
      'failed' => (TapIcon.circleX, c.destructive, mix(c.destructive, 0.14, c.bg)),
      'blocked' => (TapIcon.circleStop, c.destructive, mix(c.destructive, 0.14, c.bg)),
      'running' => (TapIcon.play, c.brand, c.brandSoft),
      'queued' => (TapIcon.clock, c.mutedFg, c.muted),
      'settled' => (TapIcon.circleCheck, c.success, mix(c.success, 0.12, c.bg)),
      _ => (TapIcon.circleDashed, c.mutedFg, c.muted),
    };
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1.5 * k),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 3 * k,
        children: [
          TapIconView(icon, size: 10 * k, color: fg),
          Text(
            flowAttentionLabel(attention),
            style: TapText.sans(10.4, weight: FontWeight.w600, color: fg),
          ),
        ],
      ),
    );
  }
}

class _MutedTag extends StatelessWidget {
  const _MutedTag({required this.text, this.mono = false});

  final String text;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1.5 * k),
      decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusXs * k)),
      child: Text(
        text,
        style: mono ? TapText.mono(10.4, color: c.mutedFg) : TapText.sans(10.4, color: c.mutedFg),
      ),
    );
  }
}

/// 返工來源、下一步、關聯任務與批次不一致等說明膠囊（使用說明灰而非琥珀色）。
class _NotePill extends StatelessWidget {
  const _NotePill({super.key, required this.text, this.semanticsLabel, this.onTap});

  final String text;
  final String? semanticsLabel;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final body = Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1.5 * k),
      decoration: BoxDecoration(
        color: c.muted,
        borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
        border: onTap != null ? Border.all(color: c.border, width: k) : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 3 * k,
        children: [
          Text(
            text,
            style: TapText.sans(10.4, weight: FontWeight.w500, color: c.fg2),
          ),
          if (onTap != null) TapIconView(TapIcon.arrowUpRight, size: 10 * k, color: c.mutedFg),
        ],
      ),
    );
    if (onTap == null) return body;
    return TeamTap(label: semanticsLabel ?? '定位 $text', onTap: onTap, radius: TapSizes.radiusXs * k, child: body);
  }
}

/// 需求完成與交付四項獨立狀態區塊（協議第 21 節，僅 `capabilities.deliveryRecords` 為真時顯示）：
/// 把任務完成、合入、需求關閉、交付四件事分開呈現，已合入或已完成但沒有交付記錄時寫「未记录交付」。
class FlowMilestonesSection extends StatelessWidget {
  const FlowMilestonesSection({
    super.key,
    required this.requirementId,
    required this.milestones,
    required this.deliveries,
    this.compact = false,
  });

  final String requirementId;
  final FlowMilestones milestones;
  final List<FlowDelivery> deliveries;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    final items = <({String title, String value, bool positive, bool subtle})>[
      (
        title: '任务完成',
        value: flowMilestoneTasksText(milestones.tasks),
        positive: milestones.tasks.state == 'done',
        subtle: milestones.tasks.state == 'none',
      ),
      (
        title: '合入',
        value: flowMilestoneMergedText(milestones.merged),
        positive: milestones.merged.state == 'done',
        subtle:
            milestones.merged.state == 'notStarted' ||
            milestones.merged.state == 'notRecorded' ||
            milestones.merged.state == 'none',
      ),
      (
        title: '需求关闭',
        value: flowMilestoneClosedText(milestones.closed),
        positive: milestones.closed.state == 'done',
        subtle: milestones.closed.state == 'cancelled',
      ),
      (
        title: '交付',
        value: flowMilestoneDeliveredText(milestones.delivered),
        positive: milestones.delivered.state == 'recorded',
        subtle: milestones.delivered.state == 'notStarted' || milestones.delivered.state == 'notApplicable',
      ),
    ];

    return Container(
      key: ValueKey('flow-req-milestones:$requirementId'),
      padding: EdgeInsets.symmetric(horizontal: (compact ? 7 : 8) * k, vertical: (compact ? 5.5 : 7) * k),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: (compact ? 4.5 : 5.5) * k,
        children: [
          if (!compact)
            Row(
              spacing: 5 * k,
              children: [
                TapIconView(TapIcon.clipboardCheck, size: 12.5 * k, color: c.mutedFg),
                Text(
                  '完成与交付',
                  style: TapText.sans(11.2, weight: FontWeight.w600, color: c.fg2),
                ),
              ],
            ),
          Wrap(
            spacing: 6 * k,
            runSpacing: 5 * k,
            children: [
              for (final item in items)
                Container(
                  padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2.5 * k),
                  decoration: BoxDecoration(
                    color: item.positive ? mix(c.success, 0.10, c.bg) : c.muted,
                    borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4 * k,
                    children: [
                      Text('${item.title}：', style: TapText.sans(10.4, color: c.mutedFg)),
                      Text(
                        item.value,
                        style: TapText.sans(
                          10.4,
                          weight: item.positive ? FontWeight.w600 : FontWeight.w500,
                          color: item.positive
                              ? c.success
                              : item.subtle
                              ? c.mutedFg
                              : c.fg2,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
          if (deliveries.isNotEmpty) ...[
            for (final d in deliveries)
              Container(
                key: ValueKey('flow-delivery:${d.id}'),
                padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 3.5 * k),
                decoration: BoxDecoration(
                  color: mix(c.muted, 0.45, c.bg),
                  borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                ),
                child: Wrap(
                  spacing: 6 * k,
                  runSpacing: 3 * k,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      d.id,
                      style: TapText.mono(10.6, weight: FontWeight.w600, color: c.fg2),
                    ),
                    _MutedTag(text: flowDeliveryKindLabel(d.kind)),
                    Text(
                      d.ref,
                      style: TapText.mono(10.6, weight: FontWeight.w500, color: c.fg),
                    ),
                    if (d.batchId != null && d.batchId!.isNotEmpty) _MutedTag(text: '批次 ${d.batchId!}'),
                    if (d.note != null && d.note!.trim().isNotEmpty)
                      Text(d.note!.trim(), style: TapText.sans(10.6, color: c.mutedFg)),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// 批次歷史驗證區塊（協議第 8.4、20 節）：只呈現不算入本輪通過、失敗的歷史記錄，視覺維持中性避免誤判為本輪異常。
class _VerifyHistorySection extends StatelessWidget {
  const _VerifyHistorySection({required this.requirementId, required this.entries});

  final String requirementId;
  final List<({String batchId, FlowBatchVerifyHistoryItem item})> entries;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    return Container(
      key: ValueKey('flow-req-verify-history:$requirementId'),
      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 7 * k),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 5 * k,
        children: [
          Wrap(
            spacing: 6 * k,
            runSpacing: 4 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 5 * k,
                children: [
                  TapIconView(TapIcon.history, size: 12.5 * k, color: c.mutedFg),
                  Text(
                    '历史验证（${entries.length}）',
                    style: TapText.sans(11.2, weight: FontWeight.w600, color: c.fg2),
                  ),
                ],
              ),
              const _MutedTag(text: '历史 · 不计入本轮通过或失败'),
            ],
          ),
          for (final entry in entries)
            () {
              final item = entry.item;
              final roundText = (item.round != null && item.round! > 0) ? '第 ${item.round} 轮' : '历史轮次';
              final shortSnap = (item.snapshot != null && item.snapshot!.isNotEmpty)
                  ? (item.snapshot!.length > 7 ? item.snapshot!.substring(0, 7) : item.snapshot!)
                  : null;
              return Container(
                key: ValueKey('flow-verify-history:${entry.batchId}:${item.jobId}'),
                padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 3.5 * k),
                decoration: BoxDecoration(
                  color: mix(c.muted, 0.45, c.bg),
                  borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                ),
                child: Wrap(
                  spacing: 6 * k,
                  runSpacing: 3 * k,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    const _MutedTag(text: '历史'),
                    Text('${entry.batchId} · $roundText', style: TapText.mono(10.4, color: c.mutedFg)),
                    Text(
                      item.name,
                      style: TapText.sans(10.8, weight: FontWeight.w500, color: c.fg2),
                    ),
                    _MutedTag(text: flowVerifyStatusLabel(item.status)),
                    if (shortSnap != null) _MutedTag(text: shortSnap, mono: true),
                  ],
                ),
              );
            }(),
        ],
      ),
    );
  }
}

/// 階段與節點色彩規則：
/// - 只有「待你决定／等你回應（琥珀）」「失败／受阻（危險色）」「执行中（品牌色）」有薄染底色；
/// - 其餘狀態去框，以清楚圖示＋語意字色呈現。
({TapIcon? icon, Color fg, Color bg, Color? border, bool tinted}) _stageVisual(
  TapColors c,
  String state, {
  bool waitingOnUser = false,
}) => switch (state) {
  'running' => (icon: TapIcon.play, fg: c.brand, bg: c.brandSoft, border: mix(c.brand, 0.30, c.border), tinted: true),
  'waiting' when waitingOnUser => (
    icon: TapIcon.bellRing,
    fg: c.warning,
    bg: c.warningSoft,
    border: mix(c.warning, 0.40, c.border),
    tinted: true,
  ),
  'failed' => (
    icon: TapIcon.circleX,
    fg: c.destructive,
    bg: mix(c.destructive, 0.12, c.bg),
    border: mix(c.destructive, 0.38, c.border),
    tinted: true,
  ),
  'blocked' => (
    icon: TapIcon.circleStop,
    fg: c.destructive,
    bg: mix(c.destructive, 0.12, c.bg),
    border: mix(c.destructive, 0.38, c.border),
    tinted: true,
  ),
  'done' ||
  'passed' => (icon: TapIcon.circleCheck, fg: c.success, bg: const Color(0x00000000), border: null, tinted: false),
  'partial' => (icon: TapIcon.circleDot, fg: c.brand, bg: const Color(0x00000000), border: null, tinted: false),
  'planned' => (icon: TapIcon.circleDashed, fg: c.fg2, bg: const Color(0x00000000), border: null, tinted: false),
  'rework' => (icon: TapIcon.rotateCcw, fg: c.fg2, bg: const Color(0x00000000), border: null, tinted: false),
  'interrupted' ||
  'incomplete' => (icon: TapIcon.circleAlert, fg: c.fg2, bg: const Color(0x00000000), border: null, tinted: false),
  'waiting' ||
  'queued' ||
  'assigned' ||
  'pending' => (icon: TapIcon.clock, fg: c.fg2, bg: const Color(0x00000000), border: null, tinted: false),
  'expired' => (icon: TapIcon.archive, fg: c.mutedFg, bg: const Color(0x00000000), border: null, tinted: false),
  'notStarted' => (icon: TapIcon.circleDashed, fg: c.mutedFg, bg: const Color(0x00000000), border: null, tinted: false),
  'cancelled' => (icon: TapIcon.slash, fg: c.mutedFg, bg: const Color(0x00000000), border: null, tinted: false),
  'notRecorded' ||
  'notApplicable' ||
  'none' => (icon: null, fg: mix(c.mutedFg, 0.72, c.bg), bg: const Color(0x00000000), border: null, tinted: false),
  _ => (icon: TapIcon.circleDashed, fg: c.mutedFg, bg: const Color(0x00000000), border: null, tinted: false),
};
