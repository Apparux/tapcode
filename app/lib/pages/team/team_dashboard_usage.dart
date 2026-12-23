// 面板的效率與資源（後段）：Token 与花费（`_Usage`）、额度（`_Quota`）
// Token 與額度區塊。
part of 'team_dashboard.dart';

// ---- Token 与花费 ----

enum _DashboardUsageMetric { cost, tokens }

/// Token 与花费（1.3.4、2.3、3.2、4、7.3）：獨立接口 `GET /teams/{id}/dashboard/usage`；打開與換時間窗讀一次（快取 5 分鐘），
/// 點「重新统计」才強制重讀，不跟隨 `lastSeq`。第一層為每個 CLI 一條橫條（由大到小），第二層為每桶堆疊柱，兩層顏色一致
/// （依 claude / codex / agy 固定類別色）。另支援測試注入固定狀態以截出「一般資料」「正在统计…」「讀取失敗」黃金圖。
class _Usage extends StatefulWidget {
  const _Usage({
    this.controller,
    required this.window,
    required this.now,
    this.tasksDone,
    this.overrideData,
    this.overrideLoading,
    this.overrideError,
    this.onRetryOverride,
    this.bare = false,
  });

  /// 放在合併的區塊裡：不畫外框，只畫小標（[DashboardPart]）。
  final bool bare;
  final TeamDashboardUsageController? controller;
  final DashboardWindow window;
  final int now;

  /// 時間窗內已完成任務數（用於推算單任務均價／單任務均值）。
  final int? tasksDone;

  /// 區塊級測試／黃金截圖用：直接提供固定狀態，略過網路請求。
  final DashboardUsageReport? overrideData;
  final bool? overrideLoading;
  final String? overrideError;
  final VoidCallback? onRetryOverride;

  @override
  State<_Usage> createState() => _UsageState();
}

class _UsageState extends State<_Usage> {
  _DashboardUsageMetric? _metric;
  var _table = false;
  int? _pickedBucket;

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    if (controller == null) {
      return _buildContent(
        context,
        report: widget.overrideData,
        loading: widget.overrideLoading ?? false,
        error: widget.overrideError,
        onReload: widget.onRetryOverride,
      );
    }
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => _buildContent(
        context,
        report: widget.overrideData ?? controller.data,
        loading: widget.overrideLoading ?? controller.loading,
        error: widget.overrideError ?? controller.error,
        onReload: widget.onRetryOverride ?? () => unawaited(controller.load(force: true)),
      ),
    );
  }

  Widget _buildContent(
    BuildContext context, {
    required DashboardUsageReport? report,
    required bool loading,
    required String? error,
    required VoidCallback? onReload,
  }) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final palette = chartPalette(context);
    final phone = DashboardLayout.of(context).phone;
    final effectiveWindow = report?.window ?? widget.window;
    final tz = effectiveWindow.tz ?? clock.now().timeZoneOffset.inMinutes;
    final bucketKind = effectiveWindow.bucketKind;

    final hasCost = report?.hasCost ?? false;
    final shownMetric = hasCost ? (_metric ?? _DashboardUsageMetric.cost) : _DashboardUsageMetric.tokens;
    final isCost = shownMetric == _DashboardUsageMetric.cost;

    final modeSwitch = hasCost
        ? _CardModeSwitch<_DashboardUsageMetric>(
            label: '用量显示方式',
            keyPrefix: 'dashboard-usage-metric',
            options: const [(_DashboardUsageMetric.cost, '花费'), (_DashboardUsageMetric.tokens, 'Token')],
            value: shownMetric,
            onSelect: (next) => setState(() => _metric = next),
          )
        : null;

    final reloadButton = onReload == null
        ? null
        : InspIconButton(
            icon: TapIcon.rotateCw,
            label: '重新统计',
            small: true,
            size: 13,
            busy: loading && report != null,
            onTap: loading ? null : onReload,
          );
    final toggle = report != null && report.hasData
        ? DashboardViewToggle(table: _table, onToggle: () => setState(() => _table = !_table))
        : null;

    final trailing = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4 * k,
      children: [if (!phone && !_table && modeSwitch != null) modeSwitch, ?reloadButton, ?toggle],
    );

    Widget buildBody() {
      // 2.3：第一次統計要掃 CLI 紀錄，尚無資料時顯示「正在统计…」。
      if (report == null && loading) {
        return Padding(
          padding: EdgeInsets.symmetric(vertical: 20 * k),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 8 * k,
            children: [
              Spinner(size: 15 * k, color: c.mutedFg),
              Text('正在统计…', style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
            ],
          ),
        );
      }
      // 2.3：讀取失敗且沒有舊資料時顯示原因與「重试」。
      if (report == null && error != null) {
        return Padding(
          padding: EdgeInsets.symmetric(vertical: 12 * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              FormError(error),
              if (onReload != null)
                TapButton(
                  label: '重试',
                  icon: TapIcon.rotateCw,
                  iconSize: 13 * k,
                  gap: 6,
                  small: true,
                  onPressed: onReload,
                ),
            ],
          ),
        );
      }
      if (report == null || !report.hasData) {
        return Text('窗内暂无用量记录', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg));
      }

      // 第一層：每個 CLI 一條橫條，由大到小；Token 模式兩層統一使用 input + output 口徑，確保上下加總一致（快取另行列出）。
      final agentsRanked = [...report.byAgent]
        ..sort((a, b) {
          final va = isCost ? (a.costUsd ?? 0) : a.ioTokens.toDouble();
          final vb = isCost ? (b.costUsd ?? 0) : b.ioTokens.toDouble();
          final cmp = vb.compareTo(va);
          return cmp != 0 ? cmp : dashboardAgentRank(a.agent).compareTo(dashboardAgentRank(b.agent));
        });
      final topValue = agentsRanked.fold<double>(
        0,
        (most, item) => math.max(most, isCost ? (item.costUsd ?? 0) : item.ioTokens.toDouble()),
      );

      // 第二層：按 CLI 固定順序堆疊每桶（claude / codex / agy / 其他）。
      final agentsInStackOrder = [...report.byAgent]
        ..sort((a, b) {
          final r = dashboardAgentRank(a.agent).compareTo(dashboardAgentRank(b.agent));
          return r != 0 ? r : a.agent.compareTo(b.agent);
        });
      final bucketPoints = windowSeries<int>(
        [for (final at in report.bucketTimestamps) (at: at, value: at)],
        bucketKind,
        windowFrom: effectiveWindow.from,
        windowTo: effectiveWindow.to,
      );
      final bucketLabelList = bucketLabels([for (final bp in bucketPoints) bp.at], bucketKind, tz: tz, now: widget.now);

      // 建立 (agent -> (at -> bucket)) 查找表。
      final lookup = <String, Map<int, AgentUsageBucket>>{
        for (final agent in agentsInStackOrder) agent.agent: {for (final point in agent.series) point.at: point},
      };

      Widget buildChart() {
        final nameStyle = TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg);
        final valueStyle = TapText.sans(
          11.6071,
          height: 17.4107,
          weight: FontWeight.w500,
          color: c.fg2,
        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);

        Widget? columnSection;
        if (bucketPoints.isNotEmpty) {
          final last = bucketPoints.length - 1;
          final index = (_pickedBucket ?? last).clamp(0, last);
          final selectedPoint = bucketPoints[index];
          final selectedAt = selectedPoint.at;

          double valueOf(AgentUsageBucket? point) =>
              point == null ? 0 : (isCost ? (point.costUsd ?? 0) : (point.input + point.output).toDouble());

          var maxBucket = 0.0;
          for (final bp in bucketPoints) {
            var sum = 0.0;
            for (final agent in agentsInStackOrder) {
              sum += valueOf(lookup[agent.agent]?[bp.at]);
            }
            if (sum > maxBucket) maxBucket = sum;
          }
          final ceiling = niceCeiling(maxBucket);
          final tickIndices = bucketPoints.length <= 2
              ? [for (var i = 0; i < bucketPoints.length; i++) i]
              : [0, last ~/ 2, last];

          final readoutStyle = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
          final strongStyle = readoutStyle.copyWith(
            color: c.fg,
            fontWeight: tapWeight(FontWeight.w600),
            fontFeatures: const [FontFeature.tabularFigures()],
          );

          String formatMetric(double v) => isCost ? formatUsd(v) : formatTokens(v);

          final bucketTitle = switch (bucketKind) {
            ChartBucket.hour => '每小时（堆叠）',
            ChartBucket.week => '每周（堆叠）',
            ChartBucket.day => '每日（堆叠）',
          };
          final bucketSemantics = switch (bucketKind) {
            ChartBucket.hour => isCost ? '每小时各 CLI 花费' : '每小时各 CLI Token',
            ChartBucket.week => isCost ? '每周各 CLI 花费' : '每周各 CLI Token',
            ChartBucket.day => isCost ? '每日各 CLI 花费' : '每日各 CLI Token',
          };

          columnSection = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6 * k,
            children: [
              LayoutBuilder(
                builder: (context, headerBox) {
                  final titleWidget = Text(
                    bucketTitle,
                    style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.mutedFg),
                  );
                  if (agentsInStackOrder.length <= 1) return titleWidget;
                  final legendWidget = ChartLegend(
                    entries: [
                      for (final agent in agentsInStackOrder)
                        legendEntry(_dashboardAgentColor(palette, agent.agent), agent.agent),
                    ],
                  );
                  // 窄屏／手機改上下兩行，桌面用 Expanded 包裹，避免 3+ CLI 圖例在 390px 下 RenderFlex 溢出。
                  if (phone || headerBox.maxWidth < 360 * k) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 4 * k,
                      children: [titleWidget, legendWidget],
                    );
                  }
                  return Row(
                    spacing: 10 * k,
                    children: [
                      titleWidget,
                      Expanded(
                        child: Align(alignment: Alignment.centerRight, child: legendWidget),
                      ),
                    ],
                  );
                },
              ),
              Semantics(
                liveRegion: true,
                child: Wrap(
                  spacing: 10 * k,
                  runSpacing: 2 * k,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(bucketLabelList[index], style: strongStyle),
                    for (final agent in agentsInStackOrder)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 4 * k,
                        children: [
                          LegendMark(color: _dashboardAgentColor(palette, agent.agent)),
                          Text(formatMetric(valueOf(lookup[agent.agent]?[selectedAt])), style: strongStyle),
                          Text(agent.agent, style: readoutStyle),
                        ],
                      ),
                  ],
                ),
              ),
              BucketColumnChart(
                count: bucketPoints.length,
                // BucketColumnChart 的 segments 由上到下，將固定順序反轉使第一個 CLI（claude）在最底。
                segments: (bucketIndex) {
                  final at = bucketPoints[bucketIndex].at;
                  return [
                    for (final agent in agentsInStackOrder.reversed)
                      (value: valueOf(lookup[agent.agent]?[at]), color: _dashboardAgentColor(palette, agent.agent)),
                  ];
                },
                ceiling: ceiling,
                ceilingLabel: formatMetric(ceiling),
                selected: index,
                onSelect: (next) => setState(() => _pickedBucket = next),
                semanticsLabel: bucketSemantics,
                describe: (bucketIndex) {
                  final bp = bucketPoints[bucketIndex];
                  final label = bucketLabelList[bucketIndex];
                  final parts = [
                    for (final agent in agentsInStackOrder)
                      '${agent.agent} ${formatMetric(valueOf(lookup[agent.agent]?[bp.at]))}',
                  ];
                  return '$label：${parts.join('，')}';
                },
                ticks: tickIndices,
                tickLabel: (bucketIndex) => bucketLabelList[bucketIndex],
              ),
            ],
          );
        }

        final totalCost = report.totalCostUsd;
        final totalIo = report.totalIoTokens;
        final cacheShare = report.cacheShare;
        final doneCount = widget.tasksDone;
        final summaryBits = <String>[
          if (isCost) '合计 ${formatUsd(totalCost)}${report.costPartial ? '+' : ''}' else '合计 ${formatTokens(totalIo)}',
          if (doneCount != null && doneCount > 0)
            isCost ? '单任务均价 ${formatUsd(totalCost / doneCount)}' : '单任务均值 ${formatTokens(totalIo / doneCount)}',
          if (cacheShare != null) '缓存占比 ${dashboardPercent(cacheShare)}',
        ];

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12 * k,
          children: [
            if (summaryBits.isNotEmpty)
              Wrap(
                spacing: 10 * k,
                runSpacing: 4 * k,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final (i, bit) in summaryBits.indexed)
                    Text(
                      bit,
                      style: TapText.sans(
                        11.1429,
                        height: 16.7143,
                        weight: i == 0 ? FontWeight.w600 : FontWeight.w400,
                        color: i == 0 ? c.fg : c.fg2,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                ],
              ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8 * k,
              children: [
                for (final item in agentsRanked)
                  Builder(
                    builder: (context) {
                      final color = _dashboardAgentColor(palette, item.agent);
                      final val = isCost ? (item.costUsd ?? 0) : item.ioTokens.toDouble();
                      final text = isCost ? formatUsd(val) : formatTokens(item.ioTokens);
                      return Semantics(
                        label: '${item.agent}：$text',
                        excludeSemantics: true,
                        child: LayoutBuilder(
                          builder: (context, box) {
                            final bar = BarFill(share: topValue <= 0 ? 0 : val / topValue, color: color, height: 10);
                            final lead = Row(
                              mainAxisSize: MainAxisSize.min,
                              spacing: 6 * k,
                              children: [
                                LegendMark(color: color),
                                Flexible(
                                  child: Text(
                                    item.agent,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: nameStyle,
                                  ),
                                ),
                              ],
                            );
                            if (box.maxWidth < 300 * k) {
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                spacing: 4 * k,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(child: lead),
                                      SizedBox(width: 8 * k),
                                      Text(text, style: valueStyle),
                                    ],
                                  ),
                                  bar,
                                ],
                              );
                            }
                            return Row(
                              spacing: 10 * k,
                              children: [
                                SizedBox(width: 78 * k, child: lead),
                                Expanded(child: bar),
                                ConstrainedBox(
                                  constraints: BoxConstraints(minWidth: 52 * k),
                                  child: Text(text, textAlign: TextAlign.right, style: valueStyle),
                                ),
                              ],
                            );
                          },
                        ),
                      );
                    },
                  ),
              ],
            ),
            ?columnSection,
            if (!isCost && report.totalCache > 0)
              Text(
                '输入与输出合计（另有缓存 ${formatTokens(report.totalCache)}）',
                style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
              ),
            if (isCost && report.costPartial)
              Text('部分模型未收录价格，花费偏低', style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
          ],
        );
      }

      Widget buildTable() {
        final rows = <List<String>>[];
        if (bucketPoints.isNotEmpty) {
          for (var i = bucketPoints.length - 1; i >= 0; i--) {
            final bp = bucketPoints[i];
            final label = bucketLabelList[i];
            for (final agent in agentsInStackOrder) {
              final point = lookup[agent.agent]?[bp.at];
              if (point == null || (point.ioTokens == 0 && (point.costUsd ?? 0) == 0)) continue;
              rows.add([
                label,
                agent.agent,
                formatTokens(point.input),
                formatTokens(point.output),
                point.costUsd == null ? '—' : formatUsd(point.costUsd!),
              ]);
            }
          }
        }
        if (rows.isEmpty) {
          for (final agent in agentsRanked) {
            rows.add([
              '合计',
              agent.agent,
              formatTokens(agent.input),
              formatTokens(agent.output),
              agent.costUsd == null ? '—' : formatUsd(agent.costUsd!),
            ]);
          }
        }
        return ChartTable(
          semanticsLabel: 'Token 与花费明细',
          columns: [
            chartColumn('日期', left: true, flex: 2),
            chartColumn('CLI', left: true, flex: 2),
            chartColumn('输入', flex: 2),
            chartColumn('输出', flex: 2),
            chartColumn('花费', flex: 2),
          ],
          rows: rows,
        );
      }

      return AnimatedOpacity(
        opacity: loading ? 0.6 : 1,
        duration: TapMotion.fast,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [if (error != null) FormError(error), _table ? buildTable() : buildChart()],
        ),
      );
    }

    return DashboardPart(
      bare: widget.bare,
      title: 'Token 与花费',
      icon: TapIcon.receipt,
      trailing: trailing,
      children: [
        if (phone && !_table && modeSwitch != null) Align(alignment: Alignment.centerLeft, child: modeSwitch),
        buildBody(),
      ],
    );
  }
}

// ---- 额度 ----

/// 額度：依 (`agent`, `profile`) 去重，列出共用成員；
/// 未用完用色階第 3 階（不用琥珀），並以 [SegmentedBar] 的 `markerRatio` 繪製時間窗配速豎標；
/// 用完時換危險色並附圖示與「额度已用完 · 18:00 重置」；標題右側標註「实时快照」。
class _Quota extends StatelessWidget {
  const _Quota({required this.members, required this.window, required this.now, this.bare = false});

  final bool bare;

  final List<DashboardMember> members;
  final DashboardWindow window;
  final int now;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final palette = chartPalette(context);
    final tz = window.tz ?? clock.now().timeZoneOffset.inMinutes;
    final groups = deduplicateMemberQuotas(members);

    final rows = <({String name, double share, String text, Color color, String? note, Widget? icon, double? pace})>[];
    for (final group in groups) {
      final shared = group.members.join('、');
      final title = shared.isEmpty ? group.agent : '${group.agent} · $shared';
      if (group.exhausted) {
        rows.add((
          name: title,
          share: 1.0,
          text: dashboardQuotaExhaustedText(group.quota?.resetsAt, now: now, tz: tz),
          color: c.destructive,
          note: group.quota?.label,
          icon: TapIconView(TapIcon.circleX, size: 12 * k, color: c.destructive),
          pace: null,
        ));
        continue;
      }
      for (final limit in group.limits) {
        // 後端 `limits[].resetsAt` 為 Unix 秒（與 `quota.resetsAt` 的毫秒不同），沿用既有 `resetText`、`limitLabel` 與 `limitTimeShare`。
        final expired = limit.isExpiredAt(now);
        final reset = limit.resetsAt != null && limit.resetsAt! > 0 ? resetText(limit.resetsAt, now) : '';
        final resetNote = expired
            ? '${limit.label} · 已重置，待更新'
            : (reset.isNotEmpty ? '${limit.label} · $reset' : limit.label);
        final pace = expired
            ? null
            : limitTimeShare(
                Limit(
                  kind: limit.kind,
                  usedPercent: limit.usedPercent,
                  resetsAt: limit.resetsAt,
                  windowMinutes: limit.windowMinutes,
                  at: limit.at,
                  reset: expired,
                ),
                now,
              );
        rows.add((
          name: title,
          share: expired ? 0.0 : limit.share,
          text: expired ? '0%' : '${limit.usedPercent.round()}%',
          // 5.1：額度未用完一律用色階第 3 階，絕不使用琥珀。
          color: palette.ramp[2],
          note: resetNote,
          icon: null,
          pace: pace,
        ));
      }
    }

    final hasPace = rows.any((item) => item.pace != null);
    final nameStyle = TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg);
    final valueStyle = TapText.sans(
      11.6071,
      height: 17.4107,
      weight: FontWeight.w500,
      color: c.fg2,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);

    return DashboardPart(
      bare: bare,
      title: '额度',
      icon: TapIcon.gauge,
      trailing: Container(
        padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
        decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
        child: Text(
          '实时快照',
          style: TapText.sans(10.2143, height: 14.5, weight: FontWeight.w500, color: c.mutedFg),
        ),
      ),
      children: [
        if (rows.isEmpty)
          Text('暂无额度信息', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg))
        else ...[
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 9 * k,
            children: [
              for (final item in rows)
                Semantics(
                  label: [item.name, item.text, ?item.note].join('，'),
                  excludeSemantics: true,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 2 * k,
                    children: [
                      LayoutBuilder(
                        builder: (context, box) {
                          final label = Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 6 * k,
                            children: [
                              ?item.icon,
                              Flexible(
                                child: Text(
                                  item.name,
                                  maxLines: 1,
                                  softWrap: false,
                                  overflow: TextOverflow.ellipsis,
                                  style: nameStyle,
                                ),
                              ),
                            ],
                          );
                          final valueText = Text(
                            item.text,
                            maxLines: 1,
                            softWrap: false,
                            textAlign: TextAlign.right,
                            style: valueStyle,
                          );
                          final bar = SegmentedBar(
                            segments: [BarSegment(key: 'used', value: item.share, color: item.color)],
                            total: 1.0,
                            height: 8,
                            markerRatio: item.pace,
                            reserveMarkerSpace: hasPace,
                          );
                          if (box.maxWidth < 360 * k) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: 4 * k,
                              children: [
                                Row(
                                  children: [
                                    Expanded(child: label),
                                    SizedBox(width: 8 * k),
                                    valueText,
                                  ],
                                ),
                                bar,
                              ],
                            );
                          }
                          return Row(
                            spacing: 10 * k,
                            children: [
                              SizedBox(width: 132 * k, child: label),
                              Expanded(child: bar),
                              ConstrainedBox(
                                constraints: BoxConstraints(minWidth: 44 * k),
                                child: valueText,
                              ),
                            ],
                          );
                        },
                      ),
                      if (item.note != null)
                        Text(
                          item.note!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
                        ),
                    ],
                  ),
                ),
            ],
          ),
          if (hasPace) Text('竖标表示当前时间窗已流逝进度', style: TapText.sans(10.2143, height: 14.5, color: c.mutedFg)),
        ],
      ],
    );
  }
}
