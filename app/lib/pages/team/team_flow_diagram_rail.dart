part of 'team_flow_diagram.dart';

/// 手機端單需求視圖頂部的需求切換條：左側點擊右推全部需求清單頁，右側顯示「另有 K 项待处理 ›」直達跳轉。
class _MobileRequirementSwitchBar extends StatelessWidget {
  const _MobileRequirementSwitchBar({required this.snapshot, required this.onOpenList, required this.onJumpPending});

  final FlowDiagramSnapshot snapshot;
  final VoidCallback onOpenList;
  final ValueChanged<String> onJumpPending;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final currentRow = snapshot.selectedRequirementRow;
    final selected = snapshot.selected;
    final reqId = currentRow?.id ?? selected?.id ?? '';
    final reqTitle = currentRow?.title ?? '选择需求';
    final other = snapshot.otherPendingInfo;
    final currentPendingLabel = currentRow != null && currentRow.isPending ? (currentRow.summary ?? '待处理') : null;

    return Container(
      key: const ValueKey('team-flow-mobile-req-bar'),
      padding: EdgeInsets.fromLTRB(10 * k, 6 * k, 10 * k, 6 * k),
      decoration: BoxDecoration(
        color: c.sessionBg,
        border: Border(
          bottom: BorderSide(color: c.border, width: k),
        ),
      ),
      child: Row(
        spacing: 8 * k,
        children: [
          Flexible(
            child: TouchHitPad(
              minWidth: 44,
              minHeight: 38,
              enabled: touch,
              child: FocusTap(
                onTap: onOpenList,
                radius: TapSizes.radiusSm * k,
                unit: k,
                child: Semantics(
                  container: true,
                  button: true,
                  label: '切换需求，当前 $reqId $reqTitle',
                  onTap: onOpenList,
                  excludeSemantics: true,
                  child: NoSelectTap(
                    key: const ValueKey('team-flow-mobile-req-picker'),
                    behavior: HitTestBehavior.opaque,
                    onTap: onOpenList,
                    child: Container(
                      height: 30 * k,
                      padding: EdgeInsets.symmetric(horizontal: 9 * k),
                      decoration: BoxDecoration(
                        color: c.panelBg,
                        border: Border.all(color: c.border, width: k),
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 5 * k,
                        children: [
                          if (reqId.isNotEmpty)
                            Text(
                              reqId,
                              style: TapText.mono(
                                11.8,
                                weight: FontWeight.w700,
                                color: currentRow?.isPending == true ? c.warning : c.brand,
                              ),
                            ),
                          Flexible(
                            child: Text(
                              reqTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(12.2, weight: FontWeight.w600, color: c.fg),
                            ),
                          ),
                          TapIconView(TapIcon.chevronDown, size: 13 * k, color: c.mutedFg),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (other.count > 0 && other.targetRequirementId != null)
            TouchHitPad(
              minWidth: 44,
              minHeight: 38,
              enabled: touch,
              child: FocusTap(
                onTap: () => onJumpPending(other.targetRequirementId!),
                radius: TapSizes.radiusSm * k,
                unit: k,
                child: Semantics(
                  container: true,
                  button: true,
                  label: '另有 ${other.count} 项待处理，前往处理',
                  onTap: () => onJumpPending(other.targetRequirementId!),
                  excludeSemantics: true,
                  child: NoSelectTap(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onJumpPending(other.targetRequirementId!),
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 4 * k),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 4 * k,
                        children: [
                          Container(
                            width: 7 * k,
                            height: 7 * k,
                            decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
                          ),
                          Text(
                            '另有 ${other.count} 项待处理 ›',
                            style: TapText.sans(11.8, weight: FontWeight.w600, color: c.warning),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            )
          else if (currentPendingLabel != null)
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4 * k,
              children: [
                Container(
                  width: 7 * k,
                  height: 7 * k,
                  decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
                ),
                Text(
                  currentPendingLabel,
                  style: TapText.sans(
                    11.6,
                    weight: FontWeight.w600,
                    color: mix(c.warning, theme.dark ? 0.9 : 0.85, c.fg, space: MixSpace.srgb),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

/// 桌面左欄常駐需求軌與手機整頁需求清單共用視圖：
/// - 置頂：`● 等你处理 (N)`（琥珀色框線與淡底）；
/// - 中段：`进行中 (M)`（選中項高亮、額度耗盡項冷灰藍標示）；
/// - 底部：`▸ 已完成与已关闭 (total)`（點擊展開並載入已結束需求）。
class _RequirementRailPane extends StatelessWidget {
  const _RequirementRailPane({
    required this.snapshot,
    required this.controller,
    this.teamSummary,
    this.scrollController,
    required this.fullPage,
    required this.onSelectedRequirement,
    this.unassignedActiveTaskCount = 0,
    this.onOpenTasksInspector,
    this.onPrefillNew,
    this.utcOffsetMinutes,
  });

  final FlowDiagramSnapshot snapshot;
  final TeamFlowDiagramController controller;
  final TeamSummary? teamSummary;
  final ScrollController? scrollController;
  final bool fullPage;
  final ValueChanged<String> onSelectedRequirement;
  final int unassignedActiveTaskCount;
  final VoidCallback? onOpenTasksInspector;
  final VoidCallback? onPrefillNew;
  final int? utcOffsetMinutes;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final activeId = controller.selectedRequirementId;

    final pendingRows = <FlowDiagramRequirementRow>[];
    final activeRows = <FlowDiagramRequirementRow>[];
    for (final req in snapshot.requirements) {
      if (req.isPending) {
        pendingRows.add(req);
      } else {
        activeRows.add(req);
      }
    }

    final pad = fullPage ? 14.0 * k : 10.0 * k;
    final endedTotal = snapshot.ended.total;
    final endedOpen = controller.endedExpanded;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            controller: scrollController,
            padding: EdgeInsets.fromLTRB(pad, 10 * k, pad, 12 * k),
            children: [
              if (pendingRows.isNotEmpty) ...[
                Padding(
                  padding: EdgeInsets.only(left: 2 * k, bottom: 6 * k),
                  child: Semantics(
                    container: true,
                    label: '等你处理 (${pendingRows.length})',
                    excludeSemantics: true,
                    child: Row(
                      spacing: 5 * k,
                      children: [
                        Container(
                          width: 7 * k,
                          height: 7 * k,
                          decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
                        ),
                        Text(
                          '等你处理 (${pendingRows.length})',
                          style: TapText.sans(
                            11.6,
                            weight: FontWeight.w700,
                            color: mix(c.warning, theme.dark ? 0.92 : 0.85, c.fg, space: MixSpace.srgb),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                for (var i = 0; i < pendingRows.length; i++) ...[
                  if (i > 0) SizedBox(height: 6 * k),
                  _RequirementRailCard(
                    key: ValueKey('req-rail-card:${pendingRows[i].id}'),
                    row: pendingRows[i],
                    snapshot: snapshot,
                    teamSummary: teamSummary,
                    selected: pendingRows[i].id == activeId,
                    fullPage: fullPage,
                    utcOffsetMinutes: utcOffsetMinutes,
                    onTap: () => onSelectedRequirement(pendingRows[i].id),
                  ),
                ],
                SizedBox(height: 12 * k),
              ],
              Padding(
                padding: EdgeInsets.only(left: 2 * k, right: 2 * k, bottom: 6 * k),
                child: Row(
                  children: [
                    Expanded(
                      child: Semantics(
                        container: true,
                        label: '进行中 (${activeRows.length})',
                        excludeSemantics: true,
                        child: Text(
                          '进行中 (${activeRows.length})',
                          style: TapText.sans(11.4, weight: FontWeight.w600, color: c.mutedFg),
                        ),
                      ),
                    ),
                    if (!fullPage && onPrefillNew != null)
                      _InlineLinkButton(
                        key: const ValueKey('req-rail-new-btn'),
                        label: '+ 新建',
                        color: c.mutedFg,
                        onTap: onPrefillNew!,
                      ),
                  ],
                ),
              ),
              if (activeRows.isEmpty && pendingRows.isEmpty && unassignedActiveTaskCount <= 0)
                Padding(
                  padding: EdgeInsets.symmetric(vertical: 16 * k),
                  child: Text('当前没有进行中的需求', style: TapText.sans(12.0, color: c.mutedFg)),
                )
              else ...[
                for (var i = 0; i < activeRows.length; i++) ...[
                  if (i > 0) SizedBox(height: 3 * k),
                  _RequirementRailCard(
                    key: ValueKey('req-rail-card:${activeRows[i].id}'),
                    row: activeRows[i],
                    snapshot: snapshot,
                    teamSummary: teamSummary,
                    selected: activeRows[i].id == activeId,
                    fullPage: fullPage,
                    utcOffsetMinutes: utcOffsetMinutes,
                    onTap: () => onSelectedRequirement(activeRows[i].id),
                  ),
                ],
                if (unassignedActiveTaskCount > 0) ...[
                  if (activeRows.isNotEmpty) SizedBox(height: 4 * k),
                  _UnassignedTasksRailRow(count: unassignedActiveTaskCount, onTap: onOpenTasksInspector),
                ],
              ],
              if (endedOpen && snapshot.ended.items.isNotEmpty) ...[
                SizedBox(height: 14 * k),
                Padding(
                  padding: EdgeInsets.only(left: 2 * k, bottom: 6 * k),
                  child: Text(
                    '已完成与已关闭 (${snapshot.ended.total})',
                    style: TapText.sans(11.4, weight: FontWeight.w600, color: c.mutedFg),
                  ),
                ),
                for (var i = 0; i < snapshot.ended.items.length; i++) ...[
                  if (i > 0) SizedBox(height: 3 * k),
                  _RequirementRailCard(
                    key: ValueKey('req-rail-card:${snapshot.ended.items[i].id}'),
                    row: snapshot.ended.items[i],
                    snapshot: snapshot,
                    teamSummary: teamSummary,
                    selected: snapshot.ended.items[i].id == activeId,
                    fullPage: fullPage,
                    utcOffsetMinutes: utcOffsetMinutes,
                    onTap: () => onSelectedRequirement(snapshot.ended.items[i].id),
                  ),
                ],
              ],
            ],
          ),
        ),
        if (endedTotal > 0)
          _EndedRequirementsFooter(
            total: endedTotal,
            expanded: endedOpen,
            loading: controller.loading && endedOpen && snapshot.ended.items.isEmpty,
            onToggle: () => unawaited(controller.toggleEndedExpanded()),
          ),
      ],
    );
  }
}

class _UnassignedTasksRailRow extends StatefulWidget {
  const _UnassignedTasksRailRow({required this.count, this.onTap});

  final int count;
  final VoidCallback? onTap;

  @override
  State<_UnassignedTasksRailRow> createState() => _UnassignedTasksRailRowState();
}

class _UnassignedTasksRailRowState extends State<_UnassignedTasksRailRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final labelText = '未归入需求（${widget.count} 项进行中）';
    final bg = _hover && widget.onTap != null
        ? mix(c.fg, theme.dark ? 0.06 : 0.038, c.sessionBg, space: MixSpace.srgb)
        : const Color(0x00000000);

    return TouchHitPad(
      minWidth: 44,
      minHeight: 38,
      enabled: touch,
      child: FocusTap(
        onTap: widget.onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          container: true,
          button: widget.onTap != null,
          label: labelText,
          onTap: widget.onTap,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: widget.onTap == null || touch ? MouseCursor.defer : SystemMouseCursors.click,
            onEnter: touch ? null : (_) => setState(() => _hover = true),
            onExit: touch ? null : (_) => setState(() => _hover = false),
            child: NoSelectTap(
              key: const ValueKey('req-rail-unassigned-tasks'),
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: Container(
                padding: EdgeInsets.fromLTRB(9 * k, 7 * k, 9 * k, 7 * k),
                decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
                child: Row(
                  spacing: 6 * k,
                  children: [
                    Expanded(
                      child: Text(
                        labelText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.8, weight: FontWeight.w600, color: c.fg2),
                      ),
                    ),
                    TapIconView(TapIcon.chevronRight, size: 13 * k, color: c.mutedFg),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RequirementRailCard extends StatefulWidget {
  const _RequirementRailCard({
    super.key,
    required this.row,
    required this.snapshot,
    this.teamSummary,
    required this.selected,
    required this.fullPage,
    this.utcOffsetMinutes,
    required this.onTap,
  });

  final FlowDiagramRequirementRow row;
  final FlowDiagramSnapshot snapshot;
  final TeamSummary? teamSummary;
  final bool selected;
  final bool fullPage;
  final int? utcOffsetMinutes;
  final VoidCallback onTap;

  @override
  State<_RequirementRailCard> createState() => _RequirementRailCardState();
}

class _RequirementRailCardState extends State<_RequirementRailCard> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final row = widget.row;
    final pending = row.isPending;
    final quotaOnly = row.isQuotaWaiting;
    final asOf = widget.snapshot.asOf;

    // 只有「等你处理」與目前選中的那一列加框；其餘為無框列表列（滑過才有淡底），「等待额度恢复」不加藍框。
    final Color bg;
    final BoxBorder? border;
    if (pending) {
      bg = mix(
        c.warning,
        widget.selected ? (theme.dark ? 0.14 : 0.09) : (theme.dark ? 0.09 : 0.055),
        c.panelBg,
        space: MixSpace.srgb,
      );
      border = Border.all(
        color: mix(c.warning, widget.selected ? 0.72 : 0.45, c.border, space: MixSpace.srgb),
        width: (widget.selected ? 1.5 : 1.0) * k,
      );
    } else if (widget.selected) {
      bg = c.panelBg;
      border = Border.all(
        color: mix(c.brand, 0.75, c.border, space: MixSpace.srgb),
        width: 1.5 * k,
      );
    } else {
      bg = _hover ? mix(c.fg, theme.dark ? 0.06 : 0.038, c.sessionBg, space: MixSpace.srgb) : const Color(0x00000000);
      border = null;
    }

    final elapsedMs = row.createdAt > 0 && asOf >= row.createdAt ? (asOf - row.createdAt) : null;
    final elapsedText = elapsedMs != null
        ? (widget.fullPage ? formatFlowDuration(elapsedMs) : formatFlowRailElapsed(elapsedMs))
        : null;

    // 待處理需求且屬於目前選中快照時，可精準讀取開放關卡的等待時長；否則顯示需求總用時或「待确认」。
    String? rightTopText = elapsedText;
    if (pending) {
      if (widget.snapshot.selected?.id == row.id) {
        final openWait = widget.snapshot.selected!.nodes.where((n) => n.isOpenWait).firstOrNull;
        final waitElapsed = openWait == null ? null : flowNodeElapsedMs(openWait, asOf: asOf);
        rightTopText = waitElapsed != null ? formatFlowWaitElapsed(waitElapsed, short: true) : '等你处理';
      } else {
        final waitApprox = row.updatedAt > 0 && asOf >= row.updatedAt ? (asOf - row.updatedAt) : null;
        rightTopText = waitApprox != null ? formatFlowWaitElapsed(waitApprox, short: true) : '等你处理';
      }
    }

    final headTag = [row.id, if (row.summary != null) row.summary!].join(' · ');

    final Color headColor = pending
        ? mix(c.warning, theme.dark ? 0.92 : 0.85, c.fg, space: MixSpace.srgb)
        : widget.selected
        ? c.brand
        : quotaOnly
        ? _quotaAccent(theme)
        : c.mutedFg;

    // 底部左文：進度或額度重置時刻。
    final String bottomLeft;
    if (quotaOnly) {
      final resetClock = row.quotaResetsAt != null
          ? '预计 ${formatFlowClock(row.quotaResetsAt!, utcOffsetMinutes: widget.utcOffsetMinutes)} 重置'
          : null;
      bottomLeft = ['■ 额度已用尽', ?resetClock].join(' · ');
    } else if (row.isEnded) {
      bottomLeft = row.status == 'done' ? '已完成' : '已关闭';
    } else if (row.taskCount > 0) {
      bottomLeft = '已完成 ${row.doneCount}/${row.taskCount} 项';
    } else {
      bottomLeft = row.summary ?? '进行中';
    }

    // 若此需求即目前選中需求，提取當前參與成員色點（最多 3 顆）顯示在右下角。
    final activeOwners = <String>[];
    if (widget.snapshot.selected?.id == row.id) {
      for (final n in widget.snapshot.selected!.nodes) {
        if (n.isRunning && n.ownerId != null && !activeOwners.contains(n.ownerId!)) {
          activeOwners.add(n.ownerId!);
        }
      }
    }

    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        button: true,
        selected: widget.selected,
        label: '${row.id} ${row.title}${row.summary != null ? '，${row.summary}' : ''}',
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: touch ? MouseCursor.defer : SystemMouseCursors.click,
          onEnter: touch ? null : (_) => setState(() => _hover = true),
          onExit: touch ? null : (_) => setState(() => _hover = false),
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              padding: EdgeInsets.fromLTRB(9 * k, 7 * k, 9 * k, 7 * k),
              decoration: BoxDecoration(
                color: bg,
                border: border,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 3 * k,
                children: [
                  LayoutBuilder(
                    builder: (context, rowBox) {
                      final headStyle = TapText.sans(11.0, weight: FontWeight.w600, color: headColor);
                      final timeStyle = TapText.sans(
                        10.8,
                        weight: pending ? FontWeight.w600 : FontWeight.w400,
                        color: pending ? headColor : c.mutedFg,
                      );
                      final timeText = rightTopText;
                      if (timeText == null || !rowBox.maxWidth.isFinite) {
                        return Text(headTag, maxLines: 1, overflow: TextOverflow.ellipsis, style: headStyle);
                      }
                      final baseStyle = DefaultTextStyle.of(context).style;
                      final scaler = MediaQuery.textScalerOf(context);
                      final dir = Directionality.of(context);
                      double measure(String s, TextStyle st) {
                        final tp = TextPainter(
                          text: TextSpan(text: s, style: baseStyle.merge(st)),
                          maxLines: 1,
                          textDirection: dir,
                          textScaler: scaler,
                        )..layout(maxWidth: double.infinity);
                        final w = tp.width;
                        tp.dispose();
                        return w;
                      }

                      final headW = measure(headTag, headStyle);
                      final timeW = measure(timeText, timeStyle);
                      final gap = 6 * k;
                      if (headW + gap + timeW <= rowBox.maxWidth) {
                        return Row(
                          spacing: gap,
                          children: [
                            Expanded(
                              child: Text(headTag, maxLines: 1, overflow: TextOverflow.ellipsis, style: headStyle),
                            ),
                            Text(timeText, maxLines: 1, style: timeStyle),
                          ],
                        );
                      }
                      // 狀態文字優先完整顯示，右側時間讓位（剩餘空間不足時隱藏時間，否則縮短時間）。
                      if (headW <= rowBox.maxWidth) {
                        final rem = rowBox.maxWidth - headW - gap;
                        return Row(
                          children: [
                            Text(headTag, maxLines: 1, style: headStyle),
                            if (rem >= 18 * k) ...[
                              const Spacer(),
                              ConstrainedBox(
                                constraints: BoxConstraints(maxWidth: rem),
                                child: Text(
                                  timeText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.right,
                                  style: timeStyle,
                                ),
                              ),
                            ],
                          ],
                        );
                      }
                      return Text(headTag, maxLines: 1, overflow: TextOverflow.ellipsis, style: headStyle);
                    },
                  ),
                  Text(
                    row.title,
                    maxLines: widget.fullPage ? 2 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(12.6, weight: FontWeight.w700, color: c.fg),
                  ),
                  Row(
                    spacing: 6 * k,
                    children: [
                      Expanded(
                        child: Text(
                          bottomLeft,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(11.0, color: quotaOnly ? _quotaAccent(theme) : c.mutedFg),
                        ),
                      ),
                      if (pending)
                        () {
                          final isReworkPending =
                              (widget.snapshot.selected?.id == row.id &&
                                  widget.snapshot.selected?.openReworkGate != null) ||
                              (row.summary ?? '').contains('退回') ||
                              (row.summary ?? '').contains('返工');
                          final actionText = isReworkPending
                              ? (widget.selected ? '等你决定' : '等你决定 ›')
                              : (widget.selected ? '待确认' : '去处理 ›');
                          return Text(
                            actionText,
                            style: TapText.sans(11.0, weight: FontWeight.w600, color: headColor),
                          );
                        }()
                      else if (activeOwners.isNotEmpty)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 3 * k,
                          children: [
                            for (final oid in activeOwners.take(3))
                              MemberColorDot(
                                size: 6.5 * k,
                                isLeader: _isDiagramMemberLeader(widget.snapshot, oid, teamSummary: widget.teamSummary),
                                color: _resolveDiagramMemberColor(
                                  theme,
                                  widget.snapshot,
                                  oid,
                                  teamSummary: widget.teamSummary,
                                ),
                              ),
                          ],
                        )
                      else if (widget.fullPage)
                        TapIconView(TapIcon.chevronRight, size: 13 * k, color: c.mutedFg),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EndedRequirementsFooter extends StatefulWidget {
  const _EndedRequirementsFooter({
    required this.total,
    required this.expanded,
    required this.loading,
    required this.onToggle,
  });

  final int total;
  final bool expanded;
  final bool loading;
  final VoidCallback onToggle;

  @override
  State<_EndedRequirementsFooter> createState() => _EndedRequirementsFooterState();
}

class _EndedRequirementsFooterState extends State<_EndedRequirementsFooter> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);

    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: c.border, width: k),
        ),
      ),
      child: FocusTap(
        onTap: widget.onToggle,
        unit: k,
        child: Semantics(
          button: true,
          expanded: widget.expanded,
          label: '已完成与已关闭，${widget.total} 项',
          onTap: widget.onToggle,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: touch ? MouseCursor.defer : SystemMouseCursors.click,
            onEnter: touch ? null : (_) => setState(() => _hover = true),
            onExit: touch ? null : (_) => setState(() => _hover = false),
            child: NoSelectTap(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onToggle,
              child: Container(
                key: const ValueKey('req-rail-ended-toggle'),
                padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
                color: _hover ? mix(c.fg, theme.dark ? 0.05 : 0.03, c.sessionBg, space: MixSpace.srgb) : null,
                child: Row(
                  spacing: 4 * k,
                  children: [
                    TapIconView(
                      widget.expanded ? TapIcon.chevronDown : TapIcon.chevronRight,
                      size: 13 * k,
                      color: c.mutedFg,
                    ),
                    Expanded(
                      child: Text(
                        widget.loading ? '正在读取已结束需求…' : '已完成与已关闭',
                        style: TapText.sans(11.6, color: c.mutedFg),
                      ),
                    ),
                    Container(
                      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1 * k),
                      decoration: BoxDecoration(
                        color: mix(c.fg, theme.dark ? 0.09 : 0.06, c.panelBg, space: MixSpace.srgb),
                        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                      ),
                      child: Text(
                        '${widget.total}',
                        style: TapText.sans(10.6, weight: FontWeight.w600, color: c.mutedFg),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
