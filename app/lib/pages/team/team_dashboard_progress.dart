// 「概览」分頁：
// 1) 需要处理（置頂、每項右側附行內快捷操作按鈕；電腦寬度足夠時與进行中並排兩欄）；
// 2) 进行中（每項兩行、有需要处理時上限 3 項、否則上限 5 項，其餘收合為「还有 N 项」）；
// 3) 需求与批次（若含當前批次與整合驗證則以精簡單行進度呈現，開放需求依急迫度排、預設一行附行內短進度條、點擊展開詳情並保留至離開團隊頁、已完成合成一行）；
// 4) 近 7 天指標（電腦三張卡、手機精簡一行點往「质量」分頁）。
part of 'team_dashboard.dart';

/// 概覽頂部 32px 單行「实时脉搏条」：呈現在場成員分佈（需关注／工作中／空闲／已休假），點擊直跳「成员」對應快篩。
class _OverviewPulseBar extends StatelessWidget {
  const _OverviewPulseBar({required this.strip, required this.onSelectFilter});

  final OverviewMemberStrip strip;
  final ValueChanged<DashboardMemberFilter> onSelectFilter;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final attention = strip.items
        .where(
          (m) =>
              m.tone == OverviewMemberTone.waitingApproval ||
              m.tone == OverviewMemberTone.stuckCritical ||
              m.tone == OverviewMemberTone.stuckSoft,
        )
        .length;
    final hasCritical = strip.items.any((m) => m.tone == OverviewMemberTone.stuckCritical);
    final working = strip.items.where((m) => m.tone == OverviewMemberTone.working).length;
    final idle = strip.items.where((m) => m.tone == OverviewMemberTone.idle).length;
    final vacation = strip.items.where((m) => m.awayKind == 'vacation').length;

    Widget chip(DashboardMemberFilter filter, String text, Color dot) => TouchHitPad(
      enabled: touch,
      minWidth: 36,
      minHeight: 36,
      child: FocusTap(
        onTap: () => onSelectFilter(filter),
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          label: '$text，查看成员列表',
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: () => onSelectFilter(filter),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 3 * k),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4 * k,
                children: [
                  Container(
                    width: 6 * k,
                    height: 6 * k,
                    decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
                  ),
                  Text(
                    text,
                    style: TapText.sans(
                      11.1,
                      height: 15.0,
                      weight: filter == DashboardMemberFilter.attention ? FontWeight.w600 : FontWeight.w500,
                      color: filter == DashboardMemberFilter.attention ? dot : c.fg2,
                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    return BentoCard(
      key: const ValueKey('dashboard-overview-pulse'),
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 4 * k),
      child: SizedBox(
        height: 24 * k,
        child: Row(
          spacing: 6 * k,
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6 * k,
                  children: [
                    if (attention > 0)
                      chip(DashboardMemberFilter.attention, '$attention 需关注', hasCritical ? c.destructive : c.warning),
                    if (working > 0) chip(DashboardMemberFilter.working, '$working 工作中', c.success),
                    if (idle > 0) chip(DashboardMemberFilter.idle, '$idle 空闲', c.mutedFg),
                    if (vacation > 0) chip(DashboardMemberFilter.vacation, '$vacation 已休假', c.warning),
                  ],
                ),
              ),
            ),
            TouchHitPad(
              enabled: touch,
              minWidth: 36,
              minHeight: 36,
              child: NoSelectTap(
                onTap: () => onSelectFilter(DashboardMemberFilter.all),
                child: Text(
                  strip.activeText,
                  style: TapText.sans(
                    10.8,
                    height: 15.0,
                    color: c.mutedFg,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 即時現況區與時間窗統計區之間的靜默分界標（如「近 7 天统计」）。
class _OverviewWindowDivider extends StatelessWidget {
  const _OverviewWindowDivider({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Row(
      key: const ValueKey('dashboard-window-divider'),
      spacing: 8 * k,
      children: [
        Expanded(
          child: Container(height: k, color: c.border),
        ),
        Text(
          label,
          style: TapText.sans(10.6, height: 14.5, weight: FontWeight.w500, color: c.mutedFg),
        ),
        Expanded(
          child: Container(height: k, color: c.border),
        ),
      ],
    );
  }
}

/// 任務進度短條：在已完成主段之外加入 `TaskCounts.stuck` 阻塞警告色段，一眼看出卡點佔比。
class _TaskCountsBar extends StatelessWidget {
  const _TaskCountsBar({required this.counts, required this.color, required this.track});

  final TaskCounts counts;
  final Color color;
  final Color track;

  @override
  Widget build(BuildContext context) {
    if (counts.stuck <= 0 || counts.planned <= 0) {
      return BarFill(share: counts.share ?? 0, color: color, track: track);
    }
    final c = TapTheme.colorsOf(context);
    final doneShare = (counts.done / counts.planned).clamp(0.0, 1.0);
    final stuckShare = (counts.stuck / counts.planned).clamp(0.0, math.max(0.0, 1.0 - doneShare));
    return ClipRRect(
      borderRadius: BorderRadius.circular(3),
      child: SizedBox(
        height: 6,
        child: ColoredBox(
          color: track,
          child: Row(
            children: [
              if (doneShare > 0)
                Expanded(
                  flex: math.max(1, (doneShare * 1000).round()),
                  child: ColoredBox(color: color),
                ),
              if (stuckShare > 0)
                Expanded(
                  flex: math.max(1, (stuckShare * 1000).round()),
                  child: ColoredBox(color: c.warning),
                ),
              if (doneShare + stuckShare < 1.0)
                Expanded(
                  flex: math.max(1, ((1.0 - doneShare - stuckShare) * 1000).round()),
                  child: const SizedBox.shrink(),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 任務列上的靜默批次微徽標（如 `B10`）。
class _BatchBadge extends StatelessWidget {
  const _BatchBadge(this.batchId);

  final String batchId;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 4.5 * k, vertical: 0.5 * k),
      decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusXs * k)),
      child: Text(
        batchId,
        style: TapText.mono(9.8, height: 13.5, weight: FontWeight.w500, color: c.mutedFg),
      ),
    );
  }
}

/// 電腦寬度（≥ 760）時將「需要处理」與「进行中」並排兩欄；窄於 760 與手機自動單欄。
class _OverviewTaskPair extends StatelessWidget {
  const _OverviewTaskPair({required this.needs, required this.running});

  final Widget needs;
  final Widget running;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final layout = DashboardLayout.of(context);
    if (layout.pair) {
      return Row(
        key: const ValueKey('dashboard-overview-pair'),
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12 * k,
        children: [
          Expanded(child: needs),
          Expanded(child: running),
        ],
      );
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 12 * k, children: [needs, running]);
  }
}

// ---- 1. 需要处理（每項右側補行內快捷按鈕，主區整列可點、觸控高度 ≥ 40） ----

class _NeedsAttentionSection extends StatelessWidget {
  const _NeedsAttentionSection({
    required this.needs,
    required this.pending,
    required this.leader,
    this.leaderHasWaiting = false,
    this.members = const {},
    required this.other,
    required this.now,
    required this.expanded,
    required this.onToggleExpanded,
    this.onOpenTask,
    this.onOpenPending,
    this.onRetryTask,
    required this.memberName,
  });

  final List<OpenTask> needs;
  final int pending;
  final int leader;
  final bool leaderHasWaiting;
  final Map<String, int> members;
  final int other;
  final int now;
  final bool expanded;
  final VoidCallback onToggleExpanded;
  final ValueChanged<String>? onOpenTask;
  final VoidCallback? onOpenPending;
  final ValueChanged<String>? onRetryTask;
  final String? Function(String? sessionId) memberName;

  static const shown = 6;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    // 琥珀色只用於「等你批准」：統籌無法接收通知與其他未歸類待處理不用琥珀色。
    final hasWaiting =
        leaderHasWaiting ||
        members.values.any((count) => count > 0) ||
        needs.any((task) => task.awaitingYou || task.incidents.any((incident) => incident.waiting));
    final hasCritical = needs.any((task) => task.incidents.any((incident) => !incident.waiting && incident.critical));
    final badgeColor = hasWaiting
        ? c.warning
        : hasCritical
        ? c.destructive
        : c.fg2;

    Widget divider() => Container(height: k, color: c.border);

    final lead = TeamLeadScope.read(context);
    Widget? pendingRow(int count, String name, String key, {required bool isWaiting, String? memberSessionId}) {
      if (count <= 0) return null;
      final title = '$name $count 项';
      final VoidCallback? onTap = (memberSessionId != null && lead != null)
          ? () => lead.showPendingMember(memberSessionId)
          : onOpenPending;
      return Container(
        key: ValueKey(key),
        constraints: BoxConstraints(minHeight: 40 * k),
        padding: EdgeInsets.symmetric(vertical: 4 * k),
        child: Row(
          spacing: 8 * k,
          children: [
            Expanded(
              child: TeamTap(
                label: '$title，查看详情',
                onTap: onTap,
                radius: TapSizes.radiusSm * k,
                minSize: 40,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 4 * k),
                  child: Row(
                    spacing: 8 * k,
                    children: [
                      TapIconView(
                        isWaiting ? TapIcon.circleDot : TapIcon.triangleAlert,
                        size: 12.5 * k,
                        color: isWaiting ? c.warning : c.fg2,
                      ),
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(12.0714, height: 18.0, weight: FontWeight.w500, color: c.fg),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (onTap != null) TapButton(label: isWaiting ? '去处理' : '查看', small: true, onPressed: onTap),
          ],
        ),
      );
    }

    final rows = [
      ?pendingRow(leader, '统筹的待处理', 'dashboard-open-leader', isWaiting: leaderHasWaiting),
      for (final task in needs)
        _NeedsTaskItem(
          task: task,
          now: now,
          onOpen: onOpenTask,
          onOpenPending: (task.assignee != null && lead != null)
              ? () => lead.showPendingMember(task.assignee!)
              : onOpenPending,
          onRetryTask: onRetryTask,
          member: memberName(task.assignee),
        ),
      for (final MapEntry(key: sessionId, value: count) in members.entries)
        ?pendingRow(
          count,
          '${memberName(sessionId) ?? '成员'}的审批',
          'dashboard-open-member:$sessionId',
          isWaiting: true,
          memberSessionId: sessionId,
        ),
      ?pendingRow(other, '其他待处理', 'dashboard-open-other', isWaiting: false),
    ];
    final head = rows.take(_NeedsAttentionSection.shown).toList();
    final rest = rows.skip(_NeedsAttentionSection.shown).toList();
    return UsageSection(
      title: '需要处理',
      icon: hasWaiting ? TapIcon.circleDot : (hasCritical ? TapIcon.circleAlert : TapIcon.triangleAlert),
      trailing: Text(
        '$pending 项',
        style: TapText.sans(
          11.1429,
          height: 16.7143,
          weight: FontWeight.w500,
          color: badgeColor,
        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
      ),
      children: [
        // 清單放進 spacing: 0 的 Column，避免 UsageSection 的 10px 間距把每條分隔線上下再撐開 20px。
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (index, row) in head.indexed) ...[if (index > 0) divider(), row],
            if (rest.isNotEmpty) ...[
              divider(),
              Disclosure(
                summary: expanded ? '收起其余 ${rest.length} 项' : '还有 ${rest.length} 项',
                open: expanded,
                onToggle: onToggleExpanded,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final row in rest) ...[divider(), row],
                  ],
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

/// 「需要处理」任務列：左側圖示、任務與最嚴重原因（其餘 +N），右側附行內快捷操作按鈕；主區整列可點、高度至少 40。
class _NeedsTaskItem extends StatelessWidget {
  const _NeedsTaskItem({
    required this.task,
    required this.now,
    this.onOpen,
    this.onOpenPending,
    this.onRetryTask,
    this.member,
  });

  final OpenTask task;
  final int now;
  final ValueChanged<String>? onOpen;
  final VoidCallback? onOpenPending;
  final ValueChanged<String>? onRetryTask;
  final String? member;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final primary = needsTaskPrimaryReason(task, now: now);
    final (TapIcon icon, Color color) = switch (primary.kind) {
      NeedsReasonKind.waiting => (TapIcon.circleDot, c.warning),
      NeedsReasonKind.critical => (TapIcon.circleAlert, c.destructive),
      NeedsReasonKind.soft => (TapIcon.triangleAlert, c.fg2),
      NeedsReasonKind.paused => (TapIcon.circleStop, c.fg2),
    };
    final title = ['${task.code} ${task.title}'.trim(), ?member].join(' · ');
    final spoken = [title, ...primary.allReasons, if (onOpen != null) '查看任务'].join('，');
    final ({String label, VoidCallback onPressed})? quickAction = switch (primary.kind) {
      NeedsReasonKind.waiting =>
        onOpenPending != null
            ? (label: '审批', onPressed: onOpenPending!)
            : (onOpen != null ? (label: '审批', onPressed: () => onOpen!(task.taskId)) : null),
      NeedsReasonKind.paused =>
        onRetryTask != null
            ? (label: '重试', onPressed: () => onRetryTask!(task.taskId))
            : (onOpen != null ? (label: '恢复', onPressed: () => onOpen!(task.taskId)) : null),
      NeedsReasonKind.critical ||
      NeedsReasonKind.soft => onOpen != null ? (label: '查看', onPressed: () => onOpen!(task.taskId)) : null,
    };

    return Container(
      key: ValueKey('dashboard-needs-item:${task.code}'),
      constraints: BoxConstraints(minHeight: 40 * k),
      padding: EdgeInsets.symmetric(vertical: 4 * k),
      child: Row(
        spacing: 8 * k,
        children: [
          Expanded(
            child: TeamTap(
              label: spoken,
              onTap: onOpen == null ? null : () => onOpen!(task.taskId),
              radius: TapSizes.radiusSm * k,
              minSize: 40,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 3 * k),
                child: Row(
                  spacing: 8 * k,
                  children: [
                    TapIconView(icon, size: 12.5 * k, color: color),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        spacing: 2 * k,
                        children: [
                          Row(
                            spacing: 5 * k,
                            children: [
                              Flexible(
                                child: Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(12.0714, height: 18.0, weight: FontWeight.w500, color: c.fg),
                                ),
                              ),
                              if (task.batchId case final bid? when bid.isNotEmpty) _BatchBadge(bid),
                            ],
                          ),
                          Text(
                            primary.displayText,
                            key: ValueKey('dashboard-open-line:${task.code}:${primary.displayText}'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(
                              11.1429,
                              height: 16.0,
                              weight:
                                  primary.kind == NeedsReasonKind.waiting || primary.kind == NeedsReasonKind.critical
                                  ? FontWeight.w500
                                  : FontWeight.w400,
                              color: color,
                            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (quickAction != null)
            TapButton(
              key: ValueKey('dashboard-needs-action:${task.code}'),
              label: quickAction.label,
              small: true,
              onPressed: quickAction.onPressed,
            ),
        ],
      ),
    );
  }
}

// ---- 3. 进行中（每項兩行，最多 5 項／有需要处理時最多 3 項，其餘「还有 N 项」） ----

class _RunningTasksSection extends StatelessWidget {
  const _RunningTasksSection({
    required this.running,
    required this.limit,
    required this.now,
    this.team,
    this.dashboardMembers = const [],
    required this.expanded,
    required this.onToggleExpanded,
    this.onOpenTask,
    required this.memberName,
  });

  final List<OpenTask> running;
  final int limit;
  final int now;
  final TeamSummary? team;
  final List<DashboardMember> dashboardMembers;
  final bool expanded;
  final VoidCallback onToggleExpanded;
  final ValueChanged<String>? onOpenTask;
  final String? Function(String? sessionId) memberName;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    Widget divider() => Container(height: k, color: c.border);

    final rows = [
      for (final task in running)
        _RunningTaskItem(
          task: task,
          now: now,
          member: memberName(task.assignee),
          agent: openTaskMemberAgent(task, team: team, members: dashboardMembers),
          secondary: overviewRunningSecondaryLine(task, team),
          onOpen: onOpenTask,
        ),
    ];
    final head = rows.take(limit).toList();
    final rest = rows.skip(limit).toList();
    return UsageSection(
      title: '进行中 ${running.length}',
      icon: TapIcon.activity,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (index, row) in head.indexed) ...[if (index > 0) divider(), row],
            if (rest.isNotEmpty) ...[
              divider(),
              Disclosure(
                key: const ValueKey('dashboard-running-more'),
                summary: expanded ? '收起其余 ${rest.length} 项' : '还有 ${rest.length} 项',
                open: expanded,
                onToggle: onToggleExpanded,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final row in rest) ...[divider(), row],
                  ],
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

/// 「进行中」單項：固定兩行（第 1 行任務、成員與送達多久；第 2 行中性色「当前：…／尚未送达／处理中」），整列可點。
class _RunningTaskItem extends StatelessWidget {
  const _RunningTaskItem({
    required this.task,
    required this.now,
    this.member,
    this.agent,
    required this.secondary,
    this.onOpen,
  });

  final OpenTask task;
  final int now;
  final String? member;
  final String? agent;
  final ({String text, bool isStep}) secondary;
  final ValueChanged<String>? onOpen;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final taskTitle = '${task.code} ${task.title}'.trim();
    final elapsed = task.delivered == null ? null : dashboardDuration(math.max(0, now - task.delivered!));
    final rightMeta = [if (member != null && member!.isNotEmpty) member!, ?elapsed].join(' · ');
    final spoken = [
      taskTitle,
      if (rightMeta.isNotEmpty) rightMeta,
      secondary.text,
      if (onOpen != null) '查看任务',
    ].join('，');

    return TeamTap(
      key: ValueKey('dashboard-running-item:${task.code}'),
      label: spoken,
      onTap: onOpen == null ? null : () => onOpen!(task.taskId),
      radius: TapSizes.radiusSm * k,
      minSize: 40,
      child: Container(
        constraints: BoxConstraints(minHeight: 44 * k),
        padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 6 * k),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 3 * k,
          children: [
            Row(
              spacing: 6 * k,
              children: [
                Expanded(
                  child: Row(
                    spacing: 5 * k,
                    children: [
                      Flexible(
                        child: Text(
                          taskTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(12.0714, height: 18.0, weight: FontWeight.w500, color: c.fg),
                        ),
                      ),
                      if (task.batchId case final bid? when bid.isNotEmpty) _BatchBadge(bid),
                    ],
                  ),
                ),
                if (agent != null || rightMeta.isNotEmpty)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4 * k,
                    children: [
                      if (agent != null)
                        Container(
                          width: 16 * k,
                          height: 16 * k,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: c.muted,
                            borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                          ),
                          child: AgentIcon(agent!, size: 11 * k),
                        ),
                      if (rightMeta.isNotEmpty)
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: 132 * k),
                          child: Text(
                            rightMeta,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(
                              11.1429,
                              height: 16.0,
                              color: c.fg2,
                            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                          ),
                        ),
                    ],
                  ),
              ],
            ),
            Row(
              key: secondary.isStep
                  ? ValueKey('dashboard-running-step:${task.code}')
                  : ValueKey('dashboard-open-line:${task.code}:${secondary.text}'),
              spacing: 5 * k,
              children: [
                if (secondary.isStep) TapIconView(TapIcon.activity, size: 11.5 * k, color: c.mutedFg),
                Expanded(
                  child: Text(
                    secondary.text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(11.1429, height: 16.0, color: secondary.isStep ? c.fg2 : c.mutedFg),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ---- 4. 需求与批次（預設一行＋行內短進度條、點了才展開、依急迫度排序、已完成合成一行） ----

class _RequirementsSection extends StatelessWidget {
  const _RequirementsSection({
    required this.progress,
    required this.plan,
    required this.openTasks,
    this.team,
    this.verify,
    this.currentBatch,
    this.activeVerify,
    this.elapsedText,
    required this.now,
    required this.tz,
    required this.expandedRequirements,
    required this.expandedCrossBatches,
    required this.expandedBatchTasks,
    required this.completedExpanded,
    required this.unclassifiedExpanded,
    required this.onToggleRequirement,
    required this.onToggleCrossBatch,
    required this.onToggleBatchTasks,
    required this.onToggleCompleted,
    required this.onToggleUnclassified,
    this.onOpenTask,
    required this.memberName,
  });

  final DashboardProgress progress;
  final OverviewRequirementsPlan plan;
  final List<OpenTask> openTasks;
  final TeamSummary? team;
  final TeamVerifyReport? verify;
  final CurrentBatchOverview? currentBatch;
  final OverviewActiveVerify? activeVerify;
  final String? elapsedText;
  final int now;
  final int tz;
  final Set<String> expandedRequirements;
  final Set<String> expandedCrossBatches;
  final Set<String> expandedBatchTasks;
  final bool completedExpanded;
  final bool unclassifiedExpanded;
  final ValueChanged<String> onToggleRequirement;
  final ValueChanged<String> onToggleCrossBatch;
  final ValueChanged<String> onToggleBatchTasks;
  final VoidCallback onToggleCompleted;
  final VoidCallback onToggleUnclassified;
  final ValueChanged<String>? onOpenTask;
  final String? Function(String? sessionId) memberName;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final palette = chartPalette(context);
    final phone = DashboardLayout.of(context).phone;
    final barWidth = (phone ? 46 : 84) * k;

    Widget divider() => Container(height: k, color: c.border);

    Widget buildRequirementBlock(OverviewRequirementItem item, {required bool muted}) {
      final req = item.requirement;
      final isOpen = expandedRequirements.contains(req.id);
      final currentStep = requirementCurrentStep(req, batches: progress.batches, openTasks: openTasks, team: team);
      final time = requirementTimeText(req, progress.batches, now: now, tz: tz);
      final quote = req.quote;
      final hasDetail =
          (quote != null && quote.isNotEmpty) || item.batches.isNotEmpty || currentStep != null || time != null;

      final (TapIcon? statusIcon, Color statusColor) = switch (item.status) {
        RequirementTopicStatus.waitingApproval => (TapIcon.circleDot, c.warning),
        RequirementTopicStatus.stuck =>
          item.hasCriticalStuck ? (TapIcon.circleAlert, c.destructive) : (TapIcon.triangleAlert, c.fg2),
        RequirementTopicStatus.paused => (TapIcon.circleStop, c.fg2),
        RequirementTopicStatus.inProgress => (null, c.fg2),
        RequirementTopicStatus.done => (TapIcon.check, c.success),
        RequirementTopicStatus.notStarted || RequirementTopicStatus.cancelled => (null, c.mutedFg),
      };
      final statusText = item.status == RequirementTopicStatus.done ? '' : item.status.label;
      final counts = req.tasks;
      final value = '${counts.done}/${counts.planned}';
      final spoken = [
        '${req.id} ${req.title}',
        if (item.status.label.isNotEmpty) item.status.label,
        // 沒有計畫任務時不念「完成 0 项，共 0 项」（畫面上也不寫 0/0）。
        if (counts.planned > 0) '完成 ${counts.done} 项，共 ${counts.planned} 项',
        if (hasDetail) (isOpen ? '已展开，点击收起详情' : '点击展开详情'),
      ].join('，');

      return Column(
        key: ValueKey('dashboard-progress:R:${req.id}'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TeamTap(
            label: spoken,
            onTap: hasDetail ? () => onToggleRequirement(req.id) : null,
            radius: TapSizes.radiusSm * k,
            minSize: 40,
            child: Container(
              constraints: BoxConstraints(minHeight: 40 * k),
              padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 6 * k),
              child: Row(
                spacing: 6 * k,
                children: [
                  SizedBox(
                    width: 14 * k,
                    child: hasDetail
                        ? TapIconView(
                            isOpen ? TapIcon.chevronDown : TapIcon.chevronRight,
                            size: 12 * k,
                            color: c.mutedFg,
                          )
                        : null,
                  ),
                  Expanded(
                    child: Row(
                      spacing: 6 * k,
                      children: [
                        Flexible(
                          child: Text(
                            '${req.id} ${req.title}'.trim(),
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(
                              12.0714,
                              height: 18.0,
                              weight: muted ? FontWeight.w500 : FontWeight.w600,
                              color: muted ? c.fg2 : c.fg,
                            ),
                          ),
                        ),
                        if (statusIcon != null || statusText.isNotEmpty)
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 3 * k,
                            children: [
                              if (statusIcon != null) TapIconView(statusIcon, size: 11.5 * k, color: statusColor),
                              if (statusText.isNotEmpty)
                                Text(
                                  statusText,
                                  maxLines: 1,
                                  softWrap: false,
                                  style: TapText.sans(
                                    11.1429,
                                    height: 16.0,
                                    weight: statusColor == c.mutedFg ? FontWeight.w400 : FontWeight.w500,
                                    color: statusColor,
                                  ),
                                ),
                            ],
                          ),
                      ],
                    ),
                  ),
                  if (counts.planned > 0) ...[
                    SizedBox(
                      width: barWidth,
                      child: _TaskCountsBar(
                        counts: counts,
                        color: muted ? palette.other : palette.ramp[2],
                        track: palette.track,
                      ),
                    ),
                    ConstrainedBox(
                      constraints: BoxConstraints(minWidth: 34 * k),
                      child: Text(
                        value,
                        textAlign: TextAlign.right,
                        style: TapText.sans(
                          11.1429,
                          height: 16.0,
                          weight: FontWeight.w500,
                          color: c.fg2,
                        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (isOpen && hasDetail)
            Padding(
              key: ValueKey('dashboard-req-detail:${req.id}'),
              padding: EdgeInsets.fromLTRB(24 * k, 2 * k, 4 * k, 8 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 5 * k,
                children: [
                  if (currentStep != null)
                    Text(
                      currentStep,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.1429, height: 16.5, color: c.fg2),
                    ),
                  if (time != null)
                    Text(
                      time,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(10.6786, height: 16.0, color: c.mutedFg),
                    ),
                  if (quote != null && quote.isNotEmpty) _Quote(quote),
                  for (final batch in item.batches)
                    _BatchDetailRow(
                      batch: batch,
                      team: team,
                      verify: verify,
                      batchOpenTasks: [
                        for (final t in openTasks)
                          if (t.batchId == batch.id) t,
                      ],
                      expanded: expandedBatchTasks.contains(batch.id),
                      onToggleTasks: () => onToggleBatchTasks(batch.id),
                      onOpenTask: onOpenTask,
                      memberName: memberName,
                      now: now,
                      tz: tz,
                      barWidth: barWidth,
                      color: palette.ramp[2],
                      track: palette.track,
                    ),
                ],
              ),
            ),
        ],
      );
    }

    Widget buildCrossBatchBlock(DashboardBatch batch, {required bool muted}) {
      final isOpen = expandedCrossBatches.contains(batch.id);
      final time = batchTimeText(batch, now: now, tz: tz);
      final commit = batch.shortCommit == null ? null : '提交 ${batch.shortCommit}';
      final note = time == null && commit == null ? null : [?time, ?commit].join(' · ');
      final batchTasks = [
        for (final t in openTasks)
          if (t.batchId == batch.id) t,
      ];
      final hasDetail = note != null || batchTasks.isNotEmpty;
      final value = '${batch.tasks.done}/${batch.tasks.planned}';
      final title = '跨需求 ${batch.id} ${batch.title}'.trim();
      final phaseInfo = dashboardBatchPhaseInfo(batch, team: team, verify: verify);
      final status = phaseInfo != null
          ? phaseInfo.label
          : (batch.status == 'merged' ? '' : batchStatusText(batch.status));
      final statusColor = switch (phaseInfo?.phase) {
        TeamBatchPhase.failed => c.destructive,
        TeamBatchPhase.ready => c.success,
        TeamBatchPhase.verifying => c.brand,
        _ => c.mutedFg,
      };
      return Column(
        key: ValueKey('dashboard-progress:B:${batch.id}'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TeamTap(
            label: [
              title,
              if (status.isNotEmpty) status,
              if (batch.tasks.planned > 0) '完成 ${batch.tasks.done} 项，共 ${batch.tasks.planned} 项',
            ].join('，'),
            onTap: hasDetail ? () => onToggleCrossBatch(batch.id) : null,
            radius: TapSizes.radiusSm * k,
            minSize: 40,
            child: Container(
              constraints: BoxConstraints(minHeight: 40 * k),
              padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 6 * k),
              child: Row(
                spacing: 6 * k,
                children: [
                  SizedBox(
                    width: 14 * k,
                    child: hasDetail
                        ? TapIconView(
                            isOpen ? TapIcon.chevronDown : TapIcon.chevronRight,
                            size: 12 * k,
                            color: c.mutedFg,
                          )
                        : null,
                  ),
                  Expanded(
                    child: Row(
                      spacing: 6 * k,
                      children: [
                        Flexible(
                          child: Text(
                            title,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(
                              12.0714,
                              height: 18.0,
                              weight: FontWeight.w500,
                              color: muted ? c.fg2 : c.fg,
                            ),
                          ),
                        ),
                        if (status.isNotEmpty)
                          Text(
                            status,
                            maxLines: 1,
                            softWrap: false,
                            style: TapText.sans(
                              11.1429,
                              height: 16.0,
                              weight: statusColor == c.mutedFg ? FontWeight.w400 : FontWeight.w500,
                              color: statusColor,
                            ),
                          ),
                        if (batch.status == 'merged') TapIconView(TapIcon.check, size: 11.5 * k, color: c.success),
                      ],
                    ),
                  ),
                  if (batch.tasks.planned > 0) ...[
                    SizedBox(
                      width: barWidth,
                      child: _TaskCountsBar(
                        counts: batch.tasks,
                        color: muted ? palette.other : palette.ramp[2],
                        track: palette.track,
                      ),
                    ),
                    ConstrainedBox(
                      constraints: BoxConstraints(minWidth: 34 * k),
                      child: Text(
                        value,
                        textAlign: TextAlign.right,
                        style: TapText.sans(
                          11.1429,
                          height: 16.0,
                          weight: FontWeight.w500,
                          color: c.fg2,
                        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (isOpen && hasDetail)
            Padding(
              padding: EdgeInsets.fromLTRB(24 * k, 0, 4 * k, 8 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 4 * k,
                children: [
                  if (note != null)
                    Text(
                      note,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(10.6786, height: 16.0, color: c.mutedFg),
                    ),
                  for (final task in batchTasks)
                    _BatchInlineTaskRow(task: task, member: memberName(task.assignee), onOpenTask: onOpenTask),
                ],
              ),
            ),
        ],
      );
    }

    final items = <Widget>[
      for (final item in plan.open) buildRequirementBlock(item, muted: false),
      for (final batch in plan.crossOpenBatches) buildCrossBatchBlock(batch, muted: false),
    ];

    final unclassified = plan.unclassified;
    final hasUnclassified = unclassified.total > 0;
    final hasCompleted = plan.completedCount > 0;
    final hasListContent = items.isNotEmpty || hasCompleted || hasUnclassified;

    Widget? batchSummaryRow;
    if (currentBatch != null || activeVerify != null) {
      final current = currentBatch;
      final (TapIcon batchIcon, Color batchIconColor) = current != null
          ? switch (current.phase) {
              TeamBatchPhase.developing => (TapIcon.gitBranch, c.mutedFg),
              TeamBatchPhase.integrating || TeamBatchPhase.verifying => (TapIcon.gitMerge, c.mutedFg),
              TeamBatchPhase.ready => (TapIcon.circleCheck, c.success),
              TeamBatchPhase.failed => (TapIcon.circleAlert, c.destructive),
              TeamBatchPhase.interrupted => (TapIcon.circleStop, c.fg2),
            }
          : (TapIcon.gitMerge, c.fg2);
      batchSummaryRow = Padding(
        padding: EdgeInsets.only(bottom: hasListContent ? 8 * k : 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 5 * k,
          children: [
            if (current != null)
              Row(
                key: const ValueKey('dashboard-batch-summary'),
                spacing: 6 * k,
                children: [
                  TapIconView(batchIcon, size: 12.5 * k, color: batchIconColor),
                  Expanded(
                    child: Text(
                      current.headerText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(
                        11.6071,
                        height: 17.0,
                        weight: FontWeight.w500,
                        color: c.fg,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  ),
                  if (!phone && elapsedText != null)
                    Text(
                      elapsedText!,
                      maxLines: 1,
                      softWrap: false,
                      style: TapText.sans(
                        10.6786,
                        height: 16.0,
                        color: c.mutedFg,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  if (current.batch.tasks.planned > 0)
                    SizedBox(
                      width: barWidth,
                      child: _TaskCountsBar(counts: current.batch.tasks, color: palette.ramp[2], track: palette.track),
                    ),
                ],
              ),
            if (activeVerify != null)
              Row(
                key: const ValueKey('dashboard-status-verify'),
                spacing: 5 * k,
                children: [
                  TapIconView(TapIcon.gitMerge, size: 12 * k, color: c.fg2),
                  Expanded(
                    child: Text(
                      activeVerify!.lineText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(
                        11.1429,
                        height: 16.5,
                        color: c.fg2,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  ),
                ],
              ),
          ],
        ),
      );
    }

    return UsageSection(
      title: '需求与批次',
      icon: TapIcon.listChecks,
      children: [
        if (!hasListContent && batchSummaryRow == null)
          Padding(
            padding: EdgeInsets.symmetric(vertical: 12 * k),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 6 * k,
              children: [
                TapIconView(TapIcon.clipboardList, size: 18 * k, color: c.mutedFg),
                Text(
                  '尚未登记需求与批次',
                  textAlign: TextAlign.center,
                  style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                ),
              ],
            ),
          )
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (batchSummaryRow != null) ...[batchSummaryRow, if (hasListContent) divider()],
              for (final (index, item) in items.indexed) ...[if (index > 0) divider(), item],
              if (hasCompleted) ...[
                if (items.isNotEmpty) divider(),
                _CompactDisclosureRow(
                  key: const ValueKey('dashboard-progress:completed'),
                  summary: '已完成 ${plan.completedCount} 项',
                  open: completedExpanded,
                  onToggle: onToggleCompleted,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final item in plan.completed) buildRequirementBlock(item, muted: true),
                      for (final batch in plan.crossCompletedBatches) buildCrossBatchBlock(batch, muted: true),
                    ],
                  ),
                ),
              ],
              if (hasUnclassified) ...[
                if (items.isNotEmpty || hasCompleted) divider(),
                _CompactDisclosureRow(
                  key: const ValueKey('dashboard-progress:U'),
                  summary: '未归类 ${unclassified.done}/${unclassified.planned}',
                  open: unclassifiedExpanded,
                  onToggle: onToggleUnclassified,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(20 * k, 4 * k, 4 * k, 6 * k),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 4 * k,
                      children: [
                        Row(
                          spacing: 8 * k,
                          children: [
                            Expanded(
                              child: Text(
                                '未归类的任务',
                                style: TapText.sans(11.6071, height: 17.0, weight: FontWeight.w500, color: c.fg2),
                              ),
                            ),
                            if (unclassified.planned > 0) ...[
                              SizedBox(
                                width: barWidth,
                                child: BarFill(
                                  share: unclassified.share ?? 0,
                                  color: palette.other,
                                  track: palette.track,
                                ),
                              ),
                              Text(
                                '${unclassified.done}/${unclassified.planned}',
                                style: TapText.sans(
                                  11.1429,
                                  height: 16.0,
                                  color: c.fg2,
                                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                              ),
                            ],
                          ],
                        ),
                        Text('未关联需求或批次，不计入返工率与一次通过率', style: TapText.sans(10.6786, height: 16.0, color: c.mutedFg)),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
      ],
    );
  }
}

/// 展開需求詳情內的批次子列：名稱、真實階段（[teamBatchPhase]）、含阻塞段進度條、計數，以及點擊行內展開其下任務直跳動態卡片。
class _BatchDetailRow extends StatelessWidget {
  const _BatchDetailRow({
    required this.batch,
    this.team,
    this.verify,
    this.batchOpenTasks = const [],
    this.expanded = false,
    this.onToggleTasks,
    this.onOpenTask,
    this.memberName,
    required this.now,
    required this.tz,
    required this.barWidth,
    required this.color,
    required this.track,
  });

  final DashboardBatch batch;
  final TeamSummary? team;
  final TeamVerifyReport? verify;
  final List<OpenTask> batchOpenTasks;
  final bool expanded;
  final VoidCallback? onToggleTasks;
  final ValueChanged<String>? onOpenTask;
  final String? Function(String? sessionId)? memberName;
  final int now;
  final int tz;
  final double barWidth;
  final Color color;
  final Color track;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final time = batchTimeText(batch, now: now, tz: tz);
    final commit = batch.shortCommit == null ? null : '提交 ${batch.shortCommit}';
    final note = time == null && commit == null ? null : [?time, ?commit].join(' · ');
    final phaseInfo = dashboardBatchPhaseInfo(batch, team: team, verify: verify);
    final status = phaseInfo != null
        ? phaseInfo.label
        : (time != null && batch.status == 'merged' ? '' : batchStatusText(batch.status));
    final statusColor = switch (phaseInfo?.phase) {
      TeamBatchPhase.failed => c.destructive,
      TeamBatchPhase.ready => c.success,
      TeamBatchPhase.verifying => c.brand,
      _ => c.mutedFg,
    };
    final value = '${batch.tasks.done}/${batch.tasks.planned}';
    final canExpand = batchOpenTasks.isNotEmpty && onToggleTasks != null;
    final header = Row(
      spacing: 6 * k,
      children: [
        if (canExpand)
          TapIconView(expanded ? TapIcon.chevronDown : TapIcon.chevronRight, size: 11 * k, color: c.mutedFg),
        Expanded(
          child: Row(
            spacing: 5 * k,
            children: [
              Flexible(
                child: Text(
                  '${batch.id} ${batch.title}'.trim(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(11.6071, height: 17.0, weight: FontWeight.w500, color: c.fg2),
                ),
              ),
              if (status.isNotEmpty)
                Text(
                  status,
                  maxLines: 1,
                  style: TapText.sans(
                    10.6786,
                    height: 15.5,
                    weight: statusColor == c.mutedFg ? FontWeight.w400 : FontWeight.w500,
                    color: statusColor,
                  ),
                ),
              if (batch.status == 'merged') TapIconView(TapIcon.check, size: 11 * k, color: c.success),
            ],
          ),
        ),
        if (batch.tasks.planned > 0) ...[
          SizedBox(
            width: barWidth * 0.85,
            child: _TaskCountsBar(counts: batch.tasks, color: color, track: track),
          ),
          ConstrainedBox(
            constraints: BoxConstraints(minWidth: 32 * k),
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: TapText.sans(
                10.6786,
                height: 15.5,
                color: c.mutedFg,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
        ],
      ],
    );
    return Column(
      key: ValueKey('dashboard-progress:B:${batch.id}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 2 * k,
      children: [
        if (canExpand)
          TeamTap(
            label: '${batch.id} ${batch.title}，${expanded ? '收起批次任务' : '展开 ${batchOpenTasks.length} 项进行中任务'}',
            onTap: onToggleTasks,
            radius: TapSizes.radiusXs * k,
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: 2 * k),
              child: header,
            ),
          )
        else
          header,
        if (note != null)
          Text(
            note,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TapText.sans(10.6786, height: 15.5, color: c.mutedFg),
          ),
        if (canExpand && expanded)
          Padding(
            padding: EdgeInsets.only(left: 12 * k, top: 2 * k),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 3 * k,
              children: [
                for (final task in batchOpenTasks)
                  _BatchInlineTaskRow(task: task, member: memberName?.call(task.assignee), onOpenTask: onOpenTask),
              ],
            ),
          ),
      ],
    );
  }
}

/// 批次列行內展開的單筆任務捷徑：點擊直跳「团队动态」對應任務卡片。
class _BatchInlineTaskRow extends StatelessWidget {
  const _BatchInlineTaskRow({required this.task, this.member, this.onOpenTask});

  final OpenTask task;
  final String? member;
  final ValueChanged<String>? onOpenTask;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final tint = task.awaitingYou
        ? c.warning
        : task.stuck
        ? c.destructive
        : c.success;
    return TouchHitPad(
      enabled: touch,
      minWidth: 36,
      minHeight: 36,
      child: FocusTap(
        onTap: onOpenTask == null ? null : () => onOpenTask!(task.taskId),
        radius: TapSizes.radiusXs * k,
        unit: k,
        child: Semantics(
          container: true,
          button: onOpenTask != null,
          label: '${task.code} ${task.title}${member == null ? '' : '，$member'}，查看动态卡片',
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: onOpenTask == null ? null : () => onOpenTask!(task.taskId),
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 4 * k),
              decoration: BoxDecoration(
                color: c.surface,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                spacing: 6 * k,
                children: [
                  Container(
                    width: 5.5 * k,
                    height: 5.5 * k,
                    decoration: BoxDecoration(color: tint, shape: BoxShape.circle),
                  ),
                  Text(
                    task.code,
                    style: TapText.mono(10.2, height: 14.5, weight: FontWeight.w600, color: c.brand),
                  ),
                  Expanded(
                    child: Text(
                      task.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.0, height: 15.0, color: c.fg2),
                    ),
                  ),
                  if (member != null && member!.isNotEmpty)
                    Text(member!, style: TapText.sans(10.5, height: 14.5, color: c.mutedFg)),
                  if (onOpenTask != null) TapIconView(TapIcon.chevronRight, size: 11 * k, color: c.mutedFg),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 精簡單行折疊列（去底色、次要字色、高度 ≥ 36，用於「已完成 N 项」與「未归类」）。
class _CompactDisclosureRow extends StatelessWidget {
  const _CompactDisclosureRow({
    super.key,
    required this.summary,
    required this.open,
    required this.onToggle,
    required this.child,
  });

  final String summary;
  final bool open;
  final VoidCallback onToggle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TeamTap(
          label: '$summary，${open ? '点击收起' : '点击展开'}',
          onTap: onToggle,
          radius: TapSizes.radiusSm * k,
          minSize: 40,
          child: Container(
            constraints: BoxConstraints(minHeight: 40 * k),
            padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 6 * k),
            child: Row(
              spacing: 6 * k,
              children: [
                TapIconView(open ? TapIcon.chevronDown : TapIcon.chevronRight, size: 12 * k, color: c.mutedFg),
                Expanded(
                  child: Text(
                    summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(
                      11.6071,
                      height: 17.0,
                      color: c.mutedFg,
                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (open) child,
      ],
    );
  }
}

/// 需求的原話（展開後）：左邊一條框線、次級字色，最多 6 行。
class _Quote extends StatelessWidget {
  const _Quote(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.only(left: 8 * k),
      decoration: BoxDecoration(
        border: Border(
          left: BorderSide(color: c.borderStrong, width: 2 * k),
        ),
      ),
      child: Text(
        '「$text」',
        maxLines: 6,
        overflow: TextOverflow.ellipsis,
        style: TapText.sans(11.1429, height: 16.7143, color: c.fg2),
      ),
    );
  }
}

// ---- 4. 指標卡（移至最下方；手機縮成一行點往「质量」分頁） ----

/// 電腦呈現 4 欄可點指標卡（任务完成、首次通过率、返工率、任务中位耗时），寬於 760 一排 4 張、窄於 760 2×2；
/// 手機縮成一行「近 7 天：完成 N · 首次通过 N% · 返工 N%」，點擊前往「质量」分頁。
class _Headline extends StatelessWidget {
  const _Headline({
    required this.headline,
    required this.range,
    required this.coverage,
    this.onOpenQuality,
    this.onOpenEfficiency,
    this.onOpenMembers,
    this.avgRounds,
  });

  final DashboardHeadline headline;
  final double? avgRounds;
  final DashboardRange range;
  final ({int tasks, int classified}) coverage;
  final VoidCallback? onOpenQuality;
  final VoidCallback? onOpenEfficiency;
  final VoidCallback? onOpenMembers;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final layout = DashboardLayout.of(context);

    // 手機：精簡為一行摘要卡，點擊前往「质量」分頁，把第一屏完整留給現況。
    if (layout.phone) {
      final summary = mobileHeadlineSummaryText(headline, range);
      return TeamTap(
        key: const ValueKey('dashboard-headline-compact'),
        label: '$summary，查看质量详情',
        onTap: onOpenQuality,
        radius: TapSizes.radiusLg * k,
        minSize: 40,
        child: BentoCard(
          padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
          child: Row(
            spacing: 8 * k,
            children: [
              Expanded(
                child: Text(
                  summary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(
                    11.6071,
                    height: 17.4107,
                    color: c.fg2,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
              TapIconView(TapIcon.chevronRight, size: 14 * k, color: c.mutedFg),
            ],
          ),
        ),
      );
    }

    final previous = range.previousLabel;
    Widget card({
      required String label,
      required DashboardMetric metric,
      required String Function(double) format,
      required String spokenValue,
      required MetricKind kind,
      required bool higherIsBetter,
      String? note,
      String? trailing,
      double? maxValue,
      VoidCallback? onTap,
    }) {
      final value = metric.value;
      final change = metricChange(
        value: value,
        previous: metric.previous,
        kind: kind,
        higherIsBetter: higherIsBetter,
        range: range,
      );
      final shown = value == null ? '—' : format(value);
      // 序列全為缺值時不佔底部空白折線位；全零序列交由 Sparkline 繪製距底留白的柔和虛基線。
      final series = metric.series.any((v) => v != null && v.isFinite) ? metric.series : const <double?>[];
      final kpi = KpiSparkCard(
        key: ValueKey('dashboard-kpi:$label'),
        label: label,
        value: shown,
        note: note ?? previous ?? '全部时间',
        trailing: trailing,
        change: change == null ? null : (text: change.arrow, better: change.better),
        proportional: true,
        series: series,
        maxValue: maxValue,
        sparkHeight: 22,
        semanticsLabel: [value == null ? '$label，暂无数据' : '$label $spokenValue', ?change?.spoken, ?note].join('，'),
      );
      if (onTap == null) return kpi;
      return TeamTap(
        label: '$label，点击查看详情',
        excludeSemantics: false,
        radius: TapSizes.radiusLg * k,
        onTap: onTap,
        child: kpi,
      );
    }

    final done = headline.tasksDone;
    final firstPass = headline.verifyFirstPassRate;
    final rework = headline.reworkRate;
    final workP50 = headline.taskWorkP50;
    final cards = [
      card(
        label: '任务完成',
        metric: done,
        format: (value) => '${value.round()}',
        spokenValue: '${(done.value ?? 0).round()} 项',
        kind: MetricKind.count,
        higherIsBetter: true,
        onTap: onOpenMembers,
      ),
      card(
        label: '首次通过率',
        metric: firstPass,
        format: dashboardPercent,
        spokenValue: dashboardPercent(firstPass.value ?? 0),
        kind: MetricKind.share,
        higherIsBetter: true,
        maxValue: 1,
        onTap: onOpenQuality,
      ),
      card(
        label: '返工率',
        metric: rework,
        format: dashboardPercent,
        spokenValue: dashboardPercent(rework.value ?? 0),
        kind: MetricKind.share,
        higherIsBetter: false,
        maxValue: 1,
        note: '仅统计 ${coverage.classified} 项已归类 · 基准 ≤15%',
        trailing: avgRounds == null ? null : '平均 ${avgRounds!.toStringAsFixed(1)} 轮',
        onTap: onOpenQuality,
      ),
      card(
        label: '任务中位耗时',
        metric: workP50,
        format: dashboardDuration,
        spokenValue: workP50.value == null ? '' : dashboardDuration(workP50.value!),
        kind: MetricKind.duration,
        higherIsBetter: false,
        trailing: workP50.p90 == null ? null : 'P90 ${dashboardDuration(workP50.p90!)}',
        onTap: onOpenEfficiency,
      ),
    ];
    Widget row(List<Widget> children) => IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [for (final child in children) Expanded(child: child)],
      ),
    );
    if (layout.pair) return row(cards);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * k,
      children: [row(cards.sublist(0, 2)), row(cards.sublist(2, 4))],
    );
  }
}
