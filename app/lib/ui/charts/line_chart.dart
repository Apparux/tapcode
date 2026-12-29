// 趨勢折線（畫法照 Sparkline 的 CustomPainter）：1–3 條 2px 折線，缺值的桶斷開、
// 不補 0；y 軸從 0 起、畫 1px 實線格線（border 色）與刻度文字；十字線對齊最近的桶，上方讀數列寫每條線的值（值在前、名稱在
// 後，用短線標系列）；2 條以上時有圖例；開啟 `endLabels` 且不重疊時於線尾直接標名稱（重疊時自動退回圖例與讀數列）。點、拖、方向鍵選桶，讀屏照
// slider 念。
// 超過 3 條時用 [TrendSmallMultiples]：每項一張小圖並排，同一個 y 軸範圍（不合併成「其他」）。
// 面板的每桶序列先經 logic/chart_scale.dart 的 `windowSeries` 截到時間窗內（第一桶的起點可能早於窗的起點），刻度與提示照
// `bucketLabel` 與回應的 `window.bucket` 寫。
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../theme/theme.dart';
import '../form.dart' show cssPx;
import '../key_focus.dart';
import '../menu_focus.dart' show FocusRing;
import '../swipe_yield.dart';
import 'chart_legend.dart';

/// 一條線：名稱、類別色（logic 的 chart_palette）與每桶的值（null 是那一桶沒有資料）。
typedef TrendSeries = ({String name, Color color, List<double?> values});

class TrendLineChart extends StatefulWidget {
  const TrendLineChart({
    super.key,
    required this.series,
    required this.labels,
    required this.format,
    this.maxValue,
    this.height = 120,
    this.semanticsLabel = '趋势',
    this.detail,
    this.legend = true,
    this.endLabels = false,
    this.axisWidth = 34,
    this.zeroLabel,
    this.showMeanLine = true,
    this.latestNote = '最近记录',
  });

  final List<TrendSeries> series;

  /// 每桶的名稱（刻度與讀數列用），長度與每條線的值相同。
  final List<String> labels;

  /// 值的寫法（「72%」「29 分钟」）。
  final String Function(double value) format;

  /// y 軸上限；沒給時照資料取整（logic/chart_scale.dart 的 niceCeiling 由呼叫的一方算也可以）。百分比固定傳 1。
  final double? maxValue;
  final double height;
  final String semanticsLabel;

  /// 讀數列每條線後面的補充（例如「通过 2 / 失败 1」）；沒給時不寫。
  final String? Function(int series, int bucket)? detail;

  /// 2 條以上時畫圖例（4 節）。
  final bool legend;

  /// 線尾直接標名稱（4 節；限 2–3 條線，若相鄰線尾重疊或空間不足則自動省略，改靠圖例與讀數列）。
  final bool endLabels;

  /// y 軸刻度欄寬（預設 34，時長等較長刻度可加大）。
  final double axisWidth;

  /// y 軸底部 0 刻度覆寫文字（例如時長圖寫「0」，避免分鐘級圖底部出現「0 秒」）；未設時沿用 [format](0)。
  final String? zeroLabel;

  /// 是否在畫布上繪製期間均值水平虛線（至少 2 個非空樣本時顯示）。
  final bool showMeanLine;

  /// 還沒選桶時，讀數列在最後一筆的名稱後面加的說明；資料不是照時間累積的紀錄時給 null。
  final String? latestNote;

  @override
  State<TrendLineChart> createState() => _TrendLineChartState();
}

class _TrendLineChartState extends State<TrendLineChart> {
  int? _picked;
  final _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  int get _count => widget.labels.length;

  @override
  void didUpdateWidget(TrendLineChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_picked != null && (_count == 0 || _picked! >= _count)) {
      _picked = null;
    }
  }

  /// 未互動時預設對齊最近一個有資料的桶；全空時回傳最後一桶。
  int _latestWithData() {
    for (var i = _count - 1; i >= 0; i--) {
      for (final line in widget.series) {
        if (i < line.values.length && line.values[i] != null) return i;
      }
    }
    return _count - 1;
  }

  /// 期間均值（所有非空樣本的算術平均；至少 2 筆有效樣本才畫參考線）。
  double? _periodMean() {
    if (!widget.showMeanLine) return null;
    var sum = 0.0;
    var n = 0;
    for (final line in widget.series) {
      for (final v in line.values) {
        if (v != null) {
          sum += v;
          n++;
        }
      }
    }
    return n >= 2 ? sum / n : null;
  }

  void _choose(Offset local, double width) {
    if (width <= 0 || _count == 0) return;
    final step = _count <= 1 ? width : width / (_count - 1);
    setState(() => _picked = (local.dx / step).round().clamp(0, _count - 1));
  }

  double get _top {
    final given = widget.maxValue;
    if (given != null) return given;
    var most = 0.0;
    for (final line in widget.series) {
      for (final value in line.values) {
        if (value != null && value > most) most = value;
      }
    }
    return most <= 0 ? 1 : most;
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final count = _count;
    if (count == 0) return const SizedBox.shrink();
    final last = count - 1;
    final defaultIndex = _latestWithData();
    final isDefault = _picked == null;
    final index = (_picked ?? defaultIndex).clamp(0, last);
    final mean = _periodMean();
    final readout = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    final strong = readout.copyWith(
      color: c.fg,
      fontWeight: tapWeight(FontWeight.w600),
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final axis = TapText.sans(
      9.75,
      height: 14.625,
      color: c.mutedFg,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    String describe(int bucket) {
      final parts = [
        for (final (position, line) in widget.series.indexed)
          '${line.name} ${line.values[bucket] == null ? '无数据' : widget.format(line.values[bucket]!)}'
              '${widget.detail?.call(position, bucket) == null ? '' : '（${widget.detail!(position, bucket)}）'}',
      ];
      return '${widget.labels[bucket]}：${parts.join('，')}';
    }

    final top = _top;
    // 計算線尾標籤位置（只有 2–3 條線且開啟 endLabels 時才啟用；相鄰間距不足 14*k 視為重疊，自動退回只顯示圖例）。
    final plotHeight = widget.height * k;
    final endLabelEntries = <({double y, TrendSeries line})>[];
    if (widget.endLabels && widget.series.length > 1 && widget.series.length <= 3) {
      final pad = 4 * k;
      for (final line in widget.series) {
        double? lastVal;
        for (var i = line.values.length - 1; i >= 0; i--) {
          if (line.values[i] != null) {
            lastVal = line.values[i];
            break;
          }
        }
        if (lastVal == null) continue;
        final ratio = top <= 0 ? 0.0 : (lastVal / top).clamp(0.0, 1.0);
        final yPos = pad + (1 - ratio) * (plotHeight - pad * 2);
        endLabelEntries.add((y: yPos, line: line));
      }
      endLabelEntries.sort((a, b) => a.y.compareTo(b.y));
      var overlap = false;
      for (var i = 1; i < endLabelEntries.length; i++) {
        if (endLabelEntries[i].y - endLabelEntries[i - 1].y < 14 * k) {
          overlap = true;
          break;
        }
      }
      if (overlap) endLabelEntries.clear();
    }
    return LayoutBuilder(
      builder: (context, outerBox) {
        final showEndLabels = endLabelEntries.isNotEmpty && outerBox.maxWidth >= 420 * k;
        final endLabelWidth = showEndLabels ? 86 * k : 0.0;
        final hasDataAtIndex = widget.series.any((line) => index < line.values.length && line.values[index] != null);
        final note = widget.latestNote;
        final bucketHeader = isDefault && hasDataAtIndex && note != null
            ? '${widget.labels[index]} $note'
            : widget.labels[index];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6 * k,
          children: [
            if (widget.legend && widget.series.length > 1)
              ChartLegend(entries: [for (final line in widget.series) legendEntry(line.color, line.name, line: true)]),
            Semantics(
              liveRegion: true,
              child: Wrap(
                spacing: 12 * k,
                runSpacing: 2 * k,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(bucketHeader, style: strong),
                  for (final (position, line) in widget.series.indexed)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 4 * k,
                      children: [
                        LegendMark(color: line.color, line: true),
                        Text(line.values[index] == null ? '—' : widget.format(line.values[index]!), style: strong),
                        Text([line.name, ?widget.detail?.call(position, index)].join(' · '), style: readout),
                      ],
                    ),
                  if (mean != null) Text('期间均值 ${widget.format(mean)}', style: readout),
                ],
              ),
            ),
            Semantics(
              slider: true,
              label: widget.semanticsLabel,
              value: describe(index),
              increasedValue: index < last ? describe(index + 1) : null,
              decreasedValue: index > 0 ? describe(index - 1) : null,
              onIncrease: index < last ? () => setState(() => _picked = index + 1) : null,
              onDecrease: index > 0 ? () => setState(() => _picked = index - 1) : null,
              child: Focus(
                focusNode: _focus,
                onKeyEvent: (node, event) {
                  if (event is KeyUpEvent) return KeyEventResult.ignored;
                  final key = event.logicalKey;
                  final next = key == LogicalKeyboardKey.arrowLeft
                      ? index - 1
                      : key == LogicalKeyboardKey.arrowRight
                      ? index + 1
                      : key == LogicalKeyboardKey.home
                      ? 0
                      : key == LogicalKeyboardKey.end
                      ? last
                      : null;
                  if (next == null) return KeyEventResult.ignored;
                  setState(() => _picked = next.clamp(0, last));
                  return KeyEventResult.handled;
                },
                child: ListenableBuilder(
                  listenable: Listenable.merge([_focus, KeyModality.instance.keyboard]),
                  builder: (context, child) => FocusRing(
                    on: _focus.hasPrimaryFocus && KeyModality.instance.keyboard.value,
                    offset: 4,
                    unit: k,
                    child: child!,
                  ),
                  child: SizedBox(
                    height: plotHeight,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // y 軸刻度：上限、一半、0。
                        SizedBox(
                          width: widget.axisWidth * k,
                          height: plotHeight,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                widget.format(top),
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: axis.copyWith(height: 1),
                              ),
                              Text(
                                widget.format(top / 2),
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: axis.copyWith(height: 1),
                              ),
                              Text(
                                widget.zeroLabel ?? widget.format(0),
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: axis.copyWith(height: 1),
                              ),
                            ],
                          ),
                        ),
                        SizedBox(width: 6 * k),
                        Expanded(
                          child: LayoutBuilder(
                            builder: (context, box) {
                              return SwipeYield(
                                yields: () => true,
                                child: Listener(
                                  behavior: HitTestBehavior.opaque,
                                  onPointerDown: (event) {
                                    _focus.requestFocus();
                                    _choose(event.localPosition, box.maxWidth);
                                  },
                                  onPointerMove: (event) => _choose(event.localPosition, box.maxWidth),
                                  onPointerHover: (event) => _choose(event.localPosition, box.maxWidth),
                                  child: SizedBox(
                                    height: plotHeight,
                                    child: CustomPaint(
                                      painter: _TrendPainter(
                                        series: widget.series,
                                        top: top,
                                        picked: index,
                                        mean: mean,
                                        grid: c.border,
                                        cross: c.mutedFg,
                                        surface: c.surface,
                                        unit: k,
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                        if (showEndLabels) ...[
                          SizedBox(width: 6 * k),
                          SizedBox(
                            width: endLabelWidth,
                            height: plotHeight,
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                for (final entry in endLabelEntries)
                                  Positioned(
                                    left: 0,
                                    right: 0,
                                    top: (entry.y - 7 * k).clamp(0.0, math.max(0.0, plotHeight - 14 * k)),
                                    child: Row(
                                      spacing: 4 * k,
                                      children: [
                                        LegendMark(color: entry.line.color, line: true),
                                        Expanded(
                                          child: Text(
                                            entry.line.name,
                                            maxLines: 1,
                                            softWrap: false,
                                            overflow: TextOverflow.ellipsis,
                                            style: TapText.sans(10.2143, height: 14, color: c.fg2),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
            // x 軸：第一桶、中間、最後一桶的名稱。
            Padding(
              padding: EdgeInsets.only(
                left: (widget.axisWidth + 6) * k,
                right: showEndLabels ? endLabelWidth + 6 * k : 0,
              ),
              child: Row(
                children: [
                  Text(widget.labels.first, style: axis),
                  const Spacer(),
                  if (count > 2) Text(widget.labels[last ~/ 2], style: axis),
                  if (count > 2) const Spacer(),
                  if (count > 1) Text(widget.labels[last], style: axis),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _TrendPainter extends CustomPainter {
  _TrendPainter({
    required this.series,
    required this.top,
    required this.picked,
    this.mean,
    required this.grid,
    required this.cross,
    required this.surface,
    required this.unit,
  });

  final List<TrendSeries> series;
  final double top;
  final int picked;
  final double? mean;
  final Color grid;
  final Color cross;
  final Color surface;
  final double unit;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0 || series.isEmpty) return;
    final count = series.first.values.length;
    final gridPaint = Paint()
      ..color = grid
      ..strokeWidth = unit;
    // 格線：0、一半、上限（1px 實線）。
    for (final fraction in const [0.0, 0.5, 1.0]) {
      final y = (size.height - unit) * (1 - fraction) + unit / 2;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }
    double x(int bucket) => count <= 1 ? size.width / 2 : bucket / (count - 1) * size.width;
    double y(double value) {
      final pad = 4 * unit;
      final ratio = top <= 0 ? 0.0 : (value / top).clamp(0.0, 1.0);
      return pad + (1 - ratio) * (size.height - pad * 2);
    }

    // 期間均值水平虛線參考線。
    if (mean != null) {
      final my = y(mean!);
      final dashPaint = Paint()
        ..color = cross.withValues(alpha: 0.45)
        ..strokeWidth = unit;
      final dashLen = 4 * unit;
      final gapLen = 3 * unit;
      for (var dx = 0.0; dx < size.width; dx += dashLen + gapLen) {
        canvas.drawLine(Offset(dx, my), Offset(math.min(size.width, dx + dashLen), my), dashPaint);
      }
    }

    // 十字線（對齊選中的桶）。
    canvas.drawLine(
      Offset(x(picked), 0),
      Offset(x(picked), size.height),
      Paint()
        ..color = cross.withValues(alpha: 0.5)
        ..strokeWidth = unit,
    );
    for (final line in series) {
      final stroke = Paint()
        ..color = line.color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2 * unit
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;
      Path? path;
      final lone = <int>[];
      for (var i = 0; i < line.values.length; i++) {
        final value = line.values[i];
        if (value == null) {
          path = null;
          continue;
        }
        final point = Offset(x(i), y(value));
        final prevMissing = i == 0 || line.values[i - 1] == null;
        final nextMissing = i == line.values.length - 1 || line.values[i + 1] == null;
        if (prevMissing && nextMissing) lone.add(i);
        if (path == null) {
          path = Path()..moveTo(point.dx, point.dy);
        } else {
          path.lineTo(point.dx, point.dy);
        }
        if (nextMissing) canvas.drawPath(path, stroke);
      }
      // 前後都沒有資料的單一個點畫成圓點（至少 8）；選中的桶也畫一個帶底色圈的點。
      final dot = Paint()..color = line.color;
      final ring = Paint()..color = surface;
      for (final i in lone) {
        canvas.drawCircle(Offset(x(i), y(line.values[i]!)), 4 * unit, dot);
      }
      final value = picked < line.values.length ? line.values[picked] : null;
      if (value != null) {
        final at = Offset(x(picked), y(value));
        canvas.drawCircle(at, 5 * unit, ring);
        canvas.drawCircle(at, 4 * unit, dot);
      }
    }
  }

  @override
  bool shouldRepaint(_TrendPainter old) =>
      old.top != top ||
      old.picked != picked ||
      old.mean != mean ||
      old.grid != grid ||
      old.cross != cross ||
      old.surface != surface ||
      old.unit != unit ||
      !_seriesEqual(old.series, series);

  static bool _seriesEqual(List<TrendSeries> a, List<TrendSeries> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final sa = a[i];
      final sb = b[i];
      if (sa.name != sb.name || sa.color != sb.color || sa.values.length != sb.values.length) return false;
      for (var j = 0; j < sa.values.length; j++) {
        if (sa.values[j] != sb.values[j]) return false;
      }
    }
    return true;
  }
}

/// 超過 3 條時：每項一張小圖並排（同一個 y 軸範圍），每張只有一條線、標題就是名稱。
class TrendSmallMultiples extends StatelessWidget {
  const TrendSmallMultiples({
    super.key,
    required this.series,
    required this.labels,
    required this.format,
    required this.maxValue,
    this.minWidth = 220,
    this.detail,
  });

  final List<TrendSeries> series;
  final List<String> labels;
  final String Function(double value) format;
  final double maxValue;
  final double minWidth;
  final String? Function(int series, int bucket)? detail;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return LayoutBuilder(
      builder: (context, box) {
        final columns = math.max(1, (box.maxWidth / (minWidth * k)).floor());
        final width = (box.maxWidth - (columns - 1) * 12 * k) / columns;
        return Wrap(
          spacing: 12 * k,
          runSpacing: 12 * k,
          children: [
            for (final (index, line) in series.indexed)
              SizedBox(
                width: width,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 4 * k,
                  children: [
                    Text(
                      line.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w600, color: c.fg),
                    ),
                    TrendLineChart(
                      series: [line],
                      labels: labels,
                      format: format,
                      maxValue: maxValue,
                      height: 80,
                      semanticsLabel: line.name,
                      detail: detail == null ? null : (_, bucket) => detail!(index, bucket),
                      legend: false,
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}
