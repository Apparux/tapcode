// 團隊模式的統籌會話頁：狀態列的團隊項目與「团队现场」。
// - 狀態列：「● 3/6」（活躍人數照 [teamActiveCount]，工作中或等你回應才算，跟側欄同一個口徑）、「任务 2/5」、有進行中或
//   排隊中的驗證時「验证 N」、有要你處理的時琥珀色「N 待处理」。手機只放「3/6」，有待處理時旁邊一個琥珀點，其他放進浮層。
// - 「团队现场」：照狀態列的小框（StatusPopover，往上冒出；手機一樣浮在按鈕旁，不從底部彈出）。所有成員照順序（統籌第一）：
//   像素角色、名稱、模型與強度、狀態、上下文與額度圖示（[TeamMemberStatusInline]，額度一律照它算，不另外查）、目前的任務、
//   異常。點一列跳到那位成員最新的一張卡片（沒有時說明，不喚醒成員）；右邊「过程」「会话」是另外的操作。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../logic/team.dart';
import '../../logic/team_session.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TouchHitPad, mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/status_popover.dart';
import '../../ui/ui_scale.dart';
import '../session/conversation.dart' show chatLatest;
import 'team_bubble.dart' show memberStateColor;
import 'team_inspector.dart' show TeamInspectorTab;
import 'team_lead.dart';
import 'team_member_detail.dart' show debugVacationNowLocal, debugVacationUtcOffset;
import 'team_member_avatar.dart';
import 'team_member_status.dart';
import 'team_tap.dart';
import 'team_watchdog.dart';
import 'member_cli_scope.dart' show memberStateText, memberStateTint;

/// 狀態列上的團隊項目分成三段：活躍人數、任務與驗證（擠的時候狀態列先把這一段收起）、「N 待处理」。
enum TeamStatusSection { live, extra, pending }

/// 狀態列上的團隊項目（[TeamLead] 的資料）。點「3/6」打開「团队现场」。[section] 是 null 時三段一起畫；狀態列分三段放，
/// 擠的時候才能只收任務與驗證。手機只有活躍人數那一段（待處理是旁邊的琥珀點），另外兩段不畫。
class TeamStatusItems extends StatelessWidget {
  const TeamStatusItems({
    super.key,
    this.section,
    required this.lead,
    required this.open,
    required this.onToggle,
    required this.onClose,
    required this.onPending,
  });

  final TeamStatusSection? section;
  final TeamLead lead;

  /// 「团队现场」開著。
  final bool open;
  final VoidCallback onToggle;
  final VoidCallback onClose;

  /// 「N 待处理」：捲到對話最下面那一疊。
  final VoidCallback onPending;

  @override
  Widget build(BuildContext context) {
    final team = lead.summary;
    if (team == null) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final section = this.section;
    final active = teamActiveCount(team);
    final total = team.activeMembers.length;
    final alerts = lead.canFlowDiagram ? lead.outsideFlowPendingCount : lead.pendingCount;
    final openReqCount = lead.canFlowDiagram ? lead.openRequirementCount : null;
    final progress = lead.controller.loaded
        ? teamTaskProgress(lead.controller.tasks)
        : (done: team.stats.doneTasks, total: team.stats.totalTasks);
    final verifying = team.stats.verifyRunning + team.stats.verifyQueued;
    final touch = UiScale.touchOf(context);
    final meta = TapText.sans(11.6, height: 16.0, color: c.mutedFg);
    Widget chip({required String label, required Widget child, VoidCallback? onTap, bool selected = false}) =>
        TouchHitPad(
          enabled: touch,
          minWidth: 36,
          minHeight: 36,
          child: NoSelectTap(
            onTap: onTap,
            child: Semantics(
              button: true,
              label: label,
              excludeSemantics: true,
              child: Container(
                constraints: BoxConstraints(minHeight: touch ? 32 : 24 * px),
                padding: EdgeInsets.symmetric(horizontal: 6 * px),
                decoration: BoxDecoration(
                  color: selected ? c.muted : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm),
                ),
                alignment: Alignment.center,
                child: child,
              ),
            ),
          ),
        );
    final live = StatusPopover(
      name: '团队现场',
      width: 340,
      open: open,
      onClose: onClose,
      builder: (context, close) => TeamLivePanel(lead: lead, close: close, onPending: onPending),
      child: chip(
        label: '团队现场：$active/$total 活跃${alerts > 0 ? '，$alerts 项待处理' : ''}',
        selected: open,
        onTap: onToggle,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 4 * px,
          children: [
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(color: active > 0 ? c.success : c.mutedFg, shape: BoxShape.circle),
            ),
            Text(mobile ? '$active/$total' : '$active/$total 活跃', style: meta.copyWith(color: c.fg2)),
            if (mobile && alerts > 0 && section == TeamStatusSection.live)
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
              ),
          ],
        ),
      ),
    );
    final pending = alerts > 0
        ? chip(
            label: '$alerts 项待处理',
            onTap: onPending,
            child: Container(
              padding: mobile ? EdgeInsets.symmetric(horizontal: 6 * px, vertical: 2 * px) : EdgeInsets.zero,
              decoration: mobile
                  ? BoxDecoration(
                      color: mix(c.warning, 0.14, c.bg),
                      borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                    )
                  : null,
              child: Text(
                '$alerts 待处理',
                style: meta.copyWith(color: c.warning, fontWeight: tapWeight(FontWeight.w600)),
              ),
            ),
          )
        : null;
    Widget row(List<Widget> children) => Row(mainAxisSize: MainAxisSize.min, spacing: 4 * px, children: children);
    if (mobile) {
      final mobileReqChip = (openReqCount != null && openReqCount > 0)
          ? chip(
              label: '需求 $openReqCount 项进行中，查看需求',
              onTap: () => lead.showTab(LeaderTab.flow),
              child: Text('$openReqCount 项进行中', style: meta),
            )
          : null;
      return switch (section) {
        TeamStatusSection.live => mobileReqChip == null ? live : row([live, mobileReqChip]),
        TeamStatusSection.pending => pending ?? const SizedBox.shrink(),
        TeamStatusSection.extra => const SizedBox.shrink(),
        null => row([live, ?mobileReqChip, ?pending]),
      };
    }
    if (section == TeamStatusSection.live) return live;
    final extra = [
      if (openReqCount != null && openReqCount > 0)
        chip(
          label: '需求 $openReqCount 项进行中，查看需求',
          onTap: () => lead.showTab(LeaderTab.flow),
          child: Text('需求 $openReqCount 进行中', style: meta),
        )
      else if (progress.total > 0)
        chip(
          label: '任务 ${progress.done}/${progress.total}，查看任务',
          onTap: () => lead.openInspector(TeamInspectorTab.tasks),
          child: Text('任务 ${progress.done}/${progress.total}', style: meta),
        ),
      if (verifying > 0 && lead.space.capabilities['teamVerify'] == true)
        chip(
          label: '验证 $verifying 项进行中，查看验证',
          onTap: () => lead.openInspector(TeamInspectorTab.verify),
          child: Text('验证 $verifying', style: meta.copyWith(color: c.brand)),
        ),
    ];
    return switch (section) {
      TeamStatusSection.extra => extra.isEmpty ? const SizedBox.shrink() : row(extra),
      TeamStatusSection.pending => pending ?? const SizedBox.shrink(),
      _ => row([live, ...extra, ?pending]),
    };
  }
}

/// 「团队现场」的內容。
class TeamLivePanel extends StatefulWidget {
  const TeamLivePanel({super.key, required this.lead, required this.close, required this.onPending});

  final TeamLead lead;
  final VoidCallback close;
  final VoidCallback onPending;

  @override
  State<TeamLivePanel> createState() => _TeamLivePanelState();
}

class _TeamLivePanelState extends State<TeamLivePanel> {
  /// 已展開「已休假（N）」分組的團隊 ID（預設折疊；摘要輪詢刷新時不重置）。
  final _vacationOpenByTeam = <String>{};

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.lead,
    builder: (context, _) {
      final lead = widget.lead;
      final close = widget.close;
      final onPending = widget.onPending;
      final team = lead.summary;
      if (team == null) return const SizedBox.shrink();
      final c = TapTheme.colorsOf(context);
      final px = cssPx(context);
      final members = [...team.activeMembers]..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
      final split = splitTeamMembersByVacation(members, team, canLeaderLeave: lead.canLeaderLeave);
      final vacationOpen = _vacationOpenByTeam.contains(team.id);
      final vacationAlerts = vacationGroupAlerts(split.onVacation);
      final vacationAlertColor = vacationAlerts.destructive ? c.destructive : c.warning;
      final active = teamActiveCount(team);
      final sessionById = {for (final s in lead.space.sessions) s.id: s};
      final waiting = team.activeMembers.where((member) {
        if (member.isWaitingApproval) return true;
        final session = sessionById[member.sessionId];
        return session != null && session.status == 'running' && session.cli?.state == 'waiting';
      }).length;
      final alerts = lead.canFlowDiagram ? lead.attentionCount : lead.pendingCount;
      final nowMs = clock.now().millisecondsSinceEpoch;
      final banner = lead.canWatchdog ? leaderWatchdogBannerInfo(team.watchdog, now: nowMs) : null;
      final leadMember = lead.leader;
      final progress = teamTaskProgress(lead.controller.tasks);
      final verifying = team.stats.verifyRunning + team.stats.verifyQueued;
      final touch = UiScale.touchOf(context);
      final meta = TapText.sans(11.0, height: 15.0, color: c.mutedFg);
      final link = TapText.sans(11.4, height: 16.0, color: c.brand);
      Widget linkButton(String text, {Color? color, required VoidCallback onTap}) => TouchHitPad(
        enabled: touch,
        minWidth: 36,
        minHeight: 36,
        child: NoSelectTap(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: touch ? 36 : 0),
            alignment: Alignment.centerLeft,
            padding: EdgeInsets.symmetric(horizontal: 2 * px, vertical: touch ? 6 : 2 * px),
            child: Text(text, style: color == null ? link : link.copyWith(color: color)),
          ),
        ),
      );
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PopHead('团队现场', trailing: Text(['$active 人活跃', if (waiting > 0) '$waiting 人等你'].join(' · '), style: meta)),
          Padding(
            padding: EdgeInsets.fromLTRB(8 * px, 0, 8 * px, 6 * px),
            child: Wrap(
              spacing: 12 * px,
              runSpacing: 4 * px,
              children: [
                linkButton(
                  '任务 ${progress.done}/${progress.total} ›',
                  onTap: () {
                    close();
                    lead.openInspector(TeamInspectorTab.tasks);
                  },
                ),
                if (lead.space.capabilities['teamVerify'] == true)
                  linkButton(
                    verifying > 0 ? '验证 $verifying 项进行中 ›' : '验证 ›',
                    onTap: () {
                      close();
                      lead.openInspector(TeamInspectorTab.verify);
                    },
                  ),
                if (alerts > 0)
                  linkButton(
                    '$alerts 项待处理 ›',
                    color: c.warning,
                    onTap: () {
                      close();
                      onPending();
                    },
                  ),
              ],
            ),
          ),
          if (lead.canLeaderLeave && team.allRegularMembersOnVacation && UiScale.mobileOf(context))
            Padding(
              padding: EdgeInsets.fromLTRB(8 * px, 0, 8 * px, 6 * px),
              child: Text(
                teamAllMembersOnVacationText,
                style: TapText.sans(11.2, height: 16.0, weight: FontWeight.w500, color: c.warning),
              ),
            ),
          if (banner != null)
            Padding(
              padding: EdgeInsets.fromLTRB(8 * px, 0, 8 * px, 6 * px),
              child: TeamLeaderWatchdogBanner(
                info: banner,
                wakingLeader: leadMember != null && lead.controller.wakingMembers.contains(leadMember.sessionId),
                onWakeLeader: leadMember != null
                    ? () {
                        close();
                        unawaited(lead.ops.wakeMember(leadMember));
                      }
                    : null,
                onInspectMembers: () {
                  close();
                  lead.openInspector(TeamInspectorTab.members);
                },
                onInspectQueue: () {
                  close();
                  lead.show(chatLatest, tab: LeaderTab.chat);
                },
              ),
            ),
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final member in split.onDuty)
                    _MemberRow(
                      key: ValueKey('live-member:${team.id}:${member.sessionId}'),
                      lead: lead,
                      member: member,
                      close: close,
                    ),
                  if (split.onVacation.isNotEmpty) ...[
                    Padding(
                      padding: EdgeInsets.only(top: split.onDuty.isNotEmpty ? 4 * px : 0),
                      child: TeamTap(
                        key: ValueKey('live-vacation-group:${team.id}'),
                        label: vacationGroupSemanticsLabel(
                          split.onVacation.length,
                          open: vacationOpen,
                          alertCount: vacationAlerts.total,
                        ),
                        minSize: touch ? 36 : null,
                        radius: TapSizes.radiusSm * px,
                        onTap: () => setState(() {
                          if (!_vacationOpenByTeam.remove(team.id)) _vacationOpenByTeam.add(team.id);
                        }),
                        child: Padding(
                          padding: EdgeInsets.symmetric(horizontal: 8 * px, vertical: touch ? 8 : 6 * px),
                          child: Row(
                            spacing: 6 * px,
                            children: [
                              TapIconView(
                                vacationOpen ? TapIcon.chevronDown : TapIcon.chevronRight,
                                size: 13 * px,
                                color: c.mutedFg,
                              ),
                              Expanded(
                                child: Text(
                                  '已休假（${split.onVacation.length}）',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(11.2, height: 15.5, weight: FontWeight.w600, color: c.mutedFg),
                                ),
                              ),
                              if (!vacationOpen && vacationAlerts.total > 0) ...[
                                Container(
                                  width: 6 * px,
                                  height: 6 * px,
                                  decoration: BoxDecoration(color: vacationAlertColor, shape: BoxShape.circle),
                                ),
                                Text(
                                  '${vacationAlerts.total}',
                                  style: TapText.mono(
                                    10.2,
                                    height: 14.0,
                                    weight: FontWeight.w600,
                                    color: vacationAlertColor,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (vacationOpen)
                      for (final member in split.onVacation)
                        _MemberRow(
                          key: ValueKey('live-member:${team.id}:${member.sessionId}'),
                          lead: lead,
                          member: member,
                          close: close,
                        ),
                  ],
                ],
              ),
            ),
          ),
          Container(
            margin: EdgeInsets.only(top: 4 * px),
            padding: EdgeInsets.fromLTRB(8 * px, 6 * px, 8 * px, 2 * px),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: c.border, width: px),
              ),
            ),
            child: Wrap(
              spacing: 12 * px,
              runSpacing: 4 * px,
              children: [
                linkButton(
                  '成员与角色说明 ›',
                  onTap: () {
                    close();
                    lead.openInspector(TeamInspectorTab.members);
                  },
                ),
                linkButton(
                  '添加成员 ›',
                  onTap: () {
                    close();
                    lead.ops.openAddMemberSheet(team);
                  },
                ),
                linkButton(
                  '团队设置 ›',
                  onTap: () {
                    close();
                    lead.ops.openManageSheet(team);
                  },
                ),
              ],
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(8 * px, 4 * px, 8 * px, 0),
            child: Text('点击成员聚焦其视图，右侧可进入过程、会话或设置。', style: meta),
          ),
        ],
      );
    },
  );
}

/// 「团队现场」的一列：點了跳到那位成員最新的一張卡片；右邊「过程」「会话」。
class _MemberRow extends StatelessWidget {
  const _MemberRow({super.key, required this.lead, required this.member, required this.close});

  final TeamLead lead;
  final TeamMember member;
  final VoidCallback close;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    final touch = UiScale.touchOf(context);
    final metrics = resolveMemberMetrics(member, quota: lead.quota);
    final model = [?metrics.model, ?metrics.effort].join(' · ');
    final standby = member.isStandby || member.sessionId.startsWith('pending:');
    final card = lead.latestCard(member.sessionId);
    final onVacation = member.isOnVacation;
    final att = lead.canWatchdog && !onVacation ? member.attention : null;
    final attTask = att == null
        ? null
        : (att.taskId.isNotEmpty ? lead.tasks[att.taskId] : null) ??
              (member.taskId != null ? lead.tasks[member.taskId] : null);
    // 成員會話這一刻的 CLI 狀態：工作中而正在重新連線模型服務時寫「正在重新连接（第 2/5 次）」（[TeamMemberCliScope]，會話清單
    // 換了就跟著重畫）。
    final stateLabel = memberStateText(context, member);
    final team = lead.summary;
    final canLeaderLeave = lead.canLeaderLeave;
    final isCurrentLeader = member.sessionId == lead.screenSessionId;
    final seatBadge = (canLeaderLeave && team != null) ? leaderSeatBadgeText(member, team) : null;
    final primaryActiveLeave =
        canLeaderLeave && team != null && member.isPrimaryLeader && team.leaderVacation?.isActive == true;
    final primaryTransitioning =
        canLeaderLeave && team != null && member.isPrimaryLeader && team.leaderVacation?.isTransitioning == true;
    final hasUrgentState = member.isWaitingApproval || member.isBlocked || member.isQuotaExhausted;
    final primaryLeaveUntil = primaryActiveLeave
        ? (team.leaderVacation!.until == null
              ? '由临时统筹代理 · 需手动销假'
              : '由临时统筹代理 · ${formatVacationReturnTime(team.leaderVacation!.until!, nowLocal: debugVacationNowLocal(), utcOffset: debugVacationUtcOffset)} 回归')
        : null;
    final note = primaryLeaveUntil != null && !hasUrgentState
        ? primaryLeaveUntil
        : (onVacation
              ? vacationStatusText(
                  member.vacation!,
                  nowLocal: debugVacationNowLocal(),
                  utcOffset: debugVacationUtcOffset,
                )
              : att != null
              ? attentionSummaryText(att, now: clock.now().millisecondsSinceEpoch, deliveredAt: attTask?.deliveredAt)
              : member.isQuotaExhausted
              ? quotaExhaustedText(member.quota)
              : member.isBlocked
              ? '任务已暂停'
              : null);
    final noteColor = (primaryActiveLeave && !hasUrgentState) || onVacation
        ? c.warning
        : att != null
        ? (att.isCritical ? c.destructive : c.warning)
        : memberStateColor(c, member);
    final displayTitle = (canLeaderLeave && team != null)
        ? leaderSeatDisplayTitle(member, team, canLeaderLeave: true)
        : member.displayName;
    final showMemberState = !onVacation && (!primaryActiveLeave || hasUrgentState);
    final badgeIsWarning = primaryActiveLeave || primaryTransitioning || team?.leaderVacation?.isTransitioning == true;
    final task = [?member.taskCode, ?member.taskTitle].join(' ');
    Widget action(String text, String label, VoidCallback? onTap) => NoSelectTap(
      onTap: onTap,
      child: Semantics(
        button: onTap != null,
        label: label,
        excludeSemantics: true,
        child: Container(
          constraints: BoxConstraints(minHeight: touch ? 36 : 24 * px, minWidth: touch ? 36 : 0),
          padding: EdgeInsets.symmetric(horizontal: 4 * px),
          alignment: Alignment.center,
          child: Text(text, style: TapText.sans(11.4, height: 16.0, color: onTap == null ? c.mutedFg : c.brand)),
        ),
      ),
    );
    final settingsAction = TeamTap(
      label: '查看「${member.displayName}」的设置',
      radius: TapSizes.radiusSm * px,
      minSize: touch ? 36 : 24 * px,
      onTap: () {
        close();
        lead.openMemberDetail(member);
      },
      child: Padding(
        padding: EdgeInsets.all(4 * px),
        child: TapIconView(TapIcon.settings, size: 13.5 * px, color: c.mutedFg),
      ),
    );
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 4 * px, vertical: 2 * px),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4 * px,
        children: [
          Expanded(
            child: TeamTap(
              label: isCurrentLeader
                  ? '回到最新的对话：「$displayTitle」$stateLabel'
                  : primaryActiveLeave
                  ? '进入原统筹「${member.displayName}」的会话：休假中，由临时统筹代理'
                  : '聚焦「$displayTitle」的视图：$stateLabel',
              excludeSemantics: false,
              radius: TapSizes.radiusSm * px,
              onTap: () {
                close();
                lead.locate(member);
              },
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 2 * px, vertical: 4 * px),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 8 * px,
                  children: [
                    Padding(
                      padding: EdgeInsets.only(top: 1 * px),
                      child: Opacity(
                        opacity: onVacation || primaryActiveLeave ? 0.55 : 1.0,
                        child: TeamMemberAvatar(member: member, team: team, size: 22 * px, surface: c.panelBg),
                      ),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 1 * px,
                        children: [
                          Wrap(
                            spacing: 6 * px,
                            runSpacing: 2 * px,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                displayTitle,
                                style: TapText.sans(
                                  12.2,
                                  height: 17.0,
                                  weight: FontWeight.w600,
                                  color: onVacation || primaryActiveLeave ? c.mutedFg : c.fg,
                                ),
                              ),
                              if (onVacation)
                                Container(
                                  padding: EdgeInsets.symmetric(horizontal: 5 * px, vertical: 0.5 * px),
                                  decoration: BoxDecoration(
                                    color: c.warning.withValues(alpha: 0.14),
                                    border: Border.all(color: c.warning.withValues(alpha: 0.35), width: px),
                                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
                                  ),
                                  child: Text(
                                    '休假',
                                    style: TapText.sans(10.0, height: 13.5, weight: FontWeight.w500, color: c.warning),
                                  ),
                                )
                              else if (seatBadge != null)
                                Container(
                                  padding: EdgeInsets.symmetric(horizontal: 5 * px, vertical: 0.5 * px),
                                  decoration: BoxDecoration(
                                    color: (badgeIsWarning ? c.warning : c.brand).withValues(alpha: 0.14),
                                    border: Border.all(
                                      color: (badgeIsWarning ? c.warning : c.brand).withValues(alpha: 0.35),
                                      width: px,
                                    ),
                                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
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
                              if (showMemberState)
                                Text(
                                  stateLabel,
                                  style: TapText.sans(
                                    11.0,
                                    height: 16.0,
                                    weight: FontWeight.w600,
                                    color: memberStateTint(context, c, member),
                                  ),
                                ),
                              TeamMemberStatusInline(member: member, quota: lead.quota),
                            ],
                          ),
                          if (model.isNotEmpty) Text(model, style: TapText.mono(10.0, height: 15.0, color: c.mutedFg)),
                          if (task.isNotEmpty) Text(task, style: TapText.sans(11.0, height: 16.0, color: c.fg2)),
                          if (note != null) Text(note, style: TapText.sans(11.0, height: 16.0, color: noteColor)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          // 目前當值統籌：這一頁就是它的會話，不另外放「过程」「会话」；休假中的原統籌仍提供「会话」入口；全體成員皆提供統一設定入口。
          Padding(
            padding: EdgeInsets.only(top: 2 * px),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 2 * px,
              children: [
                if (isCurrentLeader)
                  const SizedBox.shrink()
                else if (standby)
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4 * px),
                    child: Text('未启动', style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
                  )
                else if (member.isLeadershipSeat)
                  action('会话', '进入「${member.displayName}」的会话', () {
                    close();
                    lead.setup.onOpenSession(member.sessionId);
                  })
                else ...[
                  action('过程', '查看「${member.displayName}」的过程', () {
                    close();
                    lead.openProcess(member, card);
                  }),
                  action('会话', '进入「${member.displayName}」的会话', () {
                    close();
                    lead.setup.onOpenSession(member.sessionId);
                  }),
                ],
                settingsAction,
              ],
            ),
          ),
        ],
      ),
    );
  }
}
