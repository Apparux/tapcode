// 面板的效率與資源（前段）：任务耗时（`_Durations`，等待與處理合在一個區塊）、排队与执行（`_VerifyTurnaround`）、资源占用
// （`_Resources`），合併為精簡區塊。
part of 'team_dashboard.dart';

// ---- 瓶颈速览与锚点条 ----

/// 效率与资源顶部 4 格瓶颈速览卡与区块锚点跳转条。
class _EfficiencySummaryStrip extends StatelessWidget {
  const _EfficiencySummaryStrip({
    required this.efficiency,
    this.usage,
    required this.members,
    required this.hasDurations,
    required this.hasResources,
    required this.hasSpend,
    this.onJumpDurations,
    this.onJumpResources,
    this.onJumpSpend,
  });

  final DashboardEfficiency efficiency;
  final DashboardUsageReport? usage;
  final List<DashboardMember> members;
  final bool hasDurations;
  final bool hasResources;
  final bool hasSpend;
  final VoidCallback? onJumpDurations;
  final VoidCallback? onJumpResources;
  final VoidCallback? onJumpSpend;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final sortedVerify = sortVerifyDurations(efficiency.verify);
    final slowestVerify = sortedVerify.firstOrNull;
    final topResource = efficiency.resources.isEmpty
        ? null
        : (([...efficiency.resources])..sort((a, b) => b.utilization.compareTo(a.utilization))).first;
    final quotaGroups = deduplicateMemberQuotas(members);
    double? peakQuota;
    var anyExhausted = false;
    for (final group in quotaGroups) {
      if (group.exhausted) {
        anyExhausted = true;
        peakQuota = 1.0;
      }
      for (final limit in group.limits) {
        if (peakQuota == null || limit.share > peakQuota) peakQuota = limit.share;
      }
    }

    final verifyCell = slowestVerify != null
        ? (
            label: '最长验证',
            value: slowestVerify.turnaroundP50 != null
                ? dashboardDuration(slowestVerify.turnaroundP50!)
                : (slowestVerify.stackedSum > 0 ? dashboardDuration(slowestVerify.stackedSum) : '—'),
            note: slowestVerify.name,
            warn: false,
            onTap: onJumpResources,
          )
        : (
            label: '资源占用',
            value: topResource != null ? dashboardPercent(topResource.utilization) : '—',
            note: topResource == null
                ? '暂无资源数据'
                : (topResource.nearCapacity ? '${topResource.name} · 接近满载' : topResource.name),
            warn: topResource?.nearCapacity == true,
            onTap: onJumpResources,
          );

    final spendCell = usage != null && usage!.hasData
        ? (
            label: usage!.hasCost ? '窗内花费' : '窗内 Token',
            value: usage!.hasCost ? formatUsd(usage!.totalCostUsd) : formatTokens(usage!.totalIoTokens),
            note: usage!.cacheShare != null
                ? '缓存占比 ${dashboardPercent(usage!.cacheShare!)}'
                : '${usage!.byAgent.length} 个 CLI',
            warn: false,
            onTap: onJumpSpend,
          )
        : (
            label: '实时额度峰值',
            value: anyExhausted ? '已用完' : (peakQuota != null ? dashboardPercent(peakQuota) : '—'),
            note: quotaGroups.isEmpty ? '暂无额度信息' : '${quotaGroups.length} 组账号',
            warn: anyExhausted,
            onTap: onJumpSpend,
          );

    final cells = [
      (
        label: '等待中位',
        value: efficiency.taskWait.p50 != null ? dashboardDuration(efficiency.taskWait.p50!) : '—',
        note: efficiency.taskWait.p90 != null ? 'P90 ${dashboardDuration(efficiency.taskWait.p90!)}' : '创建到送达',
        warn: false,
        onTap: onJumpDurations,
      ),
      (
        label: '处理中位',
        value: efficiency.taskWork.p50 != null ? dashboardDuration(efficiency.taskWork.p50!) : '—',
        note: efficiency.taskWork.p90 != null ? 'P90 ${dashboardDuration(efficiency.taskWork.p90!)}' : '送达到完成',
        warn: false,
        onTap: onJumpDurations,
      ),
      verifyCell,
      spendCell,
    ];

    Widget buildCell(({String label, String value, String note, bool warn, VoidCallback? onTap}) cell) {
      final inner = Container(
        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
        decoration: BoxDecoration(
          color: c.surface,
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          spacing: 2 * k,
          children: [
            Text(
              cell.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(10.6786, height: 15.5, color: c.mutedFg),
            ),
            Text(
              cell.value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(
                15.0,
                height: 20.0,
                weight: FontWeight.w700,
                color: cell.warn ? c.destructive : c.fg,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
            Text(
              cell.note,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(
                10.2143,
                height: 14.5,
                color: c.fg2,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ],
        ),
      );
      if (cell.onTap == null) return inner;
      return TeamTap(label: '定位至${cell.label}', onTap: cell.onTap!, radius: TapSizes.radiusMd * k, child: inner);
    }

    final anchors = <(String, VoidCallback)>[
      if (hasDurations && onJumpDurations != null) ('任务耗时', onJumpDurations!),
      if (hasResources && onJumpResources != null) ('资源与验证', onJumpResources!),
      if (hasSpend && onJumpSpend != null) ('用量与额度', onJumpSpend!),
    ];

    return Column(
      key: const ValueKey('dashboard-efficiency-summary'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        LayoutBuilder(
          builder: (context, box) {
            if (box.maxWidth >= 560 * k) {
              return Row(
                spacing: 8 * k,
                children: [for (final cell in cells) Expanded(child: buildCell(cell))],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8 * k,
              children: [
                Row(
                  spacing: 8 * k,
                  children: [
                    Expanded(child: buildCell(cells[0])),
                    Expanded(child: buildCell(cells[1])),
                  ],
                ),
                Row(
                  spacing: 8 * k,
                  children: [
                    Expanded(child: buildCell(cells[2])),
                    Expanded(child: buildCell(cells[3])),
                  ],
                ),
              ],
            );
          },
        ),
        if (anchors.length > 1)
          Wrap(
            spacing: 6 * k,
            runSpacing: 4 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('快速定位', style: TapText.sans(10.6786, height: 15.5, color: c.mutedFg)),
              for (final (label, onTap) in anchors)
                TeamTap(
                  label: '跳转至$label',
                  onTap: onTap,
                  radius: TapSizes.radiusPill,
                  child: Container(
                    padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 3 * k),
                    decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
                    child: Text(
                      label,
                      style: TapText.sans(10.6786, height: 15.0, weight: FontWeight.w500, color: c.fg2),
                    ),
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

// ---- 任务等待、任务处理 ----

/// 任務耗時：一個區塊「任务耗时」，裡面等待與處理各一欄（不用雙 y 軸），每欄顯示中位數、P90、
/// 小樣本提示與每桶中位數折線，並提供表格檢視。寬度足夠時並排，窄時上下排；窗內沒有樣本的那一欄不畫。
class _Durations extends StatelessWidget {
  const _Durations({required this.wait, required this.work, required this.window, required this.now});

  final DashboardDurationMetric wait;
  final DashboardDurationMetric work;
  final DashboardWindow window;
  final int now;

  String? _structureConclusion() {
    final w = wait.p50;
    final p = work.p50;
    if (w == null || p == null || (w <= 0 && p <= 0)) return null;
    final total = w + p;
    if (total <= 0) return null;
    final waitShare = (w / total).clamp(0.0, 1.0);
    final workShare = 1.0 - waitShare;
    if (waitShare >= 0.35) {
      return '结构结论：派发等待占 ${dashboardPercent(waitShare)}，排队等待偏高，建议关注成员并发负载';
    }
    if (waitShare >= 0.15) {
      return '结构结论：处理耗时占 ${dashboardPercent(workShare)}，等待耗时占 ${dashboardPercent(waitShare)}，衔接基本平稳';
    }
    return '结构结论：主要耗时集中在任务处理（占 ${dashboardPercent(workShare)}），派发等待极短';
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final cards = [
      if (wait.count > 0 || wait.p50 != null)
        _DurationCard(
          key: const ValueKey('dashboard-duration:wait'),
          title: '等待（创建到送达）',
          icon: TapIcon.clock,
          metric: wait,
          window: window,
          now: now,
          bare: true,
        ),
      if (work.count > 0 || work.p50 != null)
        _DurationCard(
          key: const ValueKey('dashboard-duration:work'),
          title: '处理（送达到完成）',
          icon: TapIcon.timer,
          metric: work,
          window: window,
          now: now,
          bare: true,
        ),
    ];
    final conclusion = _structureConclusion();
    return UsageSection(
      title: '任务耗时',
      icon: TapIcon.timer,
      children: [
        if (cards.isEmpty)
          Text('窗内暂无已完成任务', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg))
        else ...[
          if (conclusion != null)
            Container(
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
              decoration: BoxDecoration(
                color: c.muted.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Text(
                conclusion,
                style: TapText.sans(
                  10.6786,
                  height: 16.0179,
                  color: c.fg2,
                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            ),
          LayoutBuilder(
            builder: (context, box) {
              if (cards.length == 2 && box.maxWidth >= 420 * k) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 16 * k,
                  children: [for (final card in cards) Expanded(child: card)],
                );
              }
              return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 14 * k, children: cards);
            },
          ),
        ],
      ],
    );
  }
}

class _DurationCard extends StatefulWidget {
  const _DurationCard({
    super.key,
    required this.title,
    required this.icon,
    required this.metric,
    required this.window,
    required this.now,
    this.bare = false,
  });

  final String title;
  final TapIcon icon;

  /// 放在合併的區塊裡：不畫外框，只畫小標（[DashboardPart]）。
  final bool bare;
  final DashboardDurationMetric metric;
  final DashboardWindow window;
  final int now;

  @override
  State<_DurationCard> createState() => _DurationCardState();
}

class _DurationCardState extends State<_DurationCard> {
  var _table = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final palette = chartPalette(context);
    final metric = widget.metric;
    final tz = widget.window.tz ?? clock.now().timeZoneOffset.inMinutes;
    final bucketKind = widget.window.bucketKind;
    final series = windowSeries<DurationBucket>(
      [for (final bucket in metric.series) (at: bucket.at, value: bucket)],
      bucketKind,
      windowFrom: widget.window.from,
      windowTo: widget.window.to,
    );
    final hasSeries = series.any((point) => point.value.p50 != null);

    var peak = 0.0;
    for (final point in series) {
      if (point.value.p50 != null && point.value.p50! > peak) peak = point.value.p50!;
    }
    final ceiling = niceDurationCeiling(peak);
    final labels = bucketLabels([for (final point in series) point.at], bucketKind, tz: tz, now: widget.now);

    final numSize = UiScale.touchOf(context) ? 16.5 : 18.5714;
    final headline = Wrap(
      spacing: 8 * k,
      runSpacing: 2 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        // 4 節：指標卡大數字使用比例數字，不用等寬數字。
        Text(
          metric.p50 == null ? '—' : dashboardDuration(metric.p50!),
          style: TapText.sans(
            numSize,
            height: numSize * 1.18,
            weight: FontWeight.w700,
            color: c.fg,
            letterSpacing: -0.02 * numSize,
          ),
        ),
        if (metric.p90 != null)
          Text(
            'P90 ${dashboardDuration(metric.p90!)}',
            style: TapText.sans(
              11.1429,
              height: 16.7143,
              color: c.mutedFg,
            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        if (metric.smallSample)
          Text('样本 ${metric.count} 个', style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
      ],
    );

    Widget buildTable() {
      if (series.isEmpty) {
        return Text('窗内暂无已完成任务', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg));
      }
      // 每桶僅有中位與樣本數（照 2.1 與後端結構），P90 顯示於標題大數字旁。
      return ChartTable(
        semanticsLabel: '${widget.title}明细',
        columns: [chartColumn('时间', left: true, flex: 2), chartColumn('中位', flex: 2), chartColumn('样本', flex: 1)],
        rows: [
          for (final (i, point) in series.indexed)
            [labels[i], point.value.p50 == null ? '—' : dashboardDuration(point.value.p50!), '${point.value.count}'],
        ],
      );
    }

    return DashboardPart(
      bare: widget.bare,
      title: widget.title,
      icon: widget.icon,
      trailing: DashboardViewToggle(table: _table, onToggle: () => setState(() => _table = !_table)),
      children: [
        headline,
        if (_table)
          buildTable()
        else if (!hasSeries)
          Text('窗内暂无已完成任务', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg))
        else
          TrendLineChart(
            series: [
              (name: '中位', color: palette.category(0), values: [for (final point in series) point.value.p50]),
            ],
            labels: labels,
            format: dashboardDuration,
            zeroLabel: '0',
            maxValue: ceiling,
            height: 86,
            axisWidth: 48,
            legend: false,
            semanticsLabel: '${widget.title}中位趋势',
            detail: (_, bucketIndex) {
              final count = series[bucketIndex].value.count;
              return count > 0 ? '样本 $count 个' : null;
            },
          ),
      ],
    );
  }
}

// ---- 排队与执行（中位） ----

/// 驗證排隊與執行（1.3.2、3.2、4）：每個驗證名稱一條堆疊橫條（排隊第 1 階、執行第 3 階），依兩段總長由長到短排序；
/// 總長不稱為中位數，滑過或點擊顯示排隊／執行的中位與 P90 以及周轉中位數，另附表格檢視。
class _VerifyTurnaround extends StatefulWidget {
  const _VerifyTurnaround({required this.items, this.bare = false});

  final List<VerifyDurationItem> items;
  final bool bare;

  @override
  State<_VerifyTurnaround> createState() => _VerifyTurnaroundState();
}

class _VerifyTurnaroundState extends State<_VerifyTurnaround> {
  var _table = false;
  String? _activeName;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final palette = chartPalette(context);
    final sorted = sortVerifyDurations(widget.items);
    final most = sorted.fold<double>(0, (top, item) => math.max(top, item.stackedSum));

    // 5.4：排隊使用第 1 階，執行使用第 3 階。
    final queueColor = palette.ramp[0];
    final runColor = palette.ramp[2];
    final active = _activeName == null
        ? sorted.firstOrNull
        : (sorted.where((item) => item.name == _activeName).firstOrNull ?? sorted.firstOrNull);

    String fmtOpt(double? ms) => ms == null ? '—' : dashboardDuration(ms);

    Widget buildBars() {
      if (sorted.isEmpty) {
        return Text('窗内暂无验证记录', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg));
      }
      final nameStyle = TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg);
      final valueStyle = TapText.sans(
        11.1429,
        height: 16.7143,
        color: c.fg2,
      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          for (final item in sorted)
            Builder(
              builder: (context) {
                final selected = active?.name == item.name;
                return _FocusableRow(
                  onFocused: (focused) {
                    if (focused) setState(() => _activeName = item.name);
                  },
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    onEnter: (_) => setState(() => _activeName = item.name),
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => setState(() => _activeName = item.name),
                      child: Semantics(
                        selected: selected,
                        label:
                            '${item.name}：排队中位 ${fmtOpt(item.queueP50)}，执行中位 ${fmtOpt(item.runP50)}，周转中位 ${fmtOpt(item.turnaroundP50)}',
                        excludeSemantics: true,
                        child: Container(
                          padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 4 * k),
                          decoration: BoxDecoration(
                            color: selected ? c.muted.withValues(alpha: 0.72) : null,
                            border: Border.all(
                              color: selected ? c.brand.withValues(alpha: 0.45) : const Color(0x00000000),
                              width: k,
                            ),
                            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                          ),
                          child: LayoutBuilder(
                            builder: (context, box) {
                              final bar = StackedBar(
                                total: most <= 0 ? 1 : most,
                                parts: [
                                  (value: item.queueP50 ?? 0, color: queueColor, label: '排队'),
                                  (value: item.runP50 ?? 0, color: runColor, label: '执行'),
                                ],
                              );
                              final sumText = item.stackedSum > 0 ? dashboardDuration(item.stackedSum) : '—';
                              final label = item.smallSample ? '${item.name}（样本 ${item.count} 个）' : item.name;
                              final activeNameStyle = selected
                                  ? nameStyle.copyWith(fontWeight: tapWeight(FontWeight.w600))
                                  : nameStyle;
                              if (box.maxWidth < 340 * k) {
                                return Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  spacing: 4 * k,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            label,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: activeNameStyle,
                                          ),
                                        ),
                                        SizedBox(width: 8 * k),
                                        Text(sumText, style: valueStyle),
                                      ],
                                    ),
                                    bar,
                                  ],
                                );
                              }
                              return Row(
                                spacing: 10 * k,
                                children: [
                                  SizedBox(
                                    width: 112 * k,
                                    child: Text(
                                      label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: activeNameStyle,
                                    ),
                                  ),
                                  Expanded(child: bar),
                                  ConstrainedBox(
                                    constraints: BoxConstraints(minWidth: 56 * k),
                                    child: Text(sumText, textAlign: TextAlign.right, style: valueStyle),
                                  ),
                                ],
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          if (active != null)
            // 5.1：不新增色面，以 1px 中性框線承載上方說明。
            Container(
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
              decoration: BoxDecoration(
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Text(
                '${active.name}（${active.count} 次）：排队 ${fmtOpt(active.queueP50)}（P90 ${fmtOpt(active.queueP90)}）· '
                '执行 ${fmtOpt(active.runP50)}（P90 ${fmtOpt(active.runP90)}）· '
                '周转中位 ${fmtOpt(active.turnaroundP50)}（P90 ${fmtOpt(active.turnaroundP90)}）',
                style: TapText.sans(
                  10.6786,
                  height: 16.0179,
                  color: c.fg2,
                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            ),
          Wrap(
            spacing: 10 * k,
            runSpacing: 4 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ChartLegend(entries: [legendEntry(queueColor, '排队'), legendEntry(runColor, '执行')]),
              Text('两段相加，周转中位见上方说明', style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
            ],
          ),
        ],
      );
    }

    Widget buildTable() {
      if (sorted.isEmpty) {
        return Text('窗内暂无验证记录', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg));
      }
      final layout = DashboardLayout.of(context);
      final narrow = layout.phone || layout.width < 520 * k;
      if (narrow) {
        return ChartTable(
          semanticsLabel: '排队与执行明细',
          columns: [
            chartColumn('验证', left: true, flex: 3),
            chartColumn('排队', flex: 2),
            chartColumn('执行', flex: 2),
            chartColumn('周转', flex: 2),
          ],
          rows: [
            for (final item in sorted)
              [item.name, fmtOpt(item.queueP50), fmtOpt(item.runP50), fmtOpt(item.turnaroundP50)],
          ],
        );
      }
      return ChartTable(
        semanticsLabel: '排队与执行明细',
        columns: [
          chartColumn('验证', left: true, flex: 3),
          chartColumn('次数', flex: 1),
          chartColumn('排队中位', flex: 2),
          chartColumn('排队 P90', flex: 2),
          chartColumn('执行中位', flex: 2),
          chartColumn('执行 P90', flex: 2),
          chartColumn('周转中位', flex: 2),
        ],
        rows: [
          for (final item in sorted)
            [
              item.name,
              '${item.count}',
              fmtOpt(item.queueP50),
              fmtOpt(item.queueP90),
              fmtOpt(item.runP50),
              fmtOpt(item.runP90),
              fmtOpt(item.turnaroundP50),
            ],
        ],
      );
    }

    return DashboardPart(
      bare: widget.bare,
      title: '排队与执行（中位）',
      icon: TapIcon.history,
      trailing: DashboardViewToggle(table: _table, onToggle: () => setState(() => _table = !_table)),
      children: [_table ? buildTable() : buildBars()],
    );
  }
}

// ---- 构建机占用 ----

/// 資源佔用（1.3.3、3.2、4、7.3）：進度條（占用率）＋ 排隊與執行數；僅在 `limit > 1` 時另列平均并行與满载率；
/// 占用率 ≥ 90% 時旁寫「接近满载」（只加文字、不換顏色）；附每桶占用率折線與表格檢視；注明「仅统计团队验证」。
class _Resources extends StatefulWidget {
  const _Resources({required this.resources, required this.window, required this.now, this.bare = false});

  final List<DashboardResource> resources;
  final bool bare;
  final DashboardWindow window;
  final int now;

  @override
  State<_Resources> createState() => _ResourcesState();
}

class _ResourcesState extends State<_Resources> {
  var _table = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final palette = chartPalette(context);
    final resources = widget.resources;
    final tz = widget.window.tz ?? clock.now().timeZoneOffset.inMinutes;
    final title = resources.length == 1 && resources.first.name.isNotEmpty ? '${resources.first.name} 占用' : '资源占用';

    Widget buildResource(DashboardResource res) {
      final bucketKind = widget.window.bucketKind;
      final points = windowSeries<ResourceBucket>(
        [for (final point in res.series) (at: point.at, value: point)],
        bucketKind,
        windowFrom: widget.window.from,
        windowTo: widget.window.to,
      );
      final hasSeries = points.any((point) => point.value.utilization != null);
      final labels = bucketLabels([for (final point in points) point.at], bucketKind, tz: tz, now: widget.now);
      final metaStyle = TapText.sans(
        11.1429,
        height: 16.7143,
        color: c.fg2,
      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
      final subStyle = TapText.sans(
        10.6786,
        height: 16.0179,
        color: c.mutedFg,
      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          if (resources.length > 1)
            Text(
              res.name,
              style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w600, color: c.fg),
            ),
          Wrap(
            spacing: 10 * k,
            runSpacing: 4 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6 * k,
                children: [
                  Text(
                    '占用率 ${dashboardPercent(res.utilization)}',
                    style: TapText.sans(
                      12.0714,
                      height: 18.1071,
                      weight: FontWeight.w600,
                      color: c.fg,
                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                  if (res.nearCapacity)
                    // 4 節：占用率 90% 以上時只加文字「接近满载」、不換顏色。
                    Text('接近满载', style: metaStyle),
                ],
              ),
              Text('排队 ${res.queued} · 执行 ${res.running}', style: metaStyle),
            ],
          ),
          // 5.4：進度條填色固定用色階第 3 階，不用琥珀或危險色。
          Semantics(
            label:
                '${res.name} 占用率 ${dashboardPercent(res.utilization)}${res.nearCapacity ? '，接近满载' : ''}，排队 ${res.queued}，执行 ${res.running}',
            excludeSemantics: true,
            child: BarFill(share: res.utilization, color: palette.ramp[2], track: palette.track, height: 10),
          ),
          if (res.showParallel)
            Text(
              [
                '并行上限 ${res.limit}',
                if (res.parallel != null) '平均并行 ${res.parallel!.toStringAsFixed(2)}',
                if (res.saturation != null) '满载率 ${dashboardPercent(res.saturation!)}',
              ].join(' · '),
              key: ValueKey('dashboard-resource-parallel:${res.name}'),
              style: subStyle,
            ),
          if (_table)
            if (points.isEmpty)
              Text('窗内暂无记录', style: subStyle)
            else
              ChartTable(
                semanticsLabel: '${res.name} 占用率明细',
                columns: [chartColumn('时间', left: true, flex: 2), chartColumn('占用率', flex: 1)],
                rows: [
                  for (final (i, point) in points.indexed)
                    [labels[i], point.value.utilization == null ? '—' : dashboardPercent(point.value.utilization!)],
                ],
              )
          else if (hasSeries)
            TrendLineChart(
              series: [
                (name: '占用率', color: palette.ramp[2], values: [for (final point in points) point.value.utilization]),
              ],
              labels: labels,
              format: dashboardPercent,
              maxValue: 1,
              height: 82,
              legend: false,
              semanticsLabel: '${res.name} 占用率趋势',
            ),
        ],
      );
    }

    return DashboardPart(
      bare: widget.bare,
      title: title,
      icon: TapIcon.server,
      trailing: DashboardViewToggle(table: _table, onToggle: () => setState(() => _table = !_table)),
      children: [
        if (resources.isEmpty)
          Text('暂无验证资源数据', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg))
        else
          for (final (index, res) in resources.indexed) ...[
            if (index > 0) Container(height: k, color: c.border),
            buildResource(res),
          ],
        Text('仅统计团队验证', style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
      ],
    );
  }
}
