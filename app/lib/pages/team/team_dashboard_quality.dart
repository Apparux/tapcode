// 面板的品質區塊：验证通过率（`_VerifyTrend`）、审查发现（`_Reviews`）、偶发失败（`_Flaky`）
// 品質區塊各指標。
part of 'team_dashboard.dart';

/// 卡片標題列右側的精簡分段切換（例如「首次／按次」「花费／Token」）：外觀沿用 [ModeTabs] 的灰底軌道、選中那一格亮底
/// 加暖黑微影（深色用 `c.borderStrong`），縮成內容寬度、字小一號。
class _CardModeSwitch<T> extends StatelessWidget {
  const _CardModeSwitch({
    required this.label,
    required this.options,
    required this.value,
    required this.onSelect,
    this.keyPrefix,
  });

  final String label;
  final List<(T, String)> options;
  final T value;
  final ValueChanged<T> onSelect;
  final String? keyPrefix;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final inner = innerRadius(TapSizes.radiusMd * k, 2 * k);
    return Semantics(
      label: label,
      explicitChildNodes: true,
      child: Container(
        padding: EdgeInsets.all(2 * k),
        decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusMd * k)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 2 * k,
          children: [
            for (final (option, text) in options)
              TeamTap(
                key: keyPrefix == null ? null : ValueKey('$keyPrefix:$text'),
                label: text,
                selected: option == value,
                onTap: () => onSelect(option),
                radius: inner,
                minSize: touch ? 36 : null,
                child: Container(
                  padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 2 * k),
                  decoration: option == value
                      ? BoxDecoration(
                          color: theme.dark ? c.borderStrong : c.panelBg,
                          borderRadius: BorderRadius.circular(inner),
                          boxShadow: [
                            BoxShadow(
                              color: theme.dark ? const Color(0x33000000) : const Color(0x1a141413),
                              offset: Offset(0, 1 * k),
                              blurRadius: 2 * k,
                            ),
                          ],
                        )
                      : null,
                  child: Text(
                    text,
                    style: TapText.sans(
                      11.1429,
                      height: 16.7143,
                      weight: option == value ? FontWeight.w600 : FontWeight.w500,
                      color: option == value ? c.fg : c.mutedFg,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ---- 验证通过率 ----

enum _VerifyMode { first, all }

/// 验证通过率（1.2.1、4）：每個驗證名稱一條折線（≤ 3 條合畫並於線尾標名，> 3 條改並排小圖共用 0–100% y 軸）；
/// 上方切換「首次」「按次」（預設「首次」）；該桶無驗證時斷線不補 0；中斷不計分母並另行列出次數。
class _VerifyTrend extends StatefulWidget {
  const _VerifyTrend({required this.verify, required this.window, required this.now});

  final DashboardVerifyQuality verify;
  final DashboardWindow window;
  final int now;

  @override
  State<_VerifyTrend> createState() => _VerifyTrendState();
}

class _VerifyTrendState extends State<_VerifyTrend> {
  var _mode = _VerifyMode.first;
  var _table = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final palette = chartPalette(context);
    final verify = widget.verify;
    final tz = widget.window.tz ?? clock.now().timeZoneOffset.inMinutes;
    final bucketKind = widget.window.bucketKind;
    final names = verify.names;
    final buckets = windowSeries<VerifyBucket>(
      [for (final bucket in verify.series) (at: bucket.at, value: bucket)],
      bucketKind,
      windowFrom: widget.window.from,
      windowTo: widget.window.to,
    );
    final hasSeries = names.isNotEmpty && buckets.isNotEmpty;
    final smallMultiples = names.length > 3;

    final labels = bucketLabels([for (final point in buckets) point.at], bucketKind, tz: tz, now: widget.now);
    final lines = <TrendSeries>[
      for (final (index, name) in names.indexed)
        (
          name: name,
          color: _dashboardVerifyColor(palette, index, smallMultiples: smallMultiples),
          values: [
            for (final point in buckets)
              _mode == _VerifyMode.first ? point.value.byName[name]?.firstPassRate : point.value.byName[name]?.passRate,
          ],
        ),
    ];

    String? detailOf(int seriesIndex, int bucketIndex) {
      final name = names[seriesIndex];
      final item = buckets[bucketIndex].value.byName[name];
      if (item == null) return null;
      if (_mode == _VerifyMode.first) {
        return item.firstTotal > 0 ? '首次通过 ${item.firstPassed} / ${item.firstTotal}' : null;
      }
      return item.passed + item.failed > 0 ? '通过 ${item.passed} / 失败 ${item.failed}' : null;
    }

    final interrupted = [
      for (final item in verify.byName)
        if (item.interrupted > 0) '${item.name} ${item.interrupted} 次',
    ];

    Widget buildTable() {
      final rows = <List<String>>[];
      for (final (i, point) in buckets.indexed) {
        final date = labels[i];
        for (final name in names) {
          final item = point.value.byName[name];
          if (item == null || !item.hasAny) continue;
          final firstText = item.firstTotal > 0
              ? '${item.firstPassed}/${item.firstTotal} (${dashboardPercent(item.firstPassRate!)})'
              : '—';
          rows.add([date, name, '${item.passed}', '${item.failed}', firstText]);
        }
      }
      if (rows.isEmpty && verify.byName.isNotEmpty) {
        for (final item in verify.byName) {
          final firstText = item.firstTotal > 0
              ? '${item.firstPassed}/${item.firstTotal} (${dashboardPercent(item.firstPassRate!)})'
              : '—';
          rows.add(['合计', item.name, '${item.passed}', '${item.failed}', firstText]);
        }
      }
      if (rows.isEmpty) {
        return Text('窗内暂无验证记录', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg));
      }
      // 每桶不含中断数（照 2.1 與後端結構），總中斷次數統一列於下方說明。
      return ChartTable(
        semanticsLabel: '验证通过率明细',
        columns: [
          chartColumn('日期', left: true, flex: 2),
          chartColumn('验证', left: true, flex: 3),
          chartColumn('通过', flex: 1),
          chartColumn('失败', flex: 1),
          chartColumn('首次通过', flex: 2),
        ],
        rows: rows,
      );
    }

    final modeSwitch = _CardModeSwitch<_VerifyMode>(
      label: '验证通过率口径',
      keyPrefix: 'dashboard-verify-mode',
      options: const [(_VerifyMode.first, '首次'), (_VerifyMode.all, '按次')],
      value: _mode,
      onSelect: (next) => setState(() => _mode = next),
    );
    final phone = DashboardLayout.of(context).phone;
    final toggle = DashboardViewToggle(table: _table, onToggle: () => setState(() => _table = !_table));
    final controls = phone || _table
        ? toggle
        : Row(mainAxisSize: MainAxisSize.min, spacing: 6 * k, children: [modeSwitch, toggle]);

    return UsageSection(
      title: '验证通过率',
      icon: TapIcon.shieldCheck,
      trailing: controls,
      children: [
        if (phone && !_table) Align(alignment: Alignment.centerLeft, child: modeSwitch),
        if (_table)
          buildTable()
        else if (!hasSeries)
          Text('窗内暂无验证记录', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg))
        else if (smallMultiples)
          TrendSmallMultiples(series: lines, labels: labels, format: dashboardPercent, maxValue: 1, detail: detailOf)
        else
          TrendLineChart(
            series: lines,
            labels: labels,
            format: dashboardPercent,
            maxValue: 1,
            endLabels: true,
            semanticsLabel: _mode == _VerifyMode.first ? '验证首次通过率趋势' : '验证按次通过率趋势',
            detail: detailOf,
          ),
        if (interrupted.isNotEmpty)
          Text(
            '另有中断：${interrupted.join(' · ')}（不计入通过率）',
            style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
          ),
      ],
    );
  }
}

// ---- 返工趋势 ----

/// 返工趋势：展示 `quality.rework` 的返工率趨勢、返工鏈數與平均返工輪數，對照 ≤15% 基準。
class _ReworkTrend extends StatefulWidget {
  const _ReworkTrend({required this.rework, required this.window, required this.now, required this.coverageClassified});

  final DashboardRework rework;
  final DashboardWindow window;
  final int now;
  final int coverageClassified;

  @override
  State<_ReworkTrend> createState() => _ReworkTrendState();
}

class _ReworkTrendState extends State<_ReworkTrend> {
  var _table = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final palette = chartPalette(context);
    final rework = widget.rework;
    final tz = widget.window.tz ?? clock.now().timeZoneOffset.inMinutes;
    final bucketKind = widget.window.bucketKind;
    final buckets = windowSeries<ReworkBucket>(
      [for (final bucket in rework.series) (at: bucket.at, value: bucket)],
      bucketKind,
      windowFrom: widget.window.from,
      windowTo: widget.window.to,
    );
    final hasSeries = buckets.any((point) => point.value.rate != null);
    final labels = bucketLabels([for (final point in buckets) point.at], bucketKind, tz: tz, now: widget.now);
    final overBaseline = rework.rate != null && rework.rate! > 0.15;
    final summaryStyle = TapText.sans(
      11.1429,
      height: 16.7143,
      color: c.fg2,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);

    Widget buildTable() {
      final rows = [
        for (final (i, point) in buckets.indexed)
          if (point.value.chainsDone > 0 || point.value.reworked > 0 || point.value.rate != null)
            [
              labels[i],
              '${point.value.chainsDone}',
              '${point.value.reworked}',
              point.value.rate == null ? '—' : dashboardPercent(point.value.rate!),
            ],
      ];
      if (rows.isEmpty) {
        return Text('窗内暂无分桶返工趋势', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg));
      }
      return ChartTable(
        semanticsLabel: '返工趋势明细',
        columns: [
          chartColumn('日期', left: true, flex: 2),
          chartColumn('完成链', flex: 1),
          chartColumn('返工链', flex: 1),
          chartColumn('返工率', flex: 2),
        ],
        rows: rows,
      );
    }

    return UsageSection(
      title: '返工趋势',
      icon: TapIcon.rotateCw,
      trailing: hasSeries ? DashboardViewToggle(table: _table, onToggle: () => setState(() => _table = !_table)) : null,
      children: [
        Wrap(
          spacing: 10 * k,
          runSpacing: 4 * k,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (rework.rate != null)
              Text(
                '返工率 ${dashboardPercent(rework.rate!)}',
                style: TapText.sans(
                  12.0714,
                  height: 18.1071,
                  weight: FontWeight.w600,
                  color: overBaseline ? c.warning : c.fg,
                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            Text('基准 ≤15%', style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
            if (rework.chainsDone > 0) Text('返工 ${rework.reworked}/${rework.chainsDone} 链', style: summaryStyle),
            if (rework.reworkTasks > 0) Text('返工任务 ${rework.reworkTasks} 项', style: summaryStyle),
            if (rework.avgRounds != null) Text('平均 ${rework.avgRounds!.toStringAsFixed(1)} 轮', style: summaryStyle),
          ],
        ),
        if (_table)
          buildTable()
        else if (hasSeries)
          TrendLineChart(
            series: [
              (
                name: '返工率',
                color: overBaseline ? c.warning : palette.category(1),
                values: [for (final point in buckets) point.value.rate],
              ),
            ],
            labels: labels,
            format: dashboardPercent,
            maxValue: 1,
            height: 96,
            legend: false,
            semanticsLabel: '返工率趋势',
            detail: (_, bucketIndex) {
              final bucket = buckets[bucketIndex].value;
              return bucket.chainsDone > 0 ? '返工 ${bucket.reworked}/${bucket.chainsDone} 链' : null;
            },
          )
        else
          Text('窗内暂无分桶返工趋势', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
        Text(
          '仅统计 ${widget.coverageClassified} 项已归类的任务',
          style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
        ),
      ],
    );
  }
}

// ---- 审查发现 ----

/// 审查发现（1.2.3、3.2、4）：每個批次一條堆疊橫條（必修危險紅、應修警示琥珀、可選中性灰），依必修數由多到少排序，
/// 再依應修數；表格檢視列任務、必修、應修、可選、結論、報告路徑（可複製，不讀報告內容）；窄屏／手機降級為兩行結構化卡片。
class _Reviews extends StatefulWidget {
  const _Reviews({required this.reviews, required this.coverageClassified, this.onOpenTask});

  final DashboardReviews reviews;
  final int coverageClassified;
  final ValueChanged<String>? onOpenTask;

  @override
  State<_Reviews> createState() => _ReviewsState();
}

class _ReviewsState extends State<_Reviews> {
  var _table = false;
  var _onlyMust = false;
  String? _hoveredBatch;
  String? _copiedPath;
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  void _copyReport(String path) {
    unawaited(Clipboard.setData(ClipboardData(text: path)));
    _copiedTimer?.cancel();
    setState(() => _copiedPath = path);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedPath = null);
    });
  }

  void _toggleMustFilter() {
    setState(() {
      _onlyMust = !_onlyMust;
      if (_onlyMust && !_table && widget.reviews.items.isNotEmpty) {
        _table = true;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final reviews = widget.reviews;
    final batches = sortReviewBatches(reviews.byBatch);
    final most = batches.fold<int>(0, (top, item) => math.max(top, item.total)).toDouble();

    // 依嚴重程度使用語義色（必修危險紅、應修警示琥珀、可選中性灰），三級清晰可辨。
    final mustColor = c.destructive;
    final shouldColor = c.warning;
    final optionalColor = c.mutedFg;

    String batchSummary(ReviewBatchSummary batch) {
      final parts = [
        if (batch.must > 0) '必修 ${batch.must}',
        if (batch.should > 0) '应修 ${batch.should}',
        if (batch.optional > 0 && batch.must == 0 && batch.should == 0) '可选 ${batch.optional}',
      ];
      return parts.isEmpty ? '无发现' : parts.join(' ');
    }

    final activeBatch = _hoveredBatch == null
        ? null
        : batches.where((item) => item.batchId == _hoveredBatch).firstOrNull;

    Widget buildBars() {
      if (batches.isEmpty && reviews.items.isEmpty) {
        return Text('窗内暂无审查记录', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg));
      }
      if (batches.isEmpty) {
        return Text(
          '共 ${reviews.count} 次审查：必修 ${reviews.must} · 应修 ${reviews.should} · 可选 ${reviews.optional}',
          style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
        );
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
          for (final batch in batches)
            _FocusableRow(
              onFocused: (focused) {
                if (focused) {
                  setState(() => _hoveredBatch = batch.batchId);
                } else if (_hoveredBatch == batch.batchId) {
                  setState(() => _hoveredBatch = null);
                }
              },
              child: MouseRegion(
                onEnter: (_) => setState(() => _hoveredBatch = batch.batchId),
                onExit: (_) {
                  if (_hoveredBatch == batch.batchId) setState(() => _hoveredBatch = null);
                },
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _hoveredBatch = _hoveredBatch == batch.batchId ? null : batch.batchId),
                  child: Semantics(
                    label: '${batch.batchId}：必修 ${batch.must}，应修 ${batch.should}，可选 ${batch.optional}',
                    excludeSemantics: true,
                    child: LayoutBuilder(
                      builder: (context, box) {
                        final bar = StackedBar(
                          total: most <= 0 ? 1 : most,
                          parts: [
                            (value: batch.must.toDouble(), color: mustColor, label: '必修'),
                            (value: batch.should.toDouble(), color: shouldColor, label: '应修'),
                            (value: batch.optional.toDouble(), color: optionalColor, label: '可选'),
                          ],
                        );
                        final rightText = Text(batchSummary(batch), maxLines: 1, softWrap: false, style: valueStyle);
                        if (box.maxWidth < 340 * k) {
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 4 * k,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      batch.batchId,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: nameStyle,
                                    ),
                                  ),
                                  SizedBox(width: 8 * k),
                                  rightText,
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
                              width: 48 * k,
                              child: Text(
                                batch.batchId,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: nameStyle,
                              ),
                            ),
                            Expanded(child: bar),
                            ConstrainedBox(
                              constraints: BoxConstraints(minWidth: 88 * k),
                              child: Align(alignment: Alignment.centerRight, child: rightText),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          if (activeBatch != null)
            Text(
              '${activeBatch.batchId}：必修 ${activeBatch.must} · 应修 ${activeBatch.should} · 可选 ${activeBatch.optional}',
              style: TapText.sans(
                11.1429,
                height: 16.7143,
                color: c.fg,
                weight: FontWeight.w500,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ChartLegend(
            entries: [legendEntry(mustColor, '必修'), legendEntry(shouldColor, '应修'), legendEntry(optionalColor, '可选')],
          ),
        ],
      );
    }

    Widget buildTable() {
      if (reviews.items.isEmpty) {
        return Text('窗内暂无审查记录', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg));
      }
      final shownItems = _onlyMust
          ? [
              for (final item in reviews.items)
                if (item.must > 0) item,
            ]
          : reviews.items;
      if (shownItems.isEmpty) {
        return Row(
          spacing: 8 * k,
          children: [
            Text('暂无含必修项的审查记录', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
            TeamTap(
              label: '显示全部审查记录',
              onTap: () => setState(() => _onlyMust = false),
              radius: TapSizes.radiusXs * k,
              child: Text(
                '显示全部',
                style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.brand),
              ),
            ),
          ],
        );
      }
      final cellStyle = TapText.sans(
        10.6786,
        height: 16.0179,
        color: c.fg2,
      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
      final headStyle = cellStyle.copyWith(color: c.mutedFg);
      final layout = DashboardLayout.of(context);
      final touch = UiScale.touchOf(context);

      Widget taskCodeWidget(ReviewFindingItem item, {int maxLines = 1}) {
        final label = item.root != null && item.root!.isNotEmpty && item.root != item.code
            ? '${item.code} · 返工自 ${item.root}'
            : item.code;
        final text = Text(
          label,
          maxLines: maxLines,
          overflow: TextOverflow.ellipsis,
          style: cellStyle.copyWith(
            color: widget.onOpenTask != null && item.taskId.isNotEmpty ? c.brand : c.fg,
            fontWeight: tapWeight(FontWeight.w500),
          ),
        );
        if (widget.onOpenTask == null || item.taskId.isEmpty) return text;
        return TeamTap(
          key: ValueKey('dashboard-review-task:${item.taskId}'),
          label: '查看任务 $label',
          onTap: () => widget.onOpenTask!(item.taskId),
          radius: TapSizes.radiusXs * k,
          child: Padding(
            padding: EdgeInsets.symmetric(vertical: 1 * k),
            child: text,
          ),
        );
      }

      Widget severityBadge(String label, int count, Color color, {bool strong = false}) => Container(
        padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
        decoration: BoxDecoration(
          color: strong ? color.withValues(alpha: 0.12) : c.muted,
          borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
        ),
        child: Text(
          '$label $count',
          style: TapText.sans(
            10.2143,
            height: 14.5,
            weight: strong ? FontWeight.w600 : FontWeight.w500,
            color: strong ? color : c.fg2,
          ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
        ),
      );

      return LayoutBuilder(
        builder: (context, tableBox) {
          // 窄於 560px 視窗（DashboardLayout.phone 在 <600px 即為 true）或內寬不足 460px 時降級為兩行結構化卡片。
          final useCards = layout.phone || tableBox.maxWidth < 460 * k;
          if (useCards) {
            return Semantics(
              label: '审查发现明细',
              container: true,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  for (final item in shownItems)
                    Container(
                      padding: EdgeInsets.all(9 * k),
                      decoration: BoxDecoration(
                        border: Border.all(color: c.border, width: k),
                        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 6 * k,
                        children: [
                          Row(
                            spacing: 8 * k,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(child: taskCodeWidget(item, maxLines: 2)),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                spacing: 3 * k,
                                children: [
                                  TapIconView(
                                    item.passed ? TapIcon.circleCheck : TapIcon.circleAlert,
                                    size: 12 * k,
                                    color: item.passed ? c.success : c.destructive,
                                  ),
                                  Text(
                                    reviewVerdictText(item.verdict),
                                    style: cellStyle.copyWith(color: c.fg, fontWeight: tapWeight(FontWeight.w500)),
                                  ),
                                ],
                              ),
                            ],
                          ),
                          Wrap(
                            spacing: 6 * k,
                            runSpacing: 4 * k,
                            children: [
                              severityBadge('必修', item.must, mustColor, strong: item.must > 0),
                              severityBadge('应修', item.should, shouldColor, strong: item.should > 0),
                              severityBadge('可选', item.optional, optionalColor),
                            ],
                          ),
                          if (item.reportPath != null && item.reportPath!.isNotEmpty)
                            Row(
                              spacing: 6 * k,
                              children: [
                                Expanded(
                                  child: TeamTap(
                                    label: '复制报告路径 ${item.reportPath}',
                                    onTap: () => _copyReport(item.reportPath!),
                                    radius: TapSizes.radiusXs * k,
                                    child: Text(
                                      _copiedPath == item.reportPath ? '已复制路径' : item.reportPath!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TapText.mono(
                                        10.2143,
                                        height: 15.0,
                                        color: _copiedPath == item.reportPath ? c.success : c.fg2,
                                      ),
                                    ),
                                  ),
                                ),
                                TouchHitPad(
                                  minWidth: 36 * k,
                                  minHeight: 36 * k,
                                  enabled: touch || layout.phone,
                                  child: TeamTap(
                                    label: '复制报告路径 ${item.reportPath}',
                                    onTap: () => _copyReport(item.reportPath!),
                                    radius: TapSizes.radiusSm * k,
                                    child: Container(
                                      padding: EdgeInsets.all(6 * k),
                                      decoration: BoxDecoration(
                                        color: c.muted,
                                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                                      ),
                                      child: TapIconView(
                                        _copiedPath == item.reportPath ? TapIcon.check : TapIcon.copy,
                                        size: 13 * k,
                                        color: _copiedPath == item.reportPath ? c.success : c.fg2,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            );
          }
          return Semantics(
            label: '审查发现明细',
            container: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  padding: EdgeInsets.symmetric(vertical: 3 * k),
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(color: c.border, width: k),
                    ),
                  ),
                  child: Row(
                    spacing: 6 * k,
                    children: [
                      Expanded(flex: 2, child: Text('任务', style: headStyle)),
                      SizedBox(
                        width: 28 * k,
                        child: Text('必修', textAlign: TextAlign.right, style: headStyle),
                      ),
                      SizedBox(
                        width: 28 * k,
                        child: Text('应修', textAlign: TextAlign.right, style: headStyle),
                      ),
                      SizedBox(
                        width: 28 * k,
                        child: Text('可选', textAlign: TextAlign.right, style: headStyle),
                      ),
                      SizedBox(
                        width: 58 * k,
                        child: Text('结论', style: headStyle),
                      ),
                      Expanded(flex: 3, child: Text('报告路径', style: headStyle)),
                    ],
                  ),
                ),
                for (final (index, item) in shownItems.indexed)
                  Container(
                    padding: EdgeInsets.symmetric(vertical: 4 * k),
                    decoration: BoxDecoration(
                      border: index == 0
                          ? null
                          : Border(
                              top: BorderSide(color: c.border.withValues(alpha: 0.6), width: k),
                            ),
                    ),
                    child: Row(
                      spacing: 6 * k,
                      children: [
                        Expanded(flex: 2, child: taskCodeWidget(item)),
                        SizedBox(
                          width: 28 * k,
                          child: Text(
                            '${item.must}',
                            textAlign: TextAlign.right,
                            style: item.must > 0
                                ? cellStyle.copyWith(color: mustColor, fontWeight: tapWeight(FontWeight.w600))
                                : cellStyle,
                          ),
                        ),
                        SizedBox(
                          width: 28 * k,
                          child: Text('${item.should}', textAlign: TextAlign.right, style: cellStyle),
                        ),
                        SizedBox(
                          width: 28 * k,
                          child: Text('${item.optional}', textAlign: TextAlign.right, style: cellStyle),
                        ),
                        SizedBox(
                          width: 58 * k,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 3 * k,
                            children: [
                              TapIconView(
                                item.passed ? TapIcon.circleCheck : TapIcon.circleAlert,
                                size: 11 * k,
                                color: item.passed ? c.success : c.destructive,
                              ),
                              Flexible(
                                child: Text(
                                  reviewVerdictText(item.verdict),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: cellStyle.copyWith(color: c.fg),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Expanded(
                          flex: 3,
                          child: item.reportPath == null || item.reportPath!.isEmpty
                              ? Text('—', style: cellStyle)
                              : TeamTap(
                                  label: '复制报告路径 ${item.reportPath}',
                                  onTap: () => _copyReport(item.reportPath!),
                                  radius: TapSizes.radiusXs * k,
                                  child: Row(
                                    spacing: 4 * k,
                                    children: [
                                      Expanded(
                                        child: Text(
                                          _copiedPath == item.reportPath ? '已复制路径' : item.reportPath!,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TapText.mono(
                                            10.2143,
                                            height: 15.0,
                                            color: _copiedPath == item.reportPath ? c.success : c.fg2,
                                          ),
                                        ),
                                      ),
                                      TapIconView(
                                        _copiedPath == item.reportPath ? TapIcon.check : TapIcon.copy,
                                        size: 11 * k,
                                        color: _copiedPath == item.reportPath ? c.success : c.mutedFg,
                                      ),
                                    ],
                                  ),
                                ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          );
        },
      );
    }

    final firstPassText = reviews.firstPassRate == null ? '—' : dashboardPercent(reviews.firstPassRate!);
    final openMustChip = reviews.openMust > 0
        ? TeamTap(
            key: const ValueKey('dashboard-reviews-must-filter'),
            label: _onlyMust ? '取消仅看未清除必修筛选' : '筛选未清除必修 ${reviews.openMust} 项',
            selected: _onlyMust,
            onTap: _toggleMustFilter,
            radius: TapSizes.radiusPill,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 2 * k),
              decoration: BoxDecoration(
                color: _onlyMust ? mustColor.withValues(alpha: 0.16) : mustColor.withValues(alpha: 0.08),
                border: Border.all(
                  color: mustColor.withValues(alpha: _onlyMust ? 0.55 : 0.3),
                  width: k,
                ),
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              ),
              child: Text(
                '未清除必修 ${reviews.openMust} 项',
                maxLines: 1,
                softWrap: false,
                style: TapText.sans(
                  10.2143,
                  height: 14.5,
                  weight: FontWeight.w600,
                  color: mustColor,
                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            ),
          )
        : null;
    final toggle = DashboardViewToggle(table: _table, onToggle: () => setState(() => _table = !_table));
    final footerParts = ['一次通过 $firstPassText', if (reviews.openMust == 0) '未清除必修 0 项'];

    return UsageSection(
      title: '审查发现',
      icon: TapIcon.clipboardCheck,
      trailing: openMustChip == null
          ? toggle
          : Flexible(
              child: Wrap(
                spacing: 6 * k,
                runSpacing: 4 * k,
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [openMustChip, toggle],
              ),
            ),
      children: [
        if (_table) buildTable() else buildBars(),
        Wrap(
          spacing: 8 * k,
          runSpacing: 2 * k,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              footerParts.join(' · '),
              style: TapText.sans(
                11.1429,
                height: 16.7143,
                color: c.fg2,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
            Text(
              '仅统计 ${widget.coverageClassified} 项已归类的任务',
              style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
            ),
          ],
        ),
      ],
    );
  }
}

// ---- 偶发失败 ----

/// 偶发失败（1.2.4、3.2、4）：標題旁寫「失败 N 次中 M 次在同一快照重跑后通过」；下面是表格（测试、验证、失败、重跑通过、
/// 最近、分支），依失敗次數排序，點擊測試名稱即複製；沒有時寫「窗内未发现偶发失败」。
class _Flaky extends StatefulWidget {
  const _Flaky({required this.flaky, required this.window});

  final DashboardFlaky flaky;
  final DashboardWindow window;

  @override
  State<_Flaky> createState() => _FlakyState();
}

class _FlakyState extends State<_Flaky> {
  String? _copiedTest;
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  void _copyTestName(String testName) {
    unawaited(Clipboard.setData(ClipboardData(text: testName)));
    showToast(context, '已复制测试名');
    _copiedTimer?.cancel();
    setState(() => _copiedTest = testName);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedTest = null);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final flaky = widget.flaky;
    final window = widget.window;
    final tz = window.tz ?? clock.now().timeZoneOffset.inMinutes;
    final tests = sortFlakyTests(flaky.tests);
    final layout = DashboardLayout.of(context);
    final compact = layout.phone || layout.width < 600 * k;

    Widget buildBody() {
      if (tests.isEmpty) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 4 * k,
          children: [
            Text('窗内未发现偶发失败', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
            if (flaky.passedOnRerun > 0)
              Text(
                '其中 ${flaky.passedOnRerun} 次重跑后通过的失败未能解析出具体测试名称（如编译或格式错误）',
                style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
              ),
          ],
        );
      }
      if (compact) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (index, item) in tests.indexed) ...[
              if (index > 0)
                Container(
                  height: k,
                  color: c.border,
                  margin: EdgeInsets.symmetric(vertical: 6 * k),
                ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 2 * k,
                children: [
                  TeamTap(
                    label: '复制测试名 ${item.test}',
                    onTap: () => _copyTestName(item.test),
                    radius: TapSizes.radiusXs * k,
                    child: Row(
                      spacing: 6 * k,
                      children: [
                        Expanded(
                          child: Text(
                            item.test,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.mono(
                              11.1429,
                              height: 16.7143,
                              weight: FontWeight.w500,
                              color: _copiedTest == item.test ? c.success : c.fg,
                            ),
                          ),
                        ),
                        TapIconView(
                          _copiedTest == item.test ? TapIcon.check : TapIcon.copy,
                          size: 12 * k,
                          color: _copiedTest == item.test ? c.success : c.mutedFg,
                        ),
                      ],
                    ),
                  ),
                  Text(
                    [
                      item.verifyName,
                      '失败 ${item.failed}',
                      '重跑通过 ${item.passedOnRerun}',
                      dashboardShortDate(item.lastAt, tz: tz),
                      if (item.branch != null && item.branch!.isNotEmpty) item.branch!,
                    ].join(' · '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(
                      10.6786,
                      height: 16.0179,
                      color: c.mutedFg,
                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                ],
              ),
            ],
          ],
        );
      }
      final style = TapText.sans(
        10.6786,
        height: 16.0179,
        color: c.fg2,
      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
      final headStyle = style.copyWith(color: c.mutedFg);
      Widget cell(String text, {required int flex, bool left = false, TextStyle? textStyle}) => Expanded(
        flex: flex,
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: 4 * k),
          child: Text(
            text,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            textAlign: left ? TextAlign.left : TextAlign.right,
            style: textStyle ?? style,
          ),
        ),
      );
      return Semantics(
        label: '偶发失败列表',
        container: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Row(
                spacing: 10 * k,
                children: [
                  cell('测试', flex: 5, left: true, textStyle: headStyle),
                  cell('验证', flex: 2, left: true, textStyle: headStyle),
                  cell('失败', flex: 1, textStyle: headStyle),
                  cell('重跑通过', flex: 1, textStyle: headStyle),
                  cell('最近', flex: 1, textStyle: headStyle),
                  cell('分支', flex: 2, left: true, textStyle: headStyle),
                ],
              ),
            ),
            for (final (index, item) in tests.indexed)
              Container(
                decoration: BoxDecoration(
                  border: index == 0
                      ? null
                      : Border(
                          top: BorderSide(color: c.border.withValues(alpha: 0.6), width: k),
                        ),
                ),
                child: Row(
                  spacing: 10 * k,
                  children: [
                    Expanded(
                      flex: 5,
                      child: Padding(
                        padding: EdgeInsets.symmetric(vertical: 4 * k),
                        child: TeamTap(
                          label: '复制测试名 ${item.test}',
                          onTap: () => _copyTestName(item.test),
                          radius: TapSizes.radiusXs * k,
                          child: Row(
                            spacing: 4 * k,
                            children: [
                              Expanded(
                                child: Text(
                                  item.test,
                                  maxLines: 1,
                                  softWrap: false,
                                  overflow: TextOverflow.ellipsis,
                                  style: style.copyWith(color: _copiedTest == item.test ? c.success : c.fg),
                                ),
                              ),
                              TapIconView(
                                _copiedTest == item.test ? TapIcon.check : TapIcon.copy,
                                size: 11 * k,
                                color: _copiedTest == item.test ? c.success : c.mutedFg,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    cell(item.verifyName, flex: 2, left: true),
                    cell('${item.failed}', flex: 1),
                    cell('${item.passedOnRerun}', flex: 1),
                    cell(dashboardShortDate(item.lastAt, tz: tz), flex: 1),
                    cell(item.branch?.isNotEmpty == true ? item.branch! : '—', flex: 2, left: true),
                  ],
                ),
              ),
          ],
        ),
      );
    }

    final headlineText = Text(
      flaky.headline,
      maxLines: compact ? 2 : 1,
      overflow: TextOverflow.ellipsis,
      textAlign: compact ? TextAlign.left : TextAlign.right,
      style: TapText.sans(
        11.1429,
        height: 16.7143,
        color: c.mutedFg,
      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
    );

    return UsageSection(
      title: '偶发失败',
      icon: TapIcon.flaskConical,
      trailing: compact ? null : Flexible(flex: 4, child: headlineText),
      children: [if (compact) headlineText, buildBody()],
    );
  }
}
