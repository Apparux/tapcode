// 統籌頁對話上方的分頁列：
// - 分頁：「对话」「团队动态」「面板」（伺服器支援面板時），未讀角標區分緊急琥珀與常規暖灰；
// - 在場成員微狀態列：復用 `overviewMemberStrip()`，電腦 ≥640px 同行置於右側零增高呈現 5–6 顆微晶片 + `+N`，
//   手機為 30px 輕量橫向捲動條（全體空閒或離開時自動收起）；點晶片彈 280px 暖紙速覽浮卡，`Shift+点` 直接 `@他`。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../logic/anchor_place.dart';
import '../../logic/team.dart';
import '../../logic/team_dashboard_overview.dart'
    show OverviewMemberChip, OverviewMemberStrip, OverviewMemberTone, overviewMemberStrip;
import '../../logic/team_session.dart' show LeaderTab;
import '../../logic/team_timeline.dart' show TeamFlowMode;
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/controls.dart' show TapButton, TouchHitPad, mix;
import '../../ui/float_portal.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/segmented_switch.dart';
import '../../ui/theme_part.dart';
import '../../ui/theme_surface.dart';
import '../../ui/ui_scale.dart';
import 'team_inspector.dart' show TeamInspectorTab;
import 'team_lead.dart' show TeamLead, TeamLeadScope;
import 'team_member_avatar.dart';
import 'team_member_status.dart';
import 'team_tap.dart';

/// 三頁制下「需求」分頁右上角的三種視圖模式：「按需求」流程圖、「按时间」時間線／織線、「动态」成員群聊動態。
enum DemandSubMode { byRequirement, byTime, activity }

class TeamLeadTabs extends StatelessWidget {
  const TeamLeadTabs({
    super.key,
    required this.tab,
    required this.unread,
    required this.onSelect,
    this.dashboard = false,
    this.urgentUnread,
  });

  final LeaderTab tab;

  /// 「团队动态」的未讀數（0 時不寫）。
  final int unread;
  final ValueChanged<LeaderTab> onSelect;

  /// 伺服器有面板（`capabilities.teamDashboard`）時加第三個分頁「面板」。
  final bool dashboard;

  /// 未讀是否含緊急項目（省略時自動從 [TeamLeadScope] 讀取）。
  final bool? urgentUnread;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final lead = TeamLeadScope.maybeOf(context);
    if (lead != null && lead.canFlowDiagram) {
      final isDemandGroup = tab == LeaderTab.flow || tab == LeaderTab.team;
      final topTab = isDemandGroup ? LeaderTab.flow : tab;
      final flowPending = lead.flowPendingCount;
      final subMode = tab == LeaderTab.team
          ? DemandSubMode.activity
          : (lead.canTimeline && lead.flowMode == TeamFlowMode.byTime
                ? DemandSubMode.byTime
                : DemandSubMode.byRequirement);

      return RepaintBoundary(
        child: Semantics(
          label: '团队视图分页',
          explicitChildNodes: true,
          child: LayoutBuilder(
            builder: (context, box) {
              final widthCss = box.maxWidth.isFinite ? box.maxWidth / k : 1280.0;
              // 手機 390 寬同時容納兩條切換條：寬度較緊時只縮小左右留白，不縮小字號。
              final barPadH = (widthCss < 440 ? 6.0 : 12.0) * k;
              final double? segHPad = widthCss < 365 ? 5.0 : (widthCss < 440 ? 6.5 : null);

              return Container(
                key: const ValueKey('team-lead-three-tabs-bar'),
                padding: EdgeInsets.symmetric(horizontal: barPadH, vertical: 5 * k),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(color: c.border, width: k),
                  ),
                ),
                child: Row(
                  children: [
                    SegmentedSwitch<LeaderTab>(
                      semanticsLabel: '统筹对话的分页',
                      value: topTab,
                      horizontalPad: segHPad,
                      onChanged: (selectedTop) {
                        if (selectedTop == LeaderTab.flow && isDemandGroup) return;
                        onSelect(selectedTop);
                      },
                      items: [
                        const SegmentedSwitchItem(
                          value: LeaderTab.chat,
                          label: '对话',
                          itemKey: ValueKey('leader-tab:chat'),
                        ),
                        SegmentedSwitchItem(
                          value: LeaderTab.flow,
                          label: '需求',
                          badgeCount: flowPending,
                          badgeWarning: true,
                          semanticsLabel: flowPending > 0 ? '需求，$flowPending 项待处理' : '需求',
                          itemKey: const ValueKey('leader-tab:flow'),
                        ),
                        if (dashboard)
                          const SegmentedSwitchItem(
                            value: LeaderTab.dashboard,
                            label: '统计',
                            itemKey: ValueKey('leader-tab:dashboard'),
                          ),
                      ],
                    ),
                    const Spacer(),
                    if (isDemandGroup)
                      SegmentedSwitch<DemandSubMode>(
                        semanticsLabel: '需求视图模式切换',
                        value: subMode,
                        horizontalPad: segHPad,
                        onChanged: (mode) {
                          switch (mode) {
                            case DemandSubMode.byRequirement:
                              lead.setFlowMode(TeamFlowMode.byRequirement);
                              onSelect(LeaderTab.flow);
                            case DemandSubMode.byTime:
                              lead.setFlowMode(TeamFlowMode.byTime);
                              onSelect(LeaderTab.flow);
                            case DemandSubMode.activity:
                              onSelect(LeaderTab.team);
                          }
                        },
                        items: [
                          const SegmentedSwitchItem(
                            value: DemandSubMode.byRequirement,
                            label: '按需求',
                            itemKey: ValueKey('flow-mode:byRequirement'),
                          ),
                          if (lead.canTimeline)
                            const SegmentedSwitchItem(
                              value: DemandSubMode.byTime,
                              label: '按时间',
                              itemKey: ValueKey('flow-mode:byTime'),
                            ),
                          SegmentedSwitchItem(
                            value: DemandSubMode.activity,
                            label: '动态',
                            badgeCount: unread,
                            badgeWarning: false,
                            semanticsLabel: unread > 0 ? '动态，$unread 条未读' : '动态',
                            itemKey: const ValueKey('flow-mode:activity'),
                          ),
                        ],
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      );
    }

    final urgent = urgentUnread ?? lead?.hasUrgentUnread ?? false;

    final OverviewMemberStrip? strip = (lead != null && lead.summary != null)
        ? overviewMemberStrip(team: lead.summary, pendingParts: lead.pendingParts, memberCli: lead.memberCli)
        : null;

    Widget item(LeaderTab value, String label, {int count = 0}) {
      final selected = tab == value;
      final badgeBg = urgent ? mix(c.warning, 0.18, c.bg) : c.muted;
      final badgeFg = urgent ? c.warning : c.mutedFg;
      return TouchHitPad(
        enabled: touch,
        minWidth: 36,
        minHeight: 36,
        child: TeamTap(
          key: ValueKey('leader-tab:${value.name}'),
          label: count > 0 ? '$label，$count 条未读' : label,
          onTap: () => onSelect(value),
          selected: selected,
          radius: TapSizes.radiusSm * k,
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 4 * k),
            decoration: BoxDecoration(
              color: selected ? c.brandSoft : null,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 5 * k,
              children: [
                Text(
                  label,
                  style: TapText.sans(
                    12.0714,
                    weight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? c.brand : c.mutedFg,
                  ),
                ),
                if (count > 0)
                  Container(
                    key: const ValueKey('team-lead-unread'),
                    constraints: BoxConstraints(minWidth: 16 * k),
                    padding: EdgeInsets.symmetric(horizontal: 5 * k),
                    decoration: BoxDecoration(color: badgeBg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
                    child: Text(
                      count > 99 ? '99+' : '$count',
                      textAlign: TextAlign.center,
                      style: TapText.sans(10.4, height: 15.0, weight: FontWeight.w600, color: badgeFg),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    final tabsRow = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4 * k,
      children: [
        item(LeaderTab.chat, '对话'),
        item(LeaderTab.flow, '流程'),
        item(LeaderTab.team, '团队动态', count: unread),
        if (dashboard) item(LeaderTab.dashboard, '面板'),
      ],
    );

    final body = LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 640;
        final hasStrip = lead != null && strip != null && !strip.isEmpty;
        final hasTeamFilters = lead != null && lead.summary != null && tab == LeaderTab.team && lead.controller.loaded;
        final hasActiveMobileStrip =
            hasStrip && strip.items.any((m) => m.tone != OverviewMemberTone.idle && m.tone != OverviewMemberTone.away);

        if (wide && (hasStrip || hasTeamFilters)) {
          final singleRowDynamic =
              hasTeamFilters && (!hasStrip ? constraints.maxWidth >= 780 : constraints.maxWidth >= 1120);
          if (!hasTeamFilters || singleRowDynamic) {
            return Padding(
              padding: EdgeInsets.fromLTRB(12 * k, (touch ? 4 : 6) * k, 12 * k, 2 * k),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                spacing: 10 * k,
                children: [
                  tabsRow,
                  Container(width: k, height: 14 * k, color: c.border),
                  if (hasTeamFilters) lead.buildChatControls(context, inline: true),
                  if (hasStrip)
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: _PresenceStripRow(lead: lead, strip: strip, compact: false),
                      ),
                    )
                  else
                    const Spacer(),
                ],
              ),
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(12 * k, (touch ? 4 : 6) * k, 12 * k, 2 * k),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: 10 * k,
                  children: [
                    tabsRow,
                    if (hasStrip) ...[
                      Container(width: k, height: 14 * k, color: c.border),
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: _PresenceStripRow(lead: lead, strip: strip, compact: false),
                        ),
                      ),
                    ] else
                      const Spacer(),
                  ],
                ),
              ),
              lead.buildChatControls(context, inline: false),
            ],
          );
        }

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.only(top: (touch ? 4 : 6) * k, bottom: 2 * k),
              child: Center(child: tabsRow),
            ),
            if (!wide && tab == LeaderTab.chat && hasActiveMobileStrip)
              SizedBox(
                key: const ValueKey('team-presence-strip-mobile'),
                height: 30 * k,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 10 * k),
                  child: _PresenceStripRow(lead: lead, strip: strip, compact: true),
                ),
              )
            else if (!wide && hasTeamFilters)
              lead.buildChatControls(context, inline: false),
          ],
        );
      },
    );

    return RepaintBoundary(
      child: Semantics(label: '统筹对话的分页', explicitChildNodes: true, child: body),
    );
  }
}

class _PresenceStripRow extends StatelessWidget {
  const _PresenceStripRow({required this.lead, required this.strip, required this.compact});

  final TeamLead lead;
  final OverviewMemberStrip strip;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);

    Widget overflowPill(int count) => TouchHitPad(
      enabled: touch,
      minWidth: 36,
      minHeight: 36,
      child: FocusTap(
        onTap: () => lead.openInspector(TeamInspectorTab.members),
        radius: TapSizes.radiusPill,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          label: '另有 $count 位成员，查看全部成员',
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: () => lead.openInspector(TeamInspectorTab.members),
            child: Container(
              height: 22 * k,
              padding: EdgeInsets.symmetric(horizontal: 7 * k),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: c.muted,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              ),
              child: Text(
                '+$count',
                style: TapText.mono(10.2, height: 14.0, weight: FontWeight.w600, color: c.mutedFg),
              ),
            ),
          ),
        ),
      ),
    );

    if (!compact) {
      return LayoutBuilder(
        builder: (context, constraints) {
          final all = strip.items;
          final slotW = 105 * k;
          final plusW = 42 * k;
          var limit = OverviewMemberStrip.maxVisible;
          if (constraints.maxWidth.isFinite) {
            final maxAll = (constraints.maxWidth / slotW).floor();
            if (maxAll < all.length) {
              limit = math.min(limit, math.max(0, ((constraints.maxWidth - plusW) / slotW).floor()));
            }
            if (limit == 0 && constraints.maxWidth < plusW) return const SizedBox.shrink();
          }
          final shown = all.length <= limit ? all : all.sublist(0, limit);
          final extra = all.length - shown.length;
          return Row(
            key: const ValueKey('team-presence-strip'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: 5 * k,
            children: [
              for (final chip in shown)
                _PresenceMemberChip(
                  key: ValueKey('presence-chip:${chip.sessionId}'),
                  lead: lead,
                  chip: chip,
                  compact: false,
                ),
              if (extra > 0) overflowPill(extra),
            ],
          );
        },
      );
    }

    final visible = strip.visible;
    final overflow = strip.overflow;
    return SingleChildScrollView(
      key: const ValueKey('team-presence-strip'),
      scrollDirection: Axis.horizontal,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        spacing: 5 * k,
        children: [
          for (final chip in visible)
            _PresenceMemberChip(
              key: ValueKey('presence-chip:${chip.sessionId}'),
              lead: lead,
              chip: chip,
              compact: compact,
            ),
          if (overflow > 0) overflowPill(overflow),
        ],
      ),
    );
  }
}

Color _presenceToneColor(TapColors c, OverviewMemberTone tone) => switch (tone) {
  OverviewMemberTone.waitingApproval => c.warning,
  OverviewMemberTone.stuckCritical => c.destructive,
  OverviewMemberTone.stuckSoft => c.warning,
  OverviewMemberTone.working => c.success,
  OverviewMemberTone.idle || OverviewMemberTone.away => c.mutedFg,
};

class _PresenceMemberChip extends StatefulWidget {
  const _PresenceMemberChip({super.key, required this.lead, required this.chip, required this.compact});

  final TeamLead lead;
  final OverviewMemberChip chip;
  final bool compact;

  @override
  State<_PresenceMemberChip> createState() => _PresenceMemberChipState();
}

class _PresenceMemberChipState extends State<_PresenceMemberChip> with SingleTickerProviderStateMixin {
  final _portal = FloatPortalController();
  late final _enter = AnimationController(vsync: this, duration: TapMotion.fast);
  final _group = Object();
  var _open = false;
  var _listening = false;
  Size? _screen;

  TeamMember? get _member => widget.lead.summary?.memberBySession(widget.chip.sessionId);

  void _sync() {
    if (!mounted) return;
    if (_open && _member != null && !_portal.isShowing) {
      _portal.show();
      _enter.forward(from: 0);
      _listen(true);
    } else if ((!_open || _member == null) && _portal.isShowing) {
      _portal.hide();
      _listen(false);
    }
  }

  void _listen(bool on) {
    if (on == _listening) return;
    _listening = on;
    on
        ? FocusManager.instance.addEarlyKeyEventHandler(_escape)
        : FocusManager.instance.removeEarlyKeyEventHandler(_escape);
  }

  KeyEventResult _escape(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) return KeyEventResult.ignored;
    _close();
    return KeyEventResult.handled;
  }

  void _close() {
    if (!_open) return;
    setState(() => _open = false);
    _sync();
  }

  void _onTap() {
    final member = _member;
    if (member == null) return;
    if (HardwareKeyboard.instance.isShiftPressed && !member.isLeadershipSeat) {
      _close();
      widget.lead.mentionMember(member, taskCode: member.taskCode);
      return;
    }
    setState(() => _open = !_open);
    _sync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final size = MediaQuery.sizeOf(context);
    final changed = _screen != null && _screen != size;
    _screen = size;
    if ((changed || !TickerMode.valuesOf(context).enabled) && _open) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _close();
      });
    }
  }

  @override
  void dispose() {
    _listen(false);
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final chip = widget.chip;
    final dot = _presenceToneColor(c, chip.tone);
    final away = chip.tone == OverviewMemberTone.away;
    final alert =
        chip.tone == OverviewMemberTone.waitingApproval ||
        chip.tone == OverviewMemberTone.stuckCritical ||
        chip.tone == OverviewMemberTone.stuckSoft;
    final bg = _open
        ? c.muted
        : alert
        ? mix(dot, 0.11, c.panelBg)
        : c.panelBg;
    final borderColor = _open
        ? mix(c.brand, 0.35, c.border)
        : alert
        ? mix(dot, 0.35, c.border)
        : c.border;

    final pill = Container(
      height: 22 * k,
      constraints: BoxConstraints(maxWidth: 100 * k),
      padding: EdgeInsets.symmetric(horizontal: 7 * k),
      decoration: BoxDecoration(
        color: bg,
        border: Border.all(color: borderColor, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5 * k,
        children: [
          // 頭像說是誰，右下角的點說狀態。
          SizedBox.square(
            dimension: 16 * k,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                if (_member case final member?)
                  Opacity(
                    opacity: away ? 0.65 : 1.0,
                    child: TeamMemberAvatar(
                      member: member,
                      team: widget.lead.summary,
                      size: 16 * k,
                      surface: c.panelBg,
                    ),
                  ),
                Positioned(
                  right: -1.5 * k,
                  bottom: -1.5 * k,
                  child: Container(
                    width: 5.5 * k,
                    height: 5.5 * k,
                    decoration: BoxDecoration(
                      color: dot,
                      shape: BoxShape.circle,
                      boxShadow: [BoxShadow(color: bg, spreadRadius: 1.2 * k)],
                    ),
                  ),
                ),
              ],
            ),
          ),
          Flexible(
            child: Opacity(
              opacity: away ? 0.65 : 1.0,
              child: Text(
                chip.displayName,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(
                  10.8,
                  height: 14.5,
                  weight: alert ? FontWeight.w600 : FontWeight.w500,
                  color: away ? c.mutedFg : c.fg2,
                ),
              ),
            ),
          ),
        ],
      ),
    );

    return FloatPortal.layoutBuilder(
      controller: _portal,
      onPop: _close,
      overlayChildBuilder: _buildPopover,
      child: TapRegion(
        groupId: _group,
        child: TouchHitPad(
          enabled: touch,
          minWidth: 36,
          minHeight: 36,
          child: FocusTap(
            onTap: _onTap,
            radius: TapSizes.radiusPill,
            unit: k,
            child: Semantics(
              container: true,
              button: true,
              label: '${chip.displayName}，${chip.statusLabel}，点击查看速览',
              excludeSemantics: true,
              onTap: _onTap,
              child: NoSelectTap(behavior: HitTestBehavior.opaque, onTap: _onTap, child: pill),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context, OverlayChildLayoutInfo layout) {
    final member = _member;
    if (member == null) return const SizedBox.shrink();
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final lead = widget.lead;
    final chip = widget.chip;
    final dot = _presenceToneColor(c, chip.tone);
    final standby = member.isStandby || member.sessionId.startsWith('pending:');
    final isCurrentLeader = member.sessionId == lead.screenSessionId;
    final progress = visibleMemberProgress(member);
    final taskLine = [?member.taskCode, ?member.taskTitle].where((s) => s.isNotEmpty).join(' ');

    final anchor = MatrixUtils.transformRect(layout.childPaintTransform, Offset.zero & layout.childSize);
    final overlay = layout.overlaySize;
    final media = MediaQuery.paddingOf(context);
    final width = math.min(280.0 * k, overlay.width - 16 * k);
    final place = anchorPlace(
      rect: (top: anchor.top, bottom: anchor.bottom, left: anchor.left),
      natural: 220.0,
      width: width,
      visible: (top: media.top, bottom: overlay.height - media.bottom),
      shift: 0,
      clientWidth: overlay.width,
    );
    final curve = CurvedAnimation(parent: _enter, curve: tapEase);

    return Positioned(
      left: place.left,
      top: place.down ? place.top : null,
      bottom: place.down ? null : overlay.height - (place.top + place.height),
      width: width,
      child: TapRegion(
        groupId: _group,
        onTapOutside: (_) => _close(),
        child: TextFieldTapRegion(
          child: FadeTransition(
            opacity: panelGlass(context) ? kAlwaysCompleteAnimation : curve,
            child: SlideTransition(
              position: Tween(begin: Offset(0, place.down ? -0.03 : 0.03), end: Offset.zero).animate(curve),
              child: Semantics(
                container: true,
                explicitChildNodes: true,
                label: '${member.displayName} 速览',
                child: ThemePart(
                  part: 'popover',
                  effects: false,
                  builder: (context, part) => GlassContainer(
                    fade: curve,
                    padding: EdgeInsets.all(12 * k),
                    decoration: PartSurface(
                      part,
                      paint: ThemePaints.of(context).panel,
                      color: c.panelBg,
                      border: Border.all(color: c.border, width: k),
                      radius: BorderRadius.circular(TapSizes.radiusLg * k),
                      shadows: theme.shadows.shadowFloat,
                      inset: theme.shadows.floatInset,
                      current: c.fg,
                      scale: k,
                    ).decoration(context),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 8 * k,
                      children: [
                        Row(
                          spacing: 7 * k,
                          children: [
                            TeamMemberAvatar(member: member, team: lead.summary, size: 22 * k, surface: c.panelBg),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                spacing: 1 * k,
                                children: [
                                  Text(
                                    member.displayName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TapText.sans(12.4, height: 17.0, weight: FontWeight.w600, color: c.fg),
                                  ),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    spacing: 4 * k,
                                    children: [
                                      Container(
                                        width: 5.5 * k,
                                        height: 5.5 * k,
                                        decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
                                      ),
                                      Flexible(
                                        child: Text(
                                          chip.statusLabel,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TapText.sans(10.8, height: 14.5, weight: FontWeight.w500, color: dot),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            TouchHitPad(
                              enabled: touch,
                              minWidth: 36,
                              minHeight: 36,
                              child: Semantics(
                                container: true,
                                button: true,
                                label: '关闭速览',
                                excludeSemantics: true,
                                onTap: _close,
                                child: NoSelectTap(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: _close,
                                  child: Padding(
                                    padding: EdgeInsets.all(3 * k),
                                    child: TapIconView(TapIcon.x, size: 13 * k, color: c.mutedFg),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (taskLine.isNotEmpty)
                          Text(
                            taskLine,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(11.4, height: 16.0, color: c.fg2),
                          ),
                        if (progress != null)
                          Container(
                            padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
                            decoration: BoxDecoration(
                              color: c.surface,
                              border: Border.all(color: c.border, width: k),
                              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                            ),
                            child: Text(
                              progress.summary,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(11.0, height: 15.5, color: c.fg2),
                            ),
                          ),
                        TeamMemberStatusInline(member: member, quota: lead.quota),
                        Wrap(
                          spacing: 6 * k,
                          runSpacing: 6 * k,
                          children: [
                            if (chip.tone == OverviewMemberTone.waitingApproval && !isCurrentLeader)
                              TapButton(
                                label: '去处理',
                                small: true,
                                primary: true,
                                onPressed: () {
                                  _close();
                                  lead.showPendingMember(member.sessionId);
                                },
                              ),
                            if (!member.isLeadershipSeat)
                              TapButton(
                                label: '@ 发消息',
                                small: true,
                                onPressed: () {
                                  _close();
                                  lead.mentionMember(member, taskCode: member.taskCode);
                                },
                              ),
                            if (!standby && !member.isLeadershipSeat)
                              TapButton(
                                label: '过程',
                                small: true,
                                onPressed: () {
                                  _close();
                                  lead.openProcess(member, lead.latestCard(member.sessionId));
                                },
                              ),
                            if (member.needsWake && !isCurrentLeader)
                              TapButton(
                                label: '唤醒',
                                small: true,
                                busy: lead.controller.wakingMembers.contains(member.sessionId),
                                onPressed: lead.controller.wakingMembers.contains(member.sessionId)
                                    ? null
                                    : () {
                                        _close();
                                        unawaited(lead.ops.wakeMember(member));
                                      },
                              )
                            else if (!standby && !isCurrentLeader)
                              TapButton(
                                label: '会话',
                                small: true,
                                onPressed: () {
                                  _close();
                                  lead.setup.onOpenSession(member.sessionId);
                                },
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
