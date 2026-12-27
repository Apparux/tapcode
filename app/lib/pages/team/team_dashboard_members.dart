// 面板的成員區塊（`_Members`）：
// 電腦以表格顯示（成员、当前状态、负载、完成［附同比例尺細橫條］、返工、评分［附同 y 軸灰線小趨勢線］、上下文［細進度條］），
// 可依完成、返工、評分排序，點擊成員名跳到其最新卡片；手機改每人一張小卡。
part of 'team_dashboard.dart';

class _Members extends StatefulWidget {
  const _Members({
    required this.members,
    this.team,
    required this.window,
    required this.now,
    this.onOpenMember,
    this.memberCli,
    this.filter = DashboardMemberFilter.all,
    this.onFilterChanged,
  });

  final List<DashboardMember> members;

  /// 最新團隊摘要（用於辨識統籌休假生效期間的原統籌並歸入「已休假」分組，及顯示行內近況快照）。
  final TeamSummary? team;

  /// 成員會話這一刻的 CLI 狀態（照會話 ID 查會話清單）：正在重新連線模型服務時狀態欄照它寫。
  final CliState? Function(String sessionId)? memberCli;
  final DashboardWindow window;
  final int now;
  final ValueChanged<String>? onOpenMember;

  /// 狀態快篩條件（與概覽頂部「实时脉搏条」聯動）；未給 [onFilterChanged] 時由本元件自管。
  final DashboardMemberFilter filter;
  final ValueChanged<DashboardMemberFilter>? onFilterChanged;

  @override
  State<_Members> createState() => _MembersState();
}

class _MembersState extends State<_Members> {
  var _sort = MemberSortKey.none;
  var _desc = true;
  late DashboardMemberFilter _localFilter = widget.filter;

  /// 已展開 3 行近況快照手風琴的成員會話 ID 集合。
  final _expandedMembers = <String>{};

  /// 依團隊 ID 記錄已展開「已休假（N）」分組的集合（預設折疊；重新排序、同團隊資料刷新保留，跨團隊獨立互不影響）。
  final _openTeamIds = <String>{};

  DashboardMemberFilter get _activeFilter => widget.onFilterChanged != null ? widget.filter : _localFilter;

  void _setFilter(DashboardMemberFilter next) {
    if (widget.onFilterChanged != null) {
      widget.onFilterChanged!(next);
    } else {
      setState(() => _localFilter = next);
    }
  }

  @override
  void didUpdateWidget(_Members oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.filter != widget.filter) {
      _localFilter = widget.filter;
    }
  }

  String get _teamKey => widget.team?.id ?? '';
  bool get _vacationOpen => _openTeamIds.contains(_teamKey);

  void _toggleMemberExpanded(String sessionId) {
    setState(() {
      if (!_expandedMembers.remove(sessionId)) {
        _expandedMembers.add(sessionId);
      }
    });
  }

  void _toggleSort(MemberSortKey key) {
    setState(() {
      if (_sort == key) {
        if (_desc) {
          _desc = false;
        } else {
          _sort = MemberSortKey.none;
          _desc = true;
        }
      } else {
        _sort = key;
        _desc = true;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final palette = chartPalette(context);
    final layout = DashboardLayout.of(context);
    final tz = widget.window.tz ?? clock.now().timeZoneOffset.inMinutes;
    final filter = _activeFilter;
    final filterCounts = dashboardMemberFilterCounts(widget.members, team: widget.team);
    final filteredMembers = filter == DashboardMemberFilter.all
        ? widget.members
        : [
            for (final member in widget.members)
              if (memberMatchesDashboardFilter(member, filter, team: widget.team)) member,
          ];
    final split = splitDashboardMembersByVacation(filteredMembers, team: widget.team, by: _sort, descending: _desc);
    final onDuty = filter == DashboardMemberFilter.vacation ? split.onVacation : split.onDuty;
    final onVacation = filter == DashboardMemberFilter.vacation ? const <DashboardMember>[] : split.onVacation;
    final hasVacation = onVacation.isNotEmpty;
    final vacationAlerts = dashboardVacationGroupAlerts(onVacation);
    final vacationAlertColor = vacationAlerts.destructive ? c.destructive : c.warning;
    final totalCount = widget.members.length;
    final maxDone = widget.members.fold<int>(0, (top, item) => math.max(top, item.done));
    final scoreBounds = memberScoreBounds(widget.members);
    final scoreSpan = math.max(1.0, scoreBounds.max - scoreBounds.min);
    final cardsMode = layout.phone || layout.width < 640 * k;
    final lead = TeamLeadScope.read(context);

    Widget avatarOf(DashboardMember member) => TeamSeatAvatar(
      sessionId: member.sessionId,
      agent: member.agent,
      isLeader: member.isLeader,
      team: widget.team,
      size: 20 * k,
      surface: c.panelBg,
    );

    (TapIcon, Color) statusVisual(MemberStatusDisplay status) {
      final color = switch (status.tone) {
        MemberVisualTone.success => c.success,
        MemberVisualTone.warning => c.warning,
        MemberVisualTone.destructive => c.destructive,
        MemberVisualTone.neutral => c.fg2,
        MemberVisualTone.muted => c.mutedFg,
      };
      final icon = switch (status.iconKind) {
        'vacation' => TapIcon.calendarClock,
        'quota' => TapIcon.circleX,
        'critical' => TapIcon.circleAlert,
        'attention' => TapIcon.triangleAlert,
        'waiting' => TapIcon.circleDot,
        'blocked' => TapIcon.circleStop,
        'running' => TapIcon.circleDot,
        'reconnecting' => TapIcon.rotateCw,
        'standby' => TapIcon.circleDashed,
        'done' => TapIcon.circleCheck,
        'sleeping' => TapIcon.timer,
        'ended' => TapIcon.circleMinus,
        _ => TapIcon.circle,
      };
      return (icon, color);
    }

    Widget statusBadge(MemberStatusDisplay status) {
      final (icon, color) = statusVisual(status);
      final label = status.vacationNote == null ? status.text : '${status.text} · ${status.vacationNote}';
      return Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5 * k,
        children: [
          TapIconView(icon, size: 12 * k, color: color),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(11.1429, height: 16.7143, color: c.fg2),
            ),
          ),
        ],
      );
    }

    String doneText(DashboardMember member) =>
        member.reworkDone > 0 ? '${member.done} (+${member.reworkDone})' : '${member.done}';

    String loadText(DashboardMember member) {
      if (member.load.queued > 0) return '${member.load.open} +${member.load.queued}排队';
      if (member.load.open > 0) return '${member.load.open}';
      if (member.state.liveState == 'idle' || member.state.liveState == 'done') return '可派';
      return '0';
    }

    String reworkText(DashboardMember member) {
      if (member.reworks <= 0) return '0';
      if (member.done <= 0) return '${member.reworks}';
      final pct = ((member.reworks / member.done) * 100).round();
      return '${member.reworks} ($pct%)';
    }

    Widget memberSnapshotAccordion(DashboardMember member) {
      final live = widget.team?.memberBySession(member.sessionId);
      final taskParts = <String>[
        if (live?.taskCode != null && live!.taskCode!.isNotEmpty) live.taskCode!,
        if (live?.taskTitle != null && live!.taskTitle!.isNotEmpty) live.taskTitle!,
      ];
      final stepText = live?.progress?.text.trim().isNotEmpty == true
          ? live!.progress!.text.trim()
          : (live?.activity?.text.trim().isNotEmpty == true ? live!.activity!.text.trim() : null);
      final line1 = taskParts.isNotEmpty
          ? '当前任务：${taskParts.join(' ')}${stepText != null ? ' · $stepText' : ''}'
          : (stepText != null
                ? '当前进展：$stepText'
                : [
                    if (member.agent.isNotEmpty) member.agent,
                    if (member.profile.isNotEmpty) member.profile,
                    '当前无进行中任务',
                  ].join(' · '));
      final ctxShare = member.state.context?.share;
      final quotaPart = member.state.quota?.exhausted == true
          ? '额度已用完'
          : (member.state.limits.isNotEmpty
                ? '${member.state.limits.first.label} ${member.state.limits.first.usedPercent.round()}%'
                : null);
      final line2 = [
        '负载 ${loadText(member)}',
        '完成 ${doneText(member)}',
        '返工 ${reworkText(member)}',
        if (ctxShare != null) '上下文 ${dashboardPercent(ctxShare)}',
        ?quotaPart,
      ].join(' · ');
      final snapshotStyle = TapText.sans(
        10.6786,
        height: 15.8,
        color: c.fg2,
      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
      Widget actionBtn(String label, TapIcon icon, VoidCallback onTap) => TouchHitPad(
        minHeight: 34 * k,
        enabled: touch || cardsMode,
        child: TeamTap(
          label: '$label ${member.displayName}',
          onTap: onTap,
          radius: TapSizes.radiusSm * k,
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 4 * k),
            decoration: BoxDecoration(
              color: c.surface,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4 * k,
              children: [
                TapIconView(icon, size: 11.5 * k, color: c.fg2),
                Text(
                  label,
                  style: TapText.sans(10.6786, height: 15.0, weight: FontWeight.w500, color: c.fg),
                ),
              ],
            ),
          ),
        ),
      );

      return Container(
        key: ValueKey('dashboard-member-snapshot:${member.sessionId}'),
        margin: EdgeInsets.only(top: 6 * k),
        padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 8 * k),
        decoration: BoxDecoration(
          color: c.muted.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 4 * k,
          children: [
            Text(
              line1,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: snapshotStyle.copyWith(color: c.fg),
            ),
            Text(line2, maxLines: 1, overflow: TextOverflow.ellipsis, style: snapshotStyle),
            Wrap(
              spacing: 6 * k,
              runSpacing: 4 * k,
              children: [
                if (lead != null && live != null) actionBtn('成员详情', TapIcon.user, () => lead.openMemberDetail(live)),
                if (widget.onOpenMember != null)
                  actionBtn('查看动态', TapIcon.externalLink, () => widget.onOpenMember!(member.sessionId)),
                if (lead != null && live != null && !live.isLeader)
                  actionBtn('@ 发消息', TapIcon.messageSquare, () => lead.mentionMember(live)),
              ],
            ),
          ],
        ),
      );
    }

    String formatAverage(double value) {
      final text = value.toStringAsFixed(1);
      return text.endsWith('.0') ? text.substring(0, text.length - 2) : text;
    }

    Widget scoreCell(DashboardMember member) {
      final latest = member.reviews.latest;
      final average = member.reviews.average;
      final points = [for (final item in member.reviews.series) math.max(0.0, item.score - scoreBounds.min)];
      if (latest == null && average == null && points.isEmpty) {
        return Text('—', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg));
      }
      final label = latest == null ? '—' : latest.round().toString();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        spacing: 1 * k,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6 * k,
            children: [
              Text(
                label,
                style: TapText.sans(
                  11.6071,
                  height: 17.4107,
                  weight: FontWeight.w500,
                  color: c.fg,
                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
              if (points.isNotEmpty)
                SizedBox(
                  width: 44 * k,
                  // 4、5.3：所有成員評分走勢使用同一個依資料範圍計算的縱軸與灰線（palette.other）。
                  child: Sparkline(values: points, color: palette.other, maxValue: scoreSpan, height: 16),
                ),
            ],
          ),
          if (average != null)
            Text(
              '均 ${formatAverage(average)}',
              style: TapText.sans(
                10.2143,
                height: 14.5,
                color: c.mutedFg,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
        ],
      );
    }

    Widget contextCell(DashboardMember member) {
      final share = member.state.context?.share;
      if (share == null) {
        return Text('—', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg));
      }
      return Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6 * k,
        children: [
          SizedBox(
            width: 42 * k,
            child: BarFill(share: share, color: palette.ramp[2], track: palette.track, height: 6),
          ),
          Text(
            dashboardPercent(share),
            style: TapText.sans(
              11.1429,
              height: 16.7143,
              color: c.fg2,
            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ],
      );
    }

    Widget sortHeader(String title, MemberSortKey key, {TextAlign align = TextAlign.right}) {
      final active = _sort == key;
      final arrow = active ? (_desc ? ' ↓' : ' ↑') : '';
      return TeamTap(
        key: ValueKey('dashboard-member-sort:${key.name}'),
        label: '按$title排序',
        onTap: () => _toggleSort(key),
        radius: TapSizes.radiusXs * k,
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: 2 * k),
          child: Text(
            '$title$arrow',
            maxLines: 1,
            softWrap: false,
            textAlign: align,
            style: TapText.sans(
              10.6786,
              height: 16.0179,
              weight: active ? FontWeight.w600 : FontWeight.w500,
              color: active ? c.brand : c.mutedFg,
            ),
          ),
        ),
      );
    }

    Widget onDutyGroupHeader({required bool table}) => Container(
      key: const ValueKey('dashboard-members-onduty-group'),
      padding: EdgeInsets.symmetric(horizontal: table ? 2 * k : 4 * k, vertical: table ? 5 * k : 2 * k),
      decoration: table
          ? BoxDecoration(
              border: Border(
                bottom: BorderSide(color: c.border.withValues(alpha: 0.6), width: k),
              ),
            )
          : null,
      child: Text(
        '在岗（${onDuty.length}）',
        style: TapText.sans(10.8, height: 15.5, weight: FontWeight.w600, color: c.mutedFg),
      ),
    );

    Widget vacationGroupHeader({required bool table}) => Container(
      decoration: table
          ? BoxDecoration(
              border: Border(
                top: BorderSide(color: c.border, width: k),
              ),
            )
          : null,
      padding: table ? EdgeInsets.only(top: 2 * k) : EdgeInsets.only(top: onDuty.isNotEmpty ? 2 * k : 0),
      child: TeamTap(
        key: const ValueKey('dashboard-members-vacation-group'),
        label: vacationGroupSemanticsLabel(onVacation.length, open: _vacationOpen, alertCount: vacationAlerts.total),
        radius: TapSizes.radiusSm * k,
        onTap: () => setState(() {
          if (!_openTeamIds.remove(_teamKey)) _openTeamIds.add(_teamKey);
        }),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: table ? 2 * k : 4 * k, vertical: 6 * k),
          child: Row(
            spacing: 6 * k,
            children: [
              TapIconView(_vacationOpen ? TapIcon.chevronDown : TapIcon.chevronRight, size: 13 * k, color: c.mutedFg),
              Expanded(
                child: Text(
                  '已休假（${onVacation.length}）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(11.2, height: 16.0, weight: FontWeight.w600, color: c.mutedFg),
                ),
              ),
              if (!_vacationOpen && vacationAlerts.total > 0) ...[
                Container(
                  width: 6 * k,
                  height: 6 * k,
                  decoration: BoxDecoration(color: vacationAlertColor, shape: BoxShape.circle),
                ),
                Text(
                  '${vacationAlerts.total}',
                  style: TapText.mono(10.2, height: 14.0, weight: FontWeight.w600, color: vacationAlertColor),
                ),
              ],
            ],
          ),
        ),
      ),
    );

    Widget buildTable() {
      final headStyle = TapText.sans(10.6786, height: 16.0179, color: c.mutedFg);
      final numStyle = TapText.sans(
        11.6071,
        height: 17.4107,
        color: c.fg2,
      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
      Widget buildTableRow(DashboardMember member, {required bool first}) => Builder(
        key: ValueKey('dashboard-member-row:${member.sessionId}'),
        builder: (context) {
          final status = resolveMemberStatus(
            member,
            now: widget.now,
            tz: tz,
            cli: widget.memberCli?.call(member.sessionId),
            team: widget.team,
          );
          final memberName = Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 4 * k,
            children: [
              avatarOf(member),
              Flexible(
                child: Text(
                  member.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w600, color: c.fg),
                ),
              ),
              if (member.isLeader && member.displayName != '统筹')
                Text('统筹', style: TapText.sans(10.2143, height: 14.5, color: c.mutedFg)),
            ],
          );
          final expanded = _expandedMembers.contains(member.sessionId);
          return Container(
            padding: EdgeInsets.symmetric(vertical: 7 * k),
            decoration: BoxDecoration(
              border: first
                  ? null
                  : Border(
                      top: BorderSide(color: c.border.withValues(alpha: 0.6), width: k),
                    ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _toggleMemberExpanded(member.sessionId),
                  child: Row(
                    spacing: 8 * k,
                    children: [
                      Expanded(
                        flex: 2,
                        child: Row(
                          spacing: 4 * k,
                          children: [
                            TapIconView(
                              expanded ? TapIcon.chevronDown : TapIcon.chevronRight,
                              size: 11.5 * k,
                              color: c.mutedFg,
                            ),
                            Expanded(
                              child: widget.onOpenMember == null
                                  ? memberName
                                  : TeamTap(
                                      key: ValueKey('dashboard-member:${member.sessionId}'),
                                      label: '查看成员 ${member.displayName}',
                                      onTap: () => widget.onOpenMember!(member.sessionId),
                                      radius: TapSizes.radiusXs * k,
                                      child: Padding(
                                        padding: EdgeInsets.symmetric(vertical: 2 * k),
                                        child: memberName,
                                      ),
                                    ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(flex: 3, child: statusBadge(status)),
                      SizedBox(
                        width: 64 * k,
                        child: Text(
                          loadText(member),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.right,
                          style: member.load.total == 0 && loadText(member) == '可派'
                              ? numStyle.copyWith(color: c.success)
                              : numStyle,
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          spacing: 3 * k,
                          children: [
                            Text(doneText(member), maxLines: 1, style: numStyle),
                            BarFill(
                              share: maxDone <= 0 ? 0 : member.done / maxDone,
                              color: palette.ramp[2],
                              track: palette.track,
                              height: 4,
                            ),
                          ],
                        ),
                      ),
                      SizedBox(
                        width: 62 * k,
                        child: Text(
                          reworkText(member),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.right,
                          style: numStyle,
                        ),
                      ),
                      Expanded(flex: 2, child: scoreCell(member)),
                      Expanded(flex: 2, child: contextCell(member)),
                    ],
                  ),
                ),
                if (expanded) memberSnapshotAccordion(member),
              ],
            ),
          );
        },
      );
      return Semantics(
        label: '成员列表',
        container: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: EdgeInsets.only(bottom: 5 * k),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  Expanded(flex: 2, child: Text('成员', style: headStyle)),
                  Expanded(flex: 3, child: Text('当前状态', style: headStyle)),
                  SizedBox(width: 64 * k, child: sortHeader('负载', MemberSortKey.load)),
                  Expanded(flex: 2, child: sortHeader('完成', MemberSortKey.done)),
                  SizedBox(width: 62 * k, child: sortHeader('返工', MemberSortKey.reworks)),
                  Expanded(flex: 2, child: sortHeader('评分', MemberSortKey.score, align: TextAlign.left)),
                  Expanded(flex: 2, child: sortHeader('上下文', MemberSortKey.context, align: TextAlign.left)),
                ],
              ),
            ),
            if (hasVacation && onDuty.isNotEmpty) onDutyGroupHeader(table: true),
            for (final (index, member) in onDuty.indexed) buildTableRow(member, first: index == 0),
            if (hasVacation) ...[
              vacationGroupHeader(table: true),
              if (_vacationOpen)
                for (final (index, member) in onVacation.indexed) buildTableRow(member, first: index == 0),
            ],
          ],
        ),
      );
    }

    Widget buildCards() {
      final metaStyle = TapText.sans(
        11.1429,
        height: 16.7143,
        color: c.fg2,
      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
      Widget buildMemberCard(DashboardMember member) => Builder(
        key: ValueKey('dashboard-member-card:${member.sessionId}'),
        builder: (context) {
          final status = resolveMemberStatus(
            member,
            now: widget.now,
            tz: tz,
            cli: widget.memberCli?.call(member.sessionId),
            team: widget.team,
          );
          final expanded = _expandedMembers.contains(member.sessionId);
          final nameText = Text(
            member.displayName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w600, color: c.fg),
          );
          final cardBody = Container(
            padding: EdgeInsets.all(10 * k),
            decoration: BoxDecoration(
              border: Border.all(color: expanded ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * k,
              children: [
                LayoutBuilder(
                  builder: (context, rowBox) {
                    // 長成員名限寬並以 Flexible 截斷，避免擠壓右側狀態徽章。
                    final namePart = ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: math.max(112 * k, rowBox.maxWidth * 0.5)),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 6 * k,
                        children: [
                          avatarOf(member),
                          Flexible(
                            child: widget.onOpenMember == null
                                ? nameText
                                : TeamTap(
                                    key: ValueKey('dashboard-member:${member.sessionId}'),
                                    label: '查看成员 ${member.displayName}，${status.text}',
                                    onTap: () => widget.onOpenMember!(member.sessionId),
                                    radius: TapSizes.radiusXs * k,
                                    child: nameText,
                                  ),
                          ),
                        ],
                      ),
                    );
                    return Row(
                      spacing: 6 * k,
                      children: [
                        namePart,
                        Expanded(child: statusBadge(status)),
                        TapIconView(
                          expanded ? TapIcon.chevronDown : TapIcon.chevronRight,
                          size: 14 * k,
                          color: c.mutedFg,
                        ),
                      ],
                    );
                  },
                ),
                Text('负载 ${loadText(member)} · 完成 ${doneText(member)} · 返工 ${reworkText(member)}', style: metaStyle),
                Row(
                  spacing: 12 * k,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 4 * k,
                      children: [
                        Text('评分', style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
                        scoreCell(member),
                      ],
                    ),
                    const Spacer(),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 4 * k,
                      children: [
                        Text('上下文', style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
                        contextCell(member),
                      ],
                    ),
                  ],
                ),
                if (expanded) memberSnapshotAccordion(member),
              ],
            ),
          );
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _toggleMemberExpanded(member.sessionId),
            child: cardBody,
          );
        },
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          if (hasVacation && onDuty.isNotEmpty) onDutyGroupHeader(table: false),
          for (final member in onDuty) buildMemberCard(member),
          if (hasVacation) ...[
            vacationGroupHeader(table: false),
            if (_vacationOpen)
              for (final member in onVacation) buildMemberCard(member),
          ],
        ],
      );
    }

    // 手機的排序：支援負載、完成、返工、評分、上下文排序，另附升降序切換鈕。
    const sortNames = {
      MemberSortKey.none: '默认',
      MemberSortKey.load: '负载',
      MemberSortKey.done: '完成',
      MemberSortKey.reworks: '返工',
      MemberSortKey.score: '评分',
      MemberSortKey.context: '上下文',
    };
    final phoneSort = cardsMode && totalCount > 1
        ? Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6 * k,
            children: [
              OptionMenu(
                key: const ValueKey('dashboard-member-sort-phone'),
                label: '成员排序',
                text: '排序：${sortNames[_sort]}',
                look: ChipLook.inline,
                compact: true,
                value: _sort.name,
                options: [
                  for (final MapEntry(:key, :value) in sortNames.entries) OptionItem(value: key.name, label: value),
                ],
                onSelect: (name) => setState(() {
                  _sort = MemberSortKey.values.byName(name);
                  _desc = true;
                }),
              ),
              if (_sort != MemberSortKey.none)
                TouchHitPad(
                  minWidth: 36 * k,
                  minHeight: 36 * k,
                  enabled: touch || cardsMode,
                  child: TeamTap(
                    key: const ValueKey('dashboard-member-sort-dir'),
                    label: _desc ? '切换为升序' : '切换为降序',
                    onTap: () => setState(() => _desc = !_desc),
                    radius: TapSizes.radiusSm * k,
                    child: Container(
                      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 4 * k),
                      decoration: BoxDecoration(
                        color: c.muted,
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 3 * k,
                        children: [
                          TapIconView(_desc ? TapIcon.arrowDown : TapIcon.arrowUp, size: 11.5 * k, color: c.fg2),
                          Text(
                            _desc ? '降序' : '升序',
                            style: TapText.sans(10.6786, height: 15.0, weight: FontWeight.w500, color: c.fg2),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          )
        : null;

    final filterBar = totalCount > 0
        ? Wrap(
            spacing: 6 * k,
            runSpacing: 6 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final item in DashboardMemberFilter.values)
                if (item == DashboardMemberFilter.all || (filterCounts[item] ?? 0) > 0 || filter == item)
                  TeamTap(
                    key: ValueKey('dashboard-member-filter:${item.name}'),
                    label: '筛选${item.label}成员',
                    selected: filter == item,
                    onTap: () => _setFilter(item),
                    radius: TapSizes.radiusPill,
                    child: Container(
                      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 3 * k),
                      decoration: BoxDecoration(
                        color: filter == item
                            ? (item == DashboardMemberFilter.attention
                                  ? c.warning.withValues(alpha: 0.16)
                                  : c.brand.withValues(alpha: 0.12))
                            : c.muted,
                        border: Border.all(
                          color: filter == item
                              ? (item == DashboardMemberFilter.attention
                                    ? c.warning.withValues(alpha: 0.45)
                                    : c.brand.withValues(alpha: 0.4))
                              : const Color(0x00000000),
                          width: k,
                        ),
                        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                      ),
                      child: Text(
                        item == DashboardMemberFilter.all
                            ? '${item.label} $totalCount'
                            : '${item.label} ${filterCounts[item] ?? 0}',
                        style: TapText.sans(
                          10.6786,
                          height: 15.0,
                          weight: filter == item ? FontWeight.w600 : FontWeight.w500,
                          color: filter == item
                              ? (item == DashboardMemberFilter.attention ? c.warning : c.brand)
                              : c.fg2,
                        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                      ),
                    ),
                  ),
            ],
          )
        : null;

    return UsageSection(
      title: '成员',
      icon: TapIcon.user,
      trailing: totalCount == 0
          ? null
          : Text(
              '$totalCount 名',
              style: TapText.sans(
                11.1429,
                height: 16.7143,
                color: c.mutedFg,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
      children: [
        ?filterBar,
        if (phoneSort != null) Align(alignment: Alignment.centerLeft, child: phoneSort),
        if (totalCount == 0)
          Text('暂无成员数据', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg))
        else if (filteredMembers.isEmpty)
          Row(
            spacing: 8 * k,
            children: [
              Text('当前筛选下暂无成员', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
              TeamTap(
                label: '显示全部成员',
                onTap: () => _setFilter(DashboardMemberFilter.all),
                radius: TapSizes.radiusXs * k,
                child: Text(
                  '显示全部',
                  style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.brand),
                ),
              ),
            ],
          )
        else if (cardsMode)
          buildCards()
        else
          buildTable(),
      ],
    );
  }
}
