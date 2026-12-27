// 團隊流程頁「按时间」視圖（在等你 → 正在進行 → 分時段完成與節點流）：
// - 順序固定：開放等待（全頁唯一琥珀色區塊，多件逐行排列，無等待不顯示）→ 正在進行（執行中綠點脈動、兩輪間停下灰點「已停下 …」、已暫停灰點「已暂停 …」）→ 按最後結束時刻倒序的分時段完成紀錄；
// - 任務名稱為主角：電腦單行、手機最多兩行且次行左緣與上方名稱嚴格對齊；同一成員同一任務全部段落彙總為單一筆並標註輪數與總用時；
// - `paused` 留在「正在进行」且不計入已結束，`cancelled` 在完成區以灰色「已取消」標記，僅 `failed`／`blocked` 與失敗驗證用危險紅；
// - 批次合入與驗證結果嵌在發生時刻並共用一致的圖示與文字對齊，失敗驗證提供「查看日志」（有跳轉回呼時）；
// - 點選任一任務原地平滑展開派工、續派、回報時間與摘要，以及「查看任务」「查看对话过程」（僅顯示接口實際記錄欄位）；
// - 忙碌時段自動收合超出上限的一般項目，失敗／受阻任務與失敗驗證永不收合；成員與時間範圍選單記憶上次選擇。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../logic/member_color.dart';
import '../../logic/team_timeline.dart';
import '../../state/prefs.dart';
import '../../state/team_timeline.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TapButton;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/member_avatar.dart';
import '../../ui/option_menu.dart' show ChipLook, OptionItem, OptionMenu;
import '../../ui/title_tip.dart';
import '../../ui/ui_scale.dart' show UiScale;
import '../../ui/view_prefs.dart' show ViewPrefs;
import 'team_member_avatar.dart' show TeamSeatAvatar;
import 'team_tap.dart';
import 'team_weave.dart';

const _allMembersValue = '__all__';

class TeamTimelineView extends StatefulWidget {
  const TeamTimelineView({
    super.key,
    required this.controller,
    required this.visible,
    required this.wide,
    this.prefs,
    this.serverId,
    this.leadingToolbar,
    this.onOpenTask,
    this.onOpenProcess,
    this.onOpenWait,
    this.onOpenVerify,
    this.onOpenMember,
  });

  final TeamTimelineController controller;
  final bool visible;
  final bool wide;
  final Prefs? prefs;
  final String? serverId;

  /// 由外層 `TeamFlowView` 注入的「按需求／按时间」切換元件。
  final Widget? leadingToolbar;

  final ValueChanged<String>? onOpenTask;
  final void Function(String sessionId, {String? taskId})? onOpenProcess;
  final ValueChanged<TimelineWait>? onOpenWait;
  final ValueChanged<String>? onOpenVerify;
  final ValueChanged<String>? onOpenMember;

  @override
  State<TeamTimelineView> createState() => _TeamTimelineViewState();
}

class _TeamTimelineViewState extends State<TeamTimelineView> with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;
  bool _animationsDisabled = false;
  bool _tickerEnabled = true;
  String? _selectedMemberId;
  String? _expandedRunId;
  final Set<String> _unfoldedBuckets = <String>{};

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800));
    _restorePrefs(applyRange: true);
    widget.controller.addListener(_onControllerChanged);
    widget.controller.setVisibleFor(this, widget.visible);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _animationsDisabled = MediaQuery.disableAnimationsOf(context);
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
    _syncPulse();
  }

  @override
  void didUpdateWidget(TeamTimelineView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.clearVisibleFor(this);
      oldWidget.controller.removeListener(_onControllerChanged);
      _expandedRunId = null;
      _unfoldedBuckets.clear();
      _restorePrefs(applyRange: true);
      widget.controller.addListener(_onControllerChanged);
      widget.controller.setVisibleFor(this, widget.visible);
    } else if (oldWidget.prefs != widget.prefs || oldWidget.serverId != widget.serverId) {
      _restorePrefs(applyRange: true);
    }
    if (oldWidget.visible != widget.visible) {
      widget.controller.setVisibleFor(this, widget.visible);
    }
    _syncPulse();
  }

  @override
  void dispose() {
    widget.controller.clearVisibleFor(this);
    widget.controller.removeListener(_onControllerChanged);
    _pulse.dispose();
    super.dispose();
  }

  void _restorePrefs({required bool applyRange}) {
    final prefs = widget.prefs;
    final teamId = widget.controller.teamId;
    if (prefs == null || teamId.isEmpty) return;
    final savedMember = prefs.teamTimelineMember(teamId, serverId: widget.serverId);
    _selectedMemberId = (savedMember != null && savedMember.isNotEmpty) ? savedMember : null;
    if (applyRange) {
      final savedRange = prefs.teamTimelineRange(teamId, serverId: widget.serverId);
      if (savedRange != null && savedRange.isNotEmpty) {
        widget.controller.setRange(timelineRangeFromId(savedRange));
      }
    }
  }

  void _onControllerChanged() {
    if (!mounted) return;
    _syncPulse();
    setState(() {});
  }

  void _syncPulse() {
    final snap = widget.controller.snapshot;
    final hasActiveOpen =
        widget.visible &&
        _tickerEnabled &&
        !_animationsDisabled &&
        snap != null &&
        snap.segments.any((s) => s.open && s.taskStatus != 'paused');
    if (hasActiveOpen && !_pulse.isAnimating) {
      _pulse.repeat(reverse: true);
    } else if (!hasActiveOpen && _pulse.isAnimating) {
      _pulse.stop();
    }
  }

  void _selectMember(String value) {
    final next = value == _allMembersValue ? null : value;
    if (_selectedMemberId == next) return;
    setState(() {
      _selectedMemberId = next;
      _expandedRunId = null;
    });
    widget.prefs?.setTeamTimelineMember(widget.controller.teamId, next, serverId: widget.serverId);
  }

  void _selectRange(TimelineRange next) {
    if (widget.controller.range == next) return;
    setState(() {
      _expandedRunId = null;
      _unfoldedBuckets.clear();
    });
    widget.prefs?.setTeamTimelineRange(widget.controller.teamId, next.id, serverId: widget.serverId);
    widget.controller.setRange(next);
  }

  void _toggleExpandedRun(String runId) {
    setState(() {
      _expandedRunId = _expandedRunId == runId ? null : runId;
    });
  }

  void _toggleBucketFold(String bucketId) {
    setState(() {
      if (!_unfoldedBuckets.remove(bucketId)) {
        _unfoldedBuckets.add(bucketId);
      }
    });
  }

  Color _accentForMember(TimelineMember? member, Map<String, int> colorMap, TapTheme theme) {
    if (member == null || member.left) return theme.colors.mutedFg;
    if (member.isLeader) return theme.colors.brand;
    final idx = member.colorIndex ?? colorMap[member.sessionId];
    if (idx == null) return theme.colors.mutedFg;
    return memberColor(colorIndex: idx, dark: theme.dark, brandColor: theme.colors.brand);
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final snapshot = ctrl.snapshot;
    final k = cssPx(context);
    final nowDt = clock.now();
    final nowMs = snapshot != null
        ? math.max(snapshot.asOf, nowDt.millisecondsSinceEpoch)
        : nowDt.millisecondsSinceEpoch;
    final tzOffsetMinutes = nowDt.timeZoneOffset.inMinutes;

    TimelineViewModel? model;
    final effectiveMemberFilter = _selectedMemberId;
    if (snapshot != null) {
      model = buildTimelineViewModel(
        snapshot,
        nowMs: nowMs,
        tzOffsetMinutes: tzOffsetMinutes,
        memberSessionId: effectiveMemberFilter,
        defaultBucketVisible: widget.wide ? 5 : 4,
      );
    }

    return Column(
      key: const ValueKey('team-timeline-view'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12 * k,
      children: [
        _buildToolbar(context, snapshot: snapshot, model: model),
        if (snapshot != null && (ctrl.isStaleOrOffline || ctrl.error != null))
          _TimelineStatusBanner(controller: ctrl, onRetry: () => unawaited(ctrl.load())),
        if (snapshot != null && snapshot.truncated) _buildTruncatedBanner(context),
        if (snapshot == null)
          _buildInitialBody(context)
        else if (!model!.hasAnyVisibleContent)
          _TimelineMessageCard(
            icon: TapIcon.clock,
            title: effectiveMemberFilter != null ? '该成员在这个时间范围内没有活动' : '这个时间范围内没有团队活动',
            body: effectiveMemberFilter != null ? '可切换为「所有成员」或扩大时间范围查看。' : '可切换至「近 3 天」或「近 7 天」查看更早的协作记录。',
            actionLabel: effectiveMemberFilter != null ? '显示所有成员' : null,
            onAction: effectiveMemberFilter != null ? () => _selectMember(_allMembersValue) : null,
          )
        else if (ViewPrefs.weaveClothOf(context))
          TeamWeaveView(
            key: ValueKey('team-weave:${snapshot.teamId}'),
            snapshot: snapshot,
            nowMs: nowMs,
            tzOffsetMinutes: tzOffsetMinutes,
            wide: widget.wide,
            memberId: effectiveMemberFilter,
            onMember: (id) => _selectMember(id ?? _allMembersValue),
            expandedId: _expandedRunId,
            onExpand: _toggleExpandedRun,
            onOpenWait: widget.onOpenWait,
            onOpenVerify: widget.onOpenVerify,
            detail: (context, run) => _buildTaskDrawerContent(
              context,
              run: run,
              snapshot: snapshot,
              nowMs: nowMs,
              tzOffsetMinutes: tzOffsetMinutes,
              indentLeft: 0,
              bare: true,
            ),
            fallback: (context) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12 * k,
              children: _buildSections(context, snapshot, model!, nowMs: nowMs, tzOffsetMinutes: tzOffsetMinutes),
            ),
          )
        else
          ..._buildSections(context, snapshot, model, nowMs: nowMs, tzOffsetMinutes: tzOffsetMinutes),
      ],
    );
  }

  /// 一般的清單：在等你 → 正在進行 → 分時段的完成紀錄。
  List<Widget> _buildSections(
    BuildContext context,
    TimelineSnapshot snapshot,
    TimelineViewModel model, {
    required int nowMs,
    required int tzOffsetMinutes,
  }) {
    final k = cssPx(context);
    return [
      if (model.openWaits.isNotEmpty) _buildWaitingSection(context, snapshot, model.openWaits, nowMs: nowMs),
      if (model.runningTasks.isNotEmpty)
        _buildRunningSection(context, snapshot, model, nowMs: nowMs, tzOffsetMinutes: tzOffsetMinutes),
      if (model.blocks.isNotEmpty)
        _buildCompletedStreamSection(context, snapshot, model, nowMs: nowMs, tzOffsetMinutes: tzOffsetMinutes),
      if (model.inactiveMemberCount > 0)
        Padding(
          key: const ValueKey('team-timeline-inactive'),
          padding: EdgeInsets.symmetric(horizontal: 2 * k),
          child: Text(
            '另有 ${model.inactiveMemberCount} 名成员在此时段没有活动',
            style: TapText.sans(11.4, color: TapTheme.colorsOf(context).mutedFg),
          ),
        ),
    ];
  }

  Widget _buildInitialBody(BuildContext context) {
    final ctrl = widget.controller;
    if (ctrl.unauthorized) {
      return const _TimelineMessageCard(icon: TapIcon.shieldOff, title: '没有权限查看时间线', body: '此网页来源未获允许查看该团队的时间线。');
    }
    if (ctrl.loading) {
      return const _TimelineMessageCard(icon: TapIcon.clock, title: '正在读取时间线…', body: '正在从执行内核获取团队成员的任务进度与验证记录。');
    }
    if (ctrl.error != null) {
      return _TimelineMessageCard(
        icon: TapIcon.circleAlert,
        title: '读取时间线失败',
        body: '暂时无法从执行内核获取时间线数据。',
        actionLabel: '重新读取',
        onAction: () => unawaited(ctrl.load()),
      );
    }
    return const _TimelineMessageCard(icon: TapIcon.clock, title: '这个时间范围内没有团队活动', body: '可切换至更长的时间范围查看历史记录。');
  }

  Widget _buildToolbar(BuildContext context, {required TimelineSnapshot? snapshot, required TimelineViewModel? model}) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final ctrl = widget.controller;
    final colorMap = snapshot?.memberColorMap() ?? const <String, int>{};

    final members = model?.filterableMembers ?? const <TimelineMember>[];
    final selectedMember = (_selectedMemberId != null && snapshot != null)
        ? snapshot.memberBySession(_selectedMemberId!)
        : null;
    final memberLabel = selectedMember?.name ?? (_selectedMemberId != null ? '已选成员' : '所有成员');

    final memberItems = <OptionItem>[
      const OptionItem(value: _allMembersValue, label: '所有成员'),
      for (final m in members) OptionItem(value: m.sessionId, label: m.left ? '${m.name}（已离开）' : m.name),
    ];

    final summaryParts = <String>[
      if (model != null && model.runningTasks.isNotEmpty) '${model.runningTasks.length} 人进行中',
      if (model != null && model.endedTaskCount > 0) '已结束 ${model.endedTaskCount} 项',
    ];

    final memberMenu = OptionMenu(
      key: const ValueKey('timeline-member-menu'),
      label: '筛选成员',
      text: memberLabel,
      look: ChipLook.plain,
      glyph: selectedMember != null
          ? MemberColorDot(
              size: 6.5 * k,
              isLeader: !selectedMember.left && selectedMember.isLeader,
              color: _accentForMember(selectedMember, colorMap, theme),
            )
          : null,
      value: _selectedMemberId ?? _allMembersValue,
      options: memberItems,
      onSelect: _selectMember,
    );

    final rangeMenu = OptionMenu(
      key: const ValueKey('timeline-range-menu'),
      label: '时间范围',
      text: ctrl.range.label,
      look: ChipLook.plain,
      value: ctrl.range.id,
      options: [for (final r in TimelineRange.values) OptionItem(value: r.id, label: r.label)],
      onSelect: (id) => _selectRange(timelineRangeFromId(id)),
    );

    final refreshButton = _SubtleRefreshButton(
      key: const ValueKey('timeline-refresh'),
      loading: ctrl.loading,
      onTap: ctrl.loading ? null : () => unawaited(ctrl.load()),
    );

    if (!widget.wide) {
      return SingleChildScrollView(
        key: const ValueKey('team-timeline-toolbar-phone'),
        scrollDirection: Axis.horizontal,
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: math.max(0, MediaQuery.sizeOf(context).width - 28 * k)),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            spacing: 6 * k,
            children: [
              if (widget.leadingToolbar != null) widget.leadingToolbar!,
              Row(mainAxisSize: MainAxisSize.min, spacing: 6 * k, children: [memberMenu, rangeMenu, refreshButton]),
            ],
          ),
        ),
      );
    }

    return Row(
      key: const ValueKey('team-timeline-toolbar-desktop'),
      spacing: 8 * k,
      children: [
        if (widget.leadingToolbar != null) widget.leadingToolbar!,
        if (summaryParts.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(left: 4 * k),
            child: Text(
              summaryParts.join(' · '),
              style: TapText.sans(11.6, color: c.mutedFg).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
        const Spacer(),
        memberMenu,
        rangeMenu,
        refreshButton,
      ],
    );
  }

  Widget _buildTruncatedBanner(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      key: const ValueKey('team-timeline-truncated'),
      padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: 7 * k),
      decoration: BoxDecoration(
        color: Color.lerp(c.surface, c.muted, 0.55)!,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Row(
        spacing: 7 * k,
        children: [
          TapIconView(TapIcon.info, size: 13 * k, color: c.mutedFg),
          Expanded(
            child: Text('当前时间范围内记录较多，仅显示较新的部分；可缩短时间范围查看完整明细。', style: TapText.sans(11.3, height: 15.5, color: c.fg2)),
          ),
        ],
      ),
    );
  }

  /// 第一區：「在等你」（全頁唯一使用琥珀色的區塊；多件等待時每件一行，無等待時整塊不顯示）。
  Widget _buildWaitingSection(
    BuildContext context,
    TimelineSnapshot snapshot,
    List<TimelineWait> openWaits, {
    required int nowMs,
  }) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final colorMap = snapshot.memberColorMap();

    return Container(
      key: const ValueKey('team-timeline-waiting-section'),
      decoration: BoxDecoration(
        color: Color.alphaBlend(c.warningSoft, c.surface),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        border: Border.all(
          color: c.warning.withValues(alpha: theme.dark ? 0.48 : 0.42),
          width: k,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < openWaits.length; i++) ...[
            if (i > 0) Container(height: k, color: c.warning.withValues(alpha: 0.22)),
            _buildWaitRow(context, snapshot, openWaits[i], colorMap: colorMap, nowMs: nowMs),
          ],
        ],
      ),
    );
  }

  Widget _buildWaitRow(
    BuildContext context,
    TimelineSnapshot snapshot,
    TimelineWait wait, {
    required Map<String, int> colorMap,
    required int nowMs,
  }) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final member = wait.sessionId.isNotEmpty ? snapshot.memberBySession(wait.sessionId) : null;
    final who = member?.name ?? '团队';
    final durText = formatTimelineDuration(wait.durationMs(nowMs));
    final reason = wait.summary.isNotEmpty ? wait.summary : wait.kindLabel;
    final colorIdx = member == null || member.left ? null : (member.colorIndex ?? colorMap[member.sessionId]);

    return Padding(
      key: ValueKey('timeline-wait:${wait.id}'),
      padding: EdgeInsets.symmetric(horizontal: (widget.wide ? 14 : 11) * k, vertical: (widget.wide ? 10 : 9) * k),
      child: Row(
        spacing: (widget.wide ? 11 : 9) * k,
        children: [
          TeamSeatAvatar(
            sessionId: wait.sessionId,
            agent: member?.agent ?? 'claude',
            team: null,
            size: (widget.wide ? 26 : 24) * k,
            isLeader: member?.isLeader ?? false,
            colorIndex: colorIdx,
            left: member?.left ?? false,
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2 * k,
              children: [
                Wrap(
                  spacing: 6 * k,
                  runSpacing: 2 * k,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '$who 在等你',
                      style: TapText.sans(12.4, weight: FontWeight.w600, color: c.fg),
                    ),
                    // 採用次級文字色確保在琥珀淡底上對比度遠高於 4.5:1。
                    Text(
                      '已等待 $durText',
                      style: TapText.sans(
                        11.3,
                        weight: FontWeight.w500,
                        color: c.fg2,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  ],
                ),
                Text(
                  reason,
                  maxLines: widget.wide ? 1 : 2,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(12.2, height: 16.5, color: c.fg2),
                ),
              ],
            ),
          ),
          if (widget.onOpenWait != null)
            TapButton(
              key: ValueKey('timeline-wait-open:${wait.id}'),
              label: '去处理',
              small: true,
              primary: true,
              onPressed: () => widget.onOpenWait!(wait),
            ),
        ],
      ),
    );
  }

  /// 第二區：「正在进行」（含正在執行與兩輪之間暫時停下的進行中任務）。
  Widget _buildRunningSection(
    BuildContext context,
    TimelineSnapshot snapshot,
    TimelineViewModel model, {
    required int nowMs,
    required int tzOffsetMinutes,
  }) {
    final k = cssPx(context);
    final colorMap = snapshot.memberColorMap();
    final runs = model.runningTasks;

    Widget buildCard(TimelineTaskRun run) =>
        _buildRunningCard(context, snapshot, run, colorMap: colorMap, nowMs: nowMs, tzOffsetMinutes: tzOffsetMinutes);

    Widget grid;
    if (widget.wide && runs.length >= 2) {
      final pairs = <Widget>[];
      for (var i = 0; i < runs.length; i += 2) {
        pairs.add(
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 10 * k,
            children: [
              Expanded(child: buildCard(runs[i])),
              if (i + 1 < runs.length) Expanded(child: buildCard(runs[i + 1])) else const Expanded(child: SizedBox()),
            ],
          ),
        );
      }
      grid = Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 10 * k, children: pairs);
    } else {
      grid = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [for (final r in runs) buildCard(r)],
      );
    }

    return Column(
      key: const ValueKey('team-timeline-running-section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 7 * k,
      children: [
        _SectionHeading(title: '正在进行', count: runs.length),
        grid,
      ],
    );
  }

  Widget _buildRunningCard(
    BuildContext context,
    TimelineSnapshot snapshot,
    TimelineTaskRun run, {
    required Map<String, int> colorMap,
    required int nowMs,
    required int tzOffsetMinutes,
  }) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final member = snapshot.memberBySession(run.sessionId);
    final memberName = member?.name ?? '成员';
    final accent = _accentForMember(member, colorMap, theme);
    final colorIdx = member == null || member.left ? null : (member.colorIndex ?? colorMap[member.sessionId]);
    final expanded = _expandedRunId == run.id;

    final isPaused = run.isPaused;
    final stoppedBetween = run.isStoppedBetweenRounds;
    final inactiveDot = isPaused || stoppedBetween;
    final stateText = isPaused
        ? '已暂停 ${formatTimelineDuration(run.stoppedDurationMs(nowMs))}'
        : stoppedBetween
        ? '已停下 ${formatTimelineDuration(run.stoppedDurationMs(nowMs))}'
        : '已进行 ${formatTimelineDuration(run.totalDurationMs(nowMs))}';
    final dotColor = inactiveDot ? c.mutedFg : c.success;

    final semLabel = [
      memberName,
      isPaused
          ? '已暂停'
          : stoppedBetween
          ? '进行中暂停等待下一轮'
          : '正在进行',
      run.displayTitle,
      if (run.taskCode.isNotEmpty) run.taskCode,
      if (run.roundCount > 1) '第 ${run.roundCount} 轮',
      stateText,
    ].join('，');

    return Container(
      key: ValueKey('timeline-run:${run.id}'),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        border: Border.all(color: expanded ? c.borderStrong : c.border, width: k),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          if (expanded)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: 3 * k,
              child: ColoredBox(color: accent),
            ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TeamTap(
                label: semLabel,
                radius: 0,
                onTap: () => _toggleExpandedRun(run.id),
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: (widget.wide ? 13 : 11) * k,
                    vertical: (widget.wide ? 10 : 9) * k,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 5 * k,
                    children: [
                      Row(
                        spacing: 7 * k,
                        children: [
                          TeamSeatAvatar(
                            sessionId: run.sessionId,
                            agent: member?.agent ?? '',
                            team: null,
                            size: 22 * k,
                            isLeader: member?.isLeader ?? false,
                            colorIndex: colorIdx,
                            left: member?.left ?? false,
                          ),
                          Expanded(
                            child: Text(
                              memberName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(12.4, weight: FontWeight.w600, color: c.fg),
                            ),
                          ),
                          if (inactiveDot)
                            Container(
                              width: 6.5 * k,
                              height: 6.5 * k,
                              decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
                            )
                          else
                            RepaintBoundary(
                              child: AnimatedBuilder(
                                animation: _pulse,
                                builder: (context, _) {
                                  final alpha = reduceMotion ? 1.0 : (0.45 + 0.55 * _pulse.value);
                                  return Container(
                                    width: 6.5 * k,
                                    height: 6.5 * k,
                                    decoration: BoxDecoration(
                                      color: dotColor.withValues(alpha: alpha),
                                      shape: BoxShape.circle,
                                    ),
                                  );
                                },
                              ),
                            ),
                          Text(
                            stateText,
                            style: TapText.sans(
                              11.3,
                              color: c.mutedFg,
                            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                          ),
                        ],
                      ),
                      if (widget.wide)
                        Row(
                          spacing: 6 * k,
                          children: [
                            Flexible(
                              child: Text(
                                run.displayTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(13.3, height: 18.5, weight: FontWeight.w500, color: c.fg),
                              ),
                            ),
                            if (run.taskCode.isNotEmpty && run.taskCode != run.displayTitle)
                              Text(run.taskCode, style: TapText.sans(11.3, color: c.mutedFg)),
                            if (run.roundCount > 1) _SubtleTag(label: '第 ${run.roundCount} 轮'),
                          ],
                        )
                      else ...[
                        Text(
                          run.displayTitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(13.1, height: 18.0, weight: FontWeight.w500, color: c.fg),
                        ),
                        if ((run.taskCode.isNotEmpty && run.taskCode != run.displayTitle) || run.roundCount > 1)
                          Wrap(
                            spacing: 6 * k,
                            runSpacing: 3 * k,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              if (run.taskCode.isNotEmpty && run.taskCode != run.displayTitle)
                                Text(run.taskCode, style: TapText.sans(11.2, color: c.mutedFg)),
                              if (run.roundCount > 1) _SubtleTag(label: '第 ${run.roundCount} 轮'),
                            ],
                          ),
                      ],
                    ],
                  ),
                ),
              ),
              _buildAnimatedDrawer(
                context,
                expanded: expanded,
                run: run,
                snapshot: snapshot,
                nowMs: nowMs,
                tzOffsetMinutes: tzOffsetMinutes,
                indentLeft: widget.wide ? 14 * k : 12 * k,
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 第三區：「最近完成与节点」（只列已結束任務、驗證結果與里程碑，按時間倒序分時段展示）。
  Widget _buildCompletedStreamSection(
    BuildContext context,
    TimelineSnapshot snapshot,
    TimelineViewModel model, {
    required int nowMs,
    required int tzOffsetMinutes,
  }) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final colorMap = snapshot.memberColorMap();

    return Column(
      key: const ValueKey('team-timeline-stream-section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 7 * k,
      children: [
        _SectionHeading(title: '最近完成与节点', count: model.endedTaskCount),
        Container(
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            border: Border.all(color: c.border, width: k),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < model.blocks.length; i++) ...[
                if (i > 0) Container(height: k, color: c.border),
                switch (model.blocks[i]) {
                  final TimelineIdleGapBlock gap => _buildIdleGapDivider(context, gap),
                  final TimelineBucketBlock bucket => _buildBucketBlock(
                    context,
                    snapshot,
                    bucket,
                    colorMap: colorMap,
                    nowMs: nowMs,
                    tzOffsetMinutes: tzOffsetMinutes,
                  ),
                },
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildIdleGapDivider(BuildContext context, TimelineIdleGapBlock gap) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 6 * k),
      color: Color.lerp(c.surface, c.muted, 0.35)!,
      child: Row(
        spacing: 10 * k,
        children: [
          Expanded(
            child: Container(height: k, color: c.border),
          ),
          Text(formatIdleGap(gap.durationMs), style: TapText.sans(11.0, color: c.mutedFg)),
          Expanded(
            child: Container(height: k, color: c.border),
          ),
        ],
      ),
    );
  }

  Widget _buildBucketBlock(
    BuildContext context,
    TimelineSnapshot snapshot,
    TimelineBucketBlock bucket, {
    required Map<String, int> colorMap,
    required int nowMs,
    required int tzOffsetMinutes,
  }) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final unfolded = _unfoldedBuckets.contains(bucket.id);
    final shownEntries = unfolded ? bucket.allEntries : bucket.visibleEntries;
    final foldedCount = bucket.foldedEntries.length;

    return Column(
      key: ValueKey(bucket.id),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: EdgeInsets.symmetric(horizontal: (widget.wide ? 14 : 11) * k, vertical: 6.5 * k),
          color: Color.lerp(c.surface, c.muted, 0.45)!,
          child: Row(
            spacing: 8 * k,
            children: [
              Expanded(
                child: Text(
                  bucket.headerTitle,
                  style: TapText.sans(
                    11.4,
                    weight: FontWeight.w600,
                    color: c.fg2,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
              if (bucket.headerSummary.isNotEmpty)
                Text(
                  bucket.headerSummary,
                  style: TapText.sans(
                    11.1,
                    color: c.mutedFg,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
            ],
          ),
        ),
        for (final entry in shownEntries) ...[
          Container(height: k, color: c.border.withValues(alpha: 0.75)),
          switch (entry) {
            TimelineStreamTask(:final run) => _buildCompletedTaskRow(
              context,
              snapshot,
              run,
              colorMap: colorMap,
              nowMs: nowMs,
              tzOffsetMinutes: tzOffsetMinutes,
            ),
            TimelineStreamVerify(:final verify) => _buildVerifyRow(
              context,
              verify,
              nowMs: nowMs,
              tzOffsetMinutes: tzOffsetMinutes,
            ),
            TimelineStreamMark(:final mark) => _buildMarkRow(context, mark, tzOffsetMinutes: tzOffsetMinutes),
          },
        ],
        if (foldedCount > 0) ...[
          Container(height: k, color: c.border.withValues(alpha: 0.75)),
          TeamTap(
            key: ValueKey('timeline-bucket-fold:${bucket.id}'),
            label: unfolded ? '收起本时段其余 $foldedCount 项' : '展开本时段其余 $foldedCount 项',
            radius: 0,
            onTap: () => _toggleBucketFold(bucket.id),
            child: Container(
              padding: EdgeInsets.fromLTRB((widget.wide ? 68 : 12) * k, 7.5 * k, (widget.wide ? 14 : 11) * k, 7.5 * k),
              color: Color.lerp(c.surface, c.muted, 0.25)!,
              child: Row(
                spacing: 5 * k,
                children: [
                  TapIconView(unfolded ? TapIcon.chevronUp : TapIcon.chevronRight, size: 12.5 * k, color: c.mutedFg),
                  Expanded(
                    child: Text(
                      unfolded ? '收起本时段其余 $foldedCount 项' : '展开本时段其余 $foldedCount 项',
                      style: TapText.sans(11.6, weight: FontWeight.w500, color: c.fg2),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildCompletedTaskRow(
    BuildContext context,
    TimelineSnapshot snapshot,
    TimelineTaskRun run, {
    required Map<String, int> colorMap,
    required int nowMs,
    required int tzOffsetMinutes,
  }) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final member = snapshot.memberBySession(run.sessionId);
    final memberName = member?.name ?? '成员';
    final accent = _accentForMember(member, colorMap, theme);
    final colorIdx = member == null || member.left ? null : (member.colorIndex ?? colorMap[member.sessionId]);
    final expanded = _expandedRunId == run.id;

    final timeStr = formatTimelineClock(run.completedAt, tzOffsetMinutes: tzOffsetMinutes);
    final durMs = run.totalDurationMs(nowMs);
    final durText = '用时 ${formatTimelineDuration(durMs)}';
    final badgeLabel = run.statusBadgeLabel;

    final semLabel = [
      timeStr,
      memberName,
      run.displayTitle,
      if (run.taskCode.isNotEmpty) run.taskCode,
      if (run.roundCount > 1) '${run.roundCount} 轮',
      ?badgeLabel,
      durText,
    ].join('，');

    Widget? buildStatusBadge() {
      if (badgeLabel == null) return null;
      return run.isFailed ? _DangerTag(label: badgeLabel) : _SubtleTag(label: badgeLabel);
    }

    return Stack(
      children: [
        if (expanded)
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: 3 * k,
            child: ColoredBox(color: accent),
          ),
        ColoredBox(
          color: expanded
              ? Color.lerp(c.surface, c.muted, 0.35)!
              : run.isFailed
              ? Color.lerp(c.surface, c.destructive, theme.dark ? 0.11 : 0.045)!
              : const Color(0x00000000),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TeamTap(
                key: ValueKey('timeline-task:${run.id}'),
                label: semLabel,
                radius: 0,
                onTap: () => _toggleExpandedRun(run.id),
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: (widget.wide ? 14 : 11) * k, vertical: 8.5 * k),
                  child: widget.wide
                      ? Row(
                          spacing: 10 * k,
                          children: [
                            SizedBox(
                              width: 44 * k,
                              child: Text(
                                timeStr,
                                style: TapText.sans(
                                  11.4,
                                  color: c.mutedFg,
                                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                              ),
                            ),
                            SizedBox(
                              width: 152 * k,
                              child: Row(
                                spacing: 7 * k,
                                children: [
                                  TeamSeatAvatar(
                                    sessionId: run.sessionId,
                                    agent: member?.agent ?? '',
                                    team: null,
                                    size: 20 * k,
                                    isLeader: member?.isLeader ?? false,
                                    colorIndex: colorIdx,
                                    left: member?.left ?? false,
                                  ),
                                  Expanded(
                                    child: Text(
                                      memberName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TapText.sans(12.3, weight: FontWeight.w600, color: c.fg),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Expanded(
                              child: Row(
                                spacing: 6 * k,
                                children: [
                                  Flexible(
                                    child: Text(
                                      run.displayTitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TapText.sans(12.8, height: 18.0, weight: FontWeight.w500, color: c.fg),
                                    ),
                                  ),
                                  if (run.taskCode.isNotEmpty && run.taskCode != run.displayTitle)
                                    Text(run.taskCode, style: TapText.sans(11.2, color: c.mutedFg)),
                                  if (run.roundCount > 1) _SubtleTag(label: '${run.roundCount} 轮'),
                                  ?buildStatusBadge(),
                                ],
                              ),
                            ),
                            Text(
                              durText,
                              textAlign: TextAlign.right,
                              style: TapText.sans(
                                11.3,
                                color: c.mutedFg,
                              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                            ),
                          ],
                        )
                      : Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 8 * k,
                          children: [
                            SizedBox(
                              width: 40 * k,
                              child: Padding(
                                padding: EdgeInsets.only(top: 1.5 * k),
                                child: Text(
                                  timeStr,
                                  style: TapText.sans(
                                    11.3,
                                    color: c.mutedFg,
                                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                                ),
                              ),
                            ),
                            // 右側整欄共用同一條左緣：成員名、最多兩行的任務名稱、編號／輪數／用時完全對齊。
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                spacing: 3.5 * k,
                                children: [
                                  Row(
                                    spacing: 6 * k,
                                    children: [
                                      TeamSeatAvatar(
                                        sessionId: run.sessionId,
                                        agent: member?.agent ?? '',
                                        team: null,
                                        size: 18 * k,
                                        isLeader: member?.isLeader ?? false,
                                        colorIndex: colorIdx,
                                        left: member?.left ?? false,
                                      ),
                                      Expanded(
                                        child: Text(
                                          memberName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TapText.sans(12.2, weight: FontWeight.w600, color: c.fg),
                                        ),
                                      ),
                                      ?buildStatusBadge(),
                                    ],
                                  ),
                                  Text(
                                    run.displayTitle,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TapText.sans(13.0, height: 18.0, weight: FontWeight.w500, color: c.fg),
                                  ),
                                  Wrap(
                                    spacing: 6 * k,
                                    runSpacing: 2 * k,
                                    crossAxisAlignment: WrapCrossAlignment.center,
                                    children: [
                                      if (run.taskCode.isNotEmpty && run.taskCode != run.displayTitle)
                                        Text(run.taskCode, style: TapText.sans(11.1, color: c.mutedFg)),
                                      if (run.roundCount > 1) _SubtleTag(label: '${run.roundCount} 轮'),
                                      Text(
                                        durText,
                                        style: TapText.sans(
                                          11.2,
                                          color: c.mutedFg,
                                        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                ),
              ),
              _buildAnimatedDrawer(
                context,
                expanded: expanded,
                run: run,
                snapshot: snapshot,
                nowMs: nowMs,
                tzOffsetMinutes: tzOffsetMinutes,
                indentLeft: widget.wide ? 68 * k : 59 * k,
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 驗證與里程碑共用完全一致的時間欄、圖示尺寸與文字間距，確保上下相鄰時勾號與文字左緣嚴格對齊。
  Widget _buildCheckpointRow(
    BuildContext context, {
    required Key rowKey,
    required String timeStr,
    required TapIcon icon,
    required Color iconColor,
    required String title,
    required Color titleColor,
    String? trailingMeta,
    Color? background,
    Color? timeColor,
    Widget? action,
  }) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      key: rowKey,
      padding: EdgeInsets.symmetric(
        horizontal: (widget.wide ? 14 : 11) * k,
        vertical: (action != null ? 8.0 : 6.5) * k,
      ),
      color: background ?? Color.lerp(c.surface, c.muted, 0.22)!,
      child: Row(
        crossAxisAlignment: widget.wide ? CrossAxisAlignment.center : CrossAxisAlignment.start,
        spacing: (widget.wide ? 10 : 8) * k,
        children: [
          SizedBox(
            width: (widget.wide ? 44 : 40) * k,
            child: Padding(
              padding: EdgeInsets.only(top: widget.wide ? 0 : 1.5 * k),
              child: Text(
                timeStr,
                style: TapText.sans(
                  11.3,
                  color: timeColor ?? c.mutedFg,
                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            ),
          ),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6 * k,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: 1.5 * k),
                  child: TapIconView(icon, size: 13 * k, color: iconColor),
                ),
                Expanded(
                  child: Wrap(
                    spacing: 7 * k,
                    runSpacing: 2 * k,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        title,
                        style: TapText.sans(12.0, height: 16.5, weight: FontWeight.w600, color: titleColor),
                      ),
                      if (trailingMeta != null && trailingMeta.isNotEmpty)
                        Text(
                          trailingMeta,
                          style: TapText.sans(
                            11.3,
                            height: 16.5,
                            color: timeColor ?? c.mutedFg,
                          ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          ?action,
        ],
      ),
    );
  }

  Widget _buildVerifyRow(
    BuildContext context,
    TimelineVerify verify, {
    required int nowMs,
    required int tzOffsetMinutes,
  }) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final timeStr = formatTimelineClock(verify.end ?? verify.start, tzOffsetMinutes: tzOffsetMinutes);
    final dur = verify.durationMs(nowMs);
    final durText = dur != null && dur > 0 ? '用时 ${formatTimelineDuration(dur)}' : null;
    final failed = verify.isFailed;
    final passed = verify.isPassed;
    final iconColor = failed ? c.destructive : (passed ? c.success : c.brand);
    final textColor = failed ? c.destructive : (passed ? c.success : c.fg);

    return _buildCheckpointRow(
      context,
      rowKey: ValueKey('timeline-verify:${verify.id}'),
      timeStr: timeStr,
      icon: failed ? TapIcon.circleAlert : (passed ? TapIcon.check : TapIcon.clock),
      iconColor: iconColor,
      title: '${verify.name} · ${verify.statusLabel}',
      titleColor: textColor,
      trailingMeta: durText,
      background: failed ? Color.lerp(c.surface, c.destructive, theme.dark ? 0.14 : 0.055)! : null,
      timeColor: failed ? c.destructive : c.mutedFg,
      action: (failed && widget.onOpenVerify != null)
          ? TapButton(
              key: ValueKey('timeline-verify-log:${verify.id}'),
              label: '查看日志',
              small: true,
              onPressed: () => widget.onOpenVerify!(verify.id),
            )
          : null,
    );
  }

  Widget _buildMarkRow(BuildContext context, TimelineMark mark, {required int tzOffsetMinutes}) {
    final c = TapTheme.colorsOf(context);
    final timeStr = formatTimelineClock(mark.at, tzOffsetMinutes: tzOffsetMinutes);
    final isMerged = mark.kind == 'batchMerged' || mark.kind == 'requirementDone';

    return _buildCheckpointRow(
      context,
      rowKey: ValueKey('timeline-mark:${mark.kind}:${mark.ref}:${mark.at}'),
      timeStr: timeStr,
      icon: isMerged ? TapIcon.check : TapIcon.gitMerge,
      iconColor: isMerged ? c.success : c.brand,
      title: mark.displayTitle,
      titleColor: isMerged ? c.success : c.fg2,
    );
  }

  Widget _buildAnimatedDrawer(
    BuildContext context, {
    required bool expanded,
    required TimelineTaskRun run,
    required TimelineSnapshot snapshot,
    required int nowMs,
    required int tzOffsetMinutes,
    required double indentLeft,
  }) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final child = expanded
        ? _buildTaskDrawerContent(
            context,
            run: run,
            snapshot: snapshot,
            nowMs: nowMs,
            tzOffsetMinutes: tzOffsetMinutes,
            indentLeft: indentLeft,
          )
        : const SizedBox.shrink();

    if (reduceMotion) return child;
    return AnimatedSize(
      duration: const Duration(milliseconds: 160),
      curve: tapEase,
      alignment: Alignment.topCenter,
      child: child,
    );
  }

  /// 任務展開抽屜：僅呈現 `/timeline` 已記錄的 `links`（派工／續派／回報時間與摘要）、起訖時間與跳轉按鈕。
  Widget _buildTaskDrawerContent(
    BuildContext context, {
    required TimelineTaskRun run,
    required TimelineSnapshot snapshot,
    required int nowMs,
    required int tzOffsetMinutes,
    required double indentLeft,
    bool bare = false,
  }) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final steps = buildTaskProcessSteps(run, snapshot.links);
    final startStr = formatTimelineClock(
      run.start,
      tzOffsetMinutes: tzOffsetMinutes,
      nowMs: nowMs,
      showCrossDayDate: true,
    );
    final endStr = run.inProgress
        ? '至今'
        : (run.lastEnd != null
              ? formatTimelineClock(
                  run.lastEnd!,
                  tzOffsetMinutes: tzOffsetMinutes,
                  nowMs: nowMs,
                  showCrossDayDate: false,
                )
              : null);
    final rangeMeta = [
      endStr != null ? (run.inProgress ? '$startStr 至今' : '$startStr–$endStr') : startStr,
      if (run.roundCount > 1) '共 ${run.roundCount} 轮',
    ].join(' · ');

    final canOpenTask = widget.onOpenTask != null && run.taskId.isNotEmpty;
    final canOpenProcess = widget.onOpenProcess != null && run.sessionId.isNotEmpty;

    return Container(
      key: ValueKey('timeline-drawer:${run.id}'),
      // 織布頁的展開內容夾在布裡：不要框線與左右內距。
      padding: bare
          ? EdgeInsets.only(top: 2 * k, bottom: 12 * k)
          : EdgeInsets.fromLTRB(indentLeft, 4 * k, (widget.wide ? 14 : 11) * k, 10 * k),
      decoration: bare
          ? null
          : BoxDecoration(
              border: Border(
                top: BorderSide(color: c.border.withValues(alpha: 0.6), width: k),
              ),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          if (steps.isNotEmpty)
            Container(
              padding: EdgeInsets.only(left: 10 * k, top: 2 * k, bottom: 2 * k),
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(color: c.borderStrong, width: 1.5 * k),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 5 * k,
                children: [
                  for (final step in steps)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 8 * k,
                      children: [
                        SizedBox(
                          width: 40 * k,
                          child: Text(
                            formatTimelineClock(step.at, tzOffsetMinutes: tzOffsetMinutes),
                            style: TapText.sans(
                              11.1,
                              height: 16.5,
                              color: c.mutedFg,
                            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                          ),
                        ),
                        Text(
                          step.kind.label,
                          style: TapText.sans(11.5, height: 16.5, weight: FontWeight.w600, color: c.fg),
                        ),
                        if (step.text.isNotEmpty)
                          Expanded(
                            child: Text(
                              step.text,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(11.6, height: 16.5, color: c.fg2),
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8 * k,
            runSpacing: 6 * k,
            children: [
              Text(
                rangeMeta,
                style: TapText.sans(
                  11.2,
                  color: c.mutedFg,
                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
              if (canOpenTask || canOpenProcess)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 7 * k,
                  children: [
                    if (canOpenTask)
                      TapButton(
                        key: ValueKey('timeline-open-task:${run.id}'),
                        label: '查看任务',
                        small: true,
                        onPressed: () => widget.onOpenTask!(run.taskId),
                      ),
                    if (canOpenProcess)
                      TapButton(
                        key: ValueKey('timeline-open-process:${run.id}'),
                        label: '查看对话过程',
                        small: true,
                        onPressed: () =>
                            widget.onOpenProcess!(run.sessionId, taskId: run.taskId.isEmpty ? null : run.taskId),
                      ),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 與工具列選單一致的淡邊框刷新按鈕（不使用品牌色描邊，避免喧賓奪主）。
class _SubtleRefreshButton extends StatelessWidget {
  const _SubtleRefreshButton({super.key, required this.loading, required this.onTap});

  final bool loading;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final h = (touch ? 32.0 : 26.0) * k;
    return TitleTip(
      message: '刷新',
      child: TeamTap(
        label: '刷新',
        minSize: h,
        radius: 7 * k,
        onTap: onTap,
        child: Container(
          width: h,
          height: h,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(7 * k),
            border: Border.all(color: c.border, width: k),
          ),
          child: TapIconView(TapIcon.refreshCw, size: 13 * k, color: loading ? c.mutedFg : c.fg2),
        ),
      ),
    );
  }
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({required this.title, required this.count});

  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 2 * k),
      child: Row(
        spacing: 5 * k,
        children: [
          Text(
            title,
            style: TapText.sans(12.0, weight: FontWeight.w600, color: c.fg2),
          ),
          Text(
            '$count',
            style: TapText.sans(
              11.6,
              weight: FontWeight.w500,
              color: c.mutedFg,
            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ],
      ),
    );
  }
}

class _SubtleTag extends StatelessWidget {
  const _SubtleTag({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 1 * k),
      decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(4 * k)),
      child: Text(
        label,
        style: TapText.sans(
          10.6,
          height: 14.5,
          color: c.fg2,
        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
      ),
    );
  }
}

class _DangerTag extends StatelessWidget {
  const _DangerTag({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 1 * k),
      decoration: BoxDecoration(
        color: Color.lerp(c.surface, c.destructive, theme.dark ? 0.18 : 0.08)!,
        borderRadius: BorderRadius.circular(4 * k),
      ),
      child: Text(
        label,
        style: TapText.sans(10.6, height: 14.5, weight: FontWeight.w600, color: c.destructive),
      ),
    );
  }
}

class _TimelineStatusBanner extends StatelessWidget {
  const _TimelineStatusBanner({required this.controller, required this.onRetry});

  final TeamTimelineController controller;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final synced = controller.lastSyncedAt?.toLocal();
    final syncedText = synced == null
        ? ''
        : '最后同步 ${synced.hour.toString().padLeft(2, '0')}:${synced.minute.toString().padLeft(2, '0')}';
    final isError = controller.error != null;
    final text = controller.isOffline
        ? '连接已断开${syncedText.isEmpty ? '' : ' · $syncedText'}'
        : isError
        ? (syncedText.isEmpty ? '读取失败' : '读取失败 · $syncedText')
        : '超过 60 秒未同步${syncedText.isEmpty ? '' : ' · $syncedText'}';
    return Container(
      key: const ValueKey('team-timeline-status-banner'),
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
      decoration: BoxDecoration(
        color: c.muted,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Row(
        spacing: 8 * k,
        children: [
          TapIconView(isError ? TapIcon.circleAlert : TapIcon.clock, size: 13.5 * k, color: c.mutedFg),
          Expanded(
            child: Text(text, style: TapText.sans(11.2, height: 15.5, color: c.fg2)),
          ),
          TapButton(label: '重新读取', small: true, onPressed: onRetry),
        ],
      ),
    );
  }
}

class _TimelineMessageCard extends StatelessWidget {
  const _TimelineMessageCard({
    required this.icon,
    required this.title,
    required this.body,
    this.actionLabel,
    this.onAction,
  });

  final TapIcon icon;
  final String title;
  final String body;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 20 * k, vertical: 32 * k),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 8 * k,
        children: [
          TapIconView(icon, size: 22 * k, color: c.mutedFg),
          Text(
            title,
            style: TapText.sans(13.0, weight: FontWeight.w600, color: c.fg),
          ),
          Text(
            body,
            textAlign: TextAlign.center,
            style: TapText.sans(11.8, height: 16.5, color: c.mutedFg),
          ),
          if (actionLabel != null && onAction != null)
            Padding(
              padding: EdgeInsets.only(top: 4 * k),
              child: TapButton(label: actionLabel!, small: true, onPressed: onAction),
            ),
        ],
      ),
    );
  }
}
