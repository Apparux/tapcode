// Bento 風格的數據視覺化共用元件（圓角卡片、折線面積 Sparkline、雙欄 KPI 卡、多色細隙分段條、2×2 圖例、微膠囊徽章、
// 迷你進度條）。所有顏色一律從目前主題的 TapTheme.colorsOf(context) 與 oklab 混色衍生，不覆蓋或更動任何主題定義。
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/widgets.dart';

import '../theme/color_mix.dart' show MixSpace;
import '../theme/theme.dart';
import 'controls.dart' show mix;
import 'form.dart' show cssPx;
import 'icon.dart';
import 'key_focus.dart';
import 'ui_scale.dart';

/// 等寬數字特徵，讓所有統計數值直向對齊不跳動。
const metricTabular = [FontFeature.tabularFigures()];

/// 統一的圖表分段色盤（從目前主題語意色以 oklab 調和衍生，在淺色、深色與自訂主題包下都保持區分度與協調感）。
({Color cacheRead, Color cacheWrite, Color input, Color output, Color track, Color warnText}) metricPalette(
  BuildContext context,
) {
  final theme = TapTheme.of(context);
  final c = theme.colors;
  final dark = theme.dark;
  Color lab(Color a, double share, Color b) => mix(a, share, b, space: MixSpace.oklab);
  return (
    cacheRead: c.brand,
    cacheWrite: lab(c.warning, dark ? 0.82 : 0.78, c.brand),
    input: c.success,
    output: lab(c.fg2, dark ? 0.62 : 0.52, c.brand),
    track: lab(c.fg, dark ? 0.11 : 0.07, const Color(0x00000000)),
    warnText: lab(c.warning, 0.75, c.fg),
  );
}

/// 依 token 類別鍵值取得對應圖表色（`cacheRead`、`cacheWrite`、`input`、`output`）。
Color metricPartColor(BuildContext context, String key) {
  final p = metricPalette(context);
  return switch (key) {
    'cacheRead' => p.cacheRead,
    'cacheWrite' => p.cacheWrite,
    'input' => p.input,
    _ => p.output,
  };
}

/// 微膠囊色調：一律依主題語意色衍生。
enum MetricTone { neutral, brand, success, warning, destructive }

/// 統一的 Bento 圓角卡片容器：`surface` 底色、`1px border` 細框、`radiusLg` 圓角。
class BentoCard extends StatelessWidget {
  const BentoCard({super.key, required this.child, this.padding, this.radius, this.clip = false});

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final double? radius;

  /// 是否裁切超出圓角的子元素（例如底部貼邊的 Sparkline）。
  final bool clip;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final r = radius ?? TapSizes.radiusLg * k;
    return Container(
      padding: padding,
      clipBehavior: clip ? Clip.antiAlias : Clip.none,
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(r),
      ),
      child: child,
    );
  }
}

/// 微膠囊徽章（用於狀態、速度、分支領先／落後、單輪指標、重設倒數等高密度標籤）。
class MetricPill extends StatelessWidget {
  const MetricPill({
    super.key,
    required this.text,
    this.tone = MetricTone.neutral,
    this.icon,
    this.dot = false,
    this.mono = false,
    this.compact = false,
  });

  final String text;
  final MetricTone tone;
  final TapIcon? icon;

  /// 在文字左側顯示 5px 狀態小圓點。
  final bool dot;
  final bool mono;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    Color lab(Color a, double share, Color b) => mix(a, share, b, space: MixSpace.oklab);
    final (bg, fg, accent) = switch (tone) {
      MetricTone.neutral => (c.muted, c.fg2, c.mutedFg),
      MetricTone.brand => (
        lab(c.brand, dark ? 0.18 : 0.11, c.surface),
        lab(c.brand, dark ? 0.85 : 0.82, c.fg),
        c.brand,
      ),
      MetricTone.success => (
        lab(c.success, dark ? 0.18 : 0.11, c.surface),
        lab(c.success, dark ? 0.82 : 0.72, c.fg),
        c.success,
      ),
      MetricTone.warning => (
        lab(c.warning, dark ? 0.20 : 0.13, c.surface),
        lab(c.warning, dark ? 0.85 : 0.72, c.fg),
        c.warning,
      ),
      MetricTone.destructive => (
        lab(c.destructive, dark ? 0.18 : 0.11, c.surface),
        lab(c.destructive, dark ? 0.85 : 0.78, c.fg),
        c.destructive,
      ),
    };
    final fontSize = compact ? 10.0 : 10.6786;
    final lineHeight = compact ? 14.0 : 15.0;
    final textStyle = (mono ? TapText.mono : TapText.sans)(
      fontSize,
      height: lineHeight,
      weight: FontWeight.w500,
      color: fg,
    ).copyWith(fontFeatures: metricTabular);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: (compact ? 6 : 7) * k, vertical: (compact ? 1.5 : 2) * k),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * k,
        children: [
          if (dot)
            Container(
              width: 5 * k,
              height: 5 * k,
              decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
            ),
          if (icon != null) TapIconView(icon!, size: (compact ? 10.5 : 11.5) * k, color: fg),
          Flexible(
            child: Text(text, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: textStyle),
          ),
        ],
      ),
    );
  }
}

/// 迷你水平進度條（用於待辦／進度列右側的 `2/4` 旁）。
class MiniProgress extends StatelessWidget {
  const MiniProgress({super.key, required this.share, this.width = 36, this.height = 4.5, this.color});

  final double share;
  final double width;
  final double height;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final p = metricPalette(context);
    final fill = share.clamp(0.0, 1.0);
    return Container(
      width: width * k,
      height: height * k,
      decoration: BoxDecoration(color: p.track, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      clipBehavior: Clip.antiAlias,
      alignment: Alignment.centerLeft,
      child: fill > 0
          ? FractionallySizedBox(
              widthFactor: math.max(fill, 0.08),
              child: Container(
                decoration: BoxDecoration(
                  color: color ?? c.success,
                  borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                ),
              ),
            )
          : null,
    );
  }
}

/// 貼底平滑折線與淡漸層面積 Sparkline。
/// 單筆數值時繪製與該值高度對應的柔和曲線與面積，多筆時繪製平滑曲線。
class Sparkline extends StatelessWidget {
  const Sparkline({super.key, required this.values, required this.color, this.maxValue, this.height = 24});

  /// 每桶的值；null 是那一桶沒有資料（線在那裡斷開，不補 0）。全部有值時照原本的畫法。
  final List<double?> values;
  final Color color;

  /// 固定上限（例如百分比固定傳 100）；為 null 時自動依數列最大值縮放。
  final double? maxValue;
  final double height;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return SizedBox(
      height: height * k,
      width: double.infinity,
      child: CustomPaint(
        painter: _SparklinePainter(
          values: values,
          color: color,
          maxValue: maxValue,
          strokeWidth: 1.5 * k,
          dark: TapTheme.of(context).dark,
        ),
      ),
    );
  }
}

class _SparklinePainter extends CustomPainter {
  _SparklinePainter({
    required this.values,
    required this.color,
    required this.maxValue,
    required this.strokeWidth,
    required this.dark,
  });

  final List<double?> values;
  final Color color;
  final double? maxValue;
  final double strokeWidth;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0 || values.isEmpty) return;
    if (values.contains(null)) return _paintGaps(canvas, size);
    final clean = [for (final v in values) v!.isFinite && v > 0 ? v : 0.0];
    if (clean.every((v) => v <= 0)) {
      _paintZeroBaseline(canvas, size);
      return;
    }
    final peak = maxValue ?? clean.fold<double>(0.0, (a, b) => math.max(a, b));
    final topPad = strokeWidth + 1.5;
    final bottomPad = 2.0;
    final usableH = math.max(2.0, size.height - topPad - bottomPad);

    double yOf(double v) {
      if (peak <= 0) return size.height - bottomPad;
      final ratio = (v / peak).clamp(0.0, 1.0);
      // 保留一點視覺呼吸高度，讓非零數值不會貼死底邊。
      final lifted = v > 0 ? math.max(ratio, 0.12) : 0.04;
      return topPad + (1 - lifted) * usableH;
    }

    final points = <Offset>[];
    if (clean.length == 1) {
      // 單點資料：繪製平緩優雅的微微弧線，呼應穩態監控曲線（如記憶體曲線）。
      final y = yOf(clean.first);
      final delta = math.min(2.0, usableH * 0.12);
      points.addAll([
        Offset(0, (y + delta * 0.6).clamp(topPad, size.height - bottomPad)),
        Offset(size.width * 0.35, (y - delta * 0.4).clamp(topPad, size.height - bottomPad)),
        Offset(size.width * 0.72, (y + delta * 0.25).clamp(topPad, size.height - bottomPad)),
        Offset(size.width, y),
      ]);
    } else {
      final step = size.width / (clean.length - 1);
      for (var i = 0; i < clean.length; i++) {
        points.add(Offset(i * step, yOf(clean[i])));
      }
    }

    final line = Path()..moveTo(points.first.dx, points.first.dy);
    if (points.length == 2) {
      line.lineTo(points.last.dx, points.last.dy);
    } else {
      for (var i = 0; i < points.length - 1; i++) {
        final p0 = points[i];
        final p1 = points[i + 1];
        final mid = Offset((p0.dx + p1.dx) / 2, (p0.dy + p1.dy) / 2);
        if (i == 0) {
          line.lineTo(mid.dx, mid.dy);
        } else {
          line.quadraticBezierTo(p0.dx, p0.dy, mid.dx, mid.dy);
        }
      }
      final prev = points[points.length - 2];
      final last = points.last;
      line.quadraticBezierTo(prev.dx, prev.dy, last.dx, last.dy);
    }

    final area = Path.from(line)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();

    final fillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          color.withValues(alpha: dark ? 0.24 : 0.16),
          color.withValues(alpha: 0.0),
        ],
      ).createShader(Offset.zero & size);
    canvas.drawPath(area, fillPaint);

    final strokePaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(line, strokePaint);
  }

  /// 有缺值時：每一段連續有值的桶各畫一段直線（不平滑、不畫面積），單獨一個點畫成小圓點。
  void _paintGaps(Canvas canvas, Size size) {
    final known = [
      for (final v in values)
        if (v != null && v.isFinite) math.max(0.0, v),
    ];
    if (known.isEmpty) return;
    if (known.every((v) => v <= 0)) {
      _paintZeroBaseline(canvas, size);
      return;
    }
    final peak = maxValue ?? known.fold<double>(0.0, math.max);
    final topPad = strokeWidth + 1.5;
    const bottomPad = 2.0;
    final usableH = math.max(2.0, size.height - topPad - bottomPad);
    double yOf(double v) => peak <= 0 ? size.height - bottomPad : topPad + (1 - (v / peak).clamp(0.0, 1.0)) * usableH;
    final step = values.length <= 1 ? 0.0 : size.width / (values.length - 1);
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final dot = Paint()..color = color;
    var run = <Offset>[];
    void flush() {
      if (run.length == 1) canvas.drawCircle(run.single, strokeWidth * 1.4, dot);
      if (run.length > 1) {
        final path = Path()..moveTo(run.first.dx, run.first.dy);
        for (final point in run.skip(1)) {
          path.lineTo(point.dx, point.dy);
        }
        canvas.drawPath(path, stroke);
      }
      run = [];
    }

    for (var i = 0; i < values.length; i++) {
      final v = values[i];
      if (v == null || !v.isFinite) {
        flush();
        continue;
      }
      run.add(Offset(i * step, yOf(math.max(0.0, v))));
    }
    flush();
  }

  /// 全零序列不再把亮色實線貼死於卡片底框，改繪距底留白的柔和虛基線。
  void _paintZeroBaseline(Canvas canvas, Size size) {
    final inset = math.min(12.0, size.width * 0.08);
    final y = size.height - math.max(6.0, size.height * 0.36);
    final paint = Paint()
      ..color = color.withValues(alpha: dark ? 0.22 : 0.20)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..strokeCap = StrokeCap.round;
    const dash = 4.0;
    const gap = 4.0;
    for (var x = inset; x < size.width - inset; x += dash + gap) {
      final end = math.min(x + dash, size.width - inset);
      canvas.drawLine(Offset(x, y), Offset(end, y), paint);
    }
  }

  @override
  bool shouldRepaint(_SparklinePainter old) {
    if (old.color != color ||
        old.maxValue != maxValue ||
        old.strokeWidth != strokeWidth ||
        old.dark != dark ||
        old.values.length != values.length) {
      return true;
    }
    for (var i = 0; i < values.length; i++) {
      if (old.values[i] != values[i]) return true;
    }
    return false;
  }
}

/// Bento KPI 指標卡（參考圖頂部 CPU / 内存卡片）：
/// 頂列小圖示＋標籤（可帶右上小字），中列大號粗體等寬數字＋基線對齊的退級單位／分母，底部貼邊柔和 Sparkline。
class KpiSparkCard extends StatelessWidget {
  const KpiSparkCard({
    super.key,
    required this.label,
    required this.value,
    this.unit,
    this.trailing,
    this.note,
    this.icon,
    this.series = const [],
    this.maxValue,
    this.accent,
    this.valueColor,
    this.sparkHeight = 24,
    this.compact = false,
    this.semanticsLabel,
    this.change,
    this.proportional = false,
  });

  final String label;
  final String value;

  /// 與前一窗的變化：寫在數值右邊，[better] 是 true 時成功色、false 時危險色、null 時說明灰；箭頭與文字都在，
  /// 顏色只是加強。
  final ({String text, bool? better})? change;

  /// 大數字用比例數字（面板的指標卡）；預設照舊用等寬數字。
  final bool proportional;

  /// 跟在主數值後方的退級單位或分母（例如 `%`、`GB / 8 GB`、`tokens`）。
  final String? unit;

  /// 右上角小字補充（例如 `4 核`、`70%`）。
  final String? trailing;

  /// 主數值下方一行小字副標（例如 `117M tokens`、`2 次回复`）。
  final String? note;
  final TapIcon? icon;

  /// 底部 Sparkline 數列；空陣列時不繪製折線區；null 是那一桶沒有資料（斷開）。
  final List<double?> series;
  final double? maxValue;

  /// Sparkline 線色；預設為主題品牌色。
  final Color? accent;

  /// 主數值字色；預設為 `c.fg`（超標警告時可傳提醒色）。
  final Color? valueColor;
  final double sparkHeight;
  final bool compact;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final padX = (compact ? (touch ? 8 : 10) : 12) * k;
    final padTop = (compact ? (touch ? 7.5 : 9) : 10) * k;
    final hasSpark = series.isNotEmpty;
    final padBottom = hasSpark ? 3 * k : (compact ? (touch ? 7.5 : 9) : 11) * k;
    final lineAccent = accent ?? c.brand;
    final numSize = compact ? (touch ? 16.5 : 18.5714) : 20.4286;
    final unitSize = compact ? (touch ? 10.6 : 11.1429) : 11.6071;

    final card = BentoCard(
      clip: true,
      radius: (compact ? TapSizes.radiusMd : TapSizes.radiusLg) * k,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(padX, padTop, padX, padBottom),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  spacing: 5 * k,
                  children: [
                    if (icon != null) TapIconView(icon!, size: 12.5 * k, color: c.mutedFg),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.1429, height: 15.5, weight: FontWeight.w500, color: c.mutedFg),
                      ),
                    ),
                    if (trailing != null)
                      Text(
                        trailing!,
                        maxLines: 1,
                        softWrap: false,
                        style: TapText.sans(
                          10.2143,
                          height: 15.0,
                          color: c.mutedFg,
                        ).copyWith(fontFeatures: metricTabular),
                      ),
                  ],
                ),
                SizedBox(height: (compact ? 3 : 4) * k),
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: value,
                        style: TapText.sans(
                          numSize,
                          height: numSize * 1.18,
                          weight: FontWeight.w700,
                          color: valueColor ?? c.fg,
                          letterSpacing: -0.02 * numSize,
                        ).copyWith(fontFeatures: proportional ? null : metricTabular),
                      ),
                      if (unit != null && unit!.isNotEmpty)
                        TextSpan(
                          text: unit!.startsWith(' ') || unit == '%' ? unit! : ' $unit',
                          style: TapText.sans(
                            unitSize,
                            height: numSize * 1.18,
                            weight: FontWeight.w500,
                            color: c.mutedFg,
                          ).copyWith(fontFeatures: metricTabular),
                        ),
                      if (change case final change?)
                        TextSpan(
                          text: '  ${change.text}',
                          style: TapText.sans(
                            unitSize,
                            height: numSize * 1.18,
                            weight: FontWeight.w600,
                            color: switch (change.better) {
                              true => c.success,
                              false => c.destructive,
                              null => c.mutedFg,
                            },
                          ),
                        ),
                    ],
                  ),
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                ),
                if (note != null && note!.isNotEmpty) ...[
                  SizedBox(height: 2 * k),
                  Text(
                    note!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(10.6786, height: 15.5, color: c.fg2).copyWith(fontFeatures: metricTabular),
                  ),
                ],
              ],
            ),
          ),
          if (hasSpark) Sparkline(values: series, color: lineAccent, maxValue: maxValue, height: sparkHeight),
        ],
      ),
    );
    if (semanticsLabel == null) return card;
    return Semantics(container: true, label: semanticsLabel, excludeSemantics: true, child: card);
  }
}

/// 多色細隙分段堆疊條裡的一個分段。
class BarSegment {
  const BarSegment({required this.key, required this.value, required this.color});

  final String key;
  final double value;
  final Color color;
}

/// 參考圖風格的多色細隙水平分段堆疊條：
/// - 若給 [total] 且大於各段總和，右側自動留軌道空隙（如上下文 18%）。
/// - 各分段間留細隙，支援點擊或懸停高亮指定區段。
class SegmentedBar extends StatelessWidget {
  const SegmentedBar({
    super.key,
    required this.segments,
    this.total,
    this.height = 7.5,
    this.gap = 1.5,
    this.activeKey,
    this.onTapSegment,
    this.semanticsLabel,
    this.markerRatio,
    this.markerColor,
    this.reserveMarkerSpace = false,
  });

  final List<BarSegment> segments;

  /// 總容量；省略時以所有正數分段總和為 100%。
  final double? total;
  final double height;
  final double gap;
  final String? activeKey;
  final ValueChanged<String>? onTapSegment;
  final String? semanticsLabel;

  /// 可選的垂直時間進度游標位置（0.0–1.0），繪製於進度軌道上並上下略微凸出。
  final double? markerRatio;
  final Color? markerColor;

  /// 即使 [markerRatio] 暫時為 null，仍固定保留游標上下凸出高度（防止 `/quota` 返回前後或重置切換時高度跳動）。
  final bool reserveMarkerSpace;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final p = metricPalette(context);
    final visible = [
      for (final s in segments)
        if (s.value > 0) s,
    ];
    final sum = visible.fold<double>(0, (acc, s) => acc + s.value);
    final denom = math.max(total ?? sum, sum);
    final barHeight = height * k;
    final segGap = gap * k;
    final marker = markerRatio?.clamp(0.0, 1.0);

    final track = Container(
      height: barHeight,
      decoration: BoxDecoration(color: p.track, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      clipBehavior: Clip.antiAlias,
      child: visible.isEmpty || denom <= 0
          ? null
          : LayoutBuilder(
              builder: (context, box) {
                final maxW = box.maxWidth;
                if (maxW <= 0) return const SizedBox.shrink();
                final filledW = (sum / denom).clamp(0.0, 1.0) * maxW;
                final totalGap = visible.length > 1 ? segGap * (visible.length - 1) : 0.0;
                final avail = math.max(0.0, filledW - totalGap);
                // 先保證極小但非零的區段至少有 minSeg 寬，差額從其餘較大的區段依比例扣，不讓小段被再次等比縮掉。
                final minSeg = math.min(2.5 * k, avail / visible.length);
                final widths = List<double>.filled(visible.length, 0);
                final fixed = <int>{};
                while (true) {
                  var freeSum = 0.0;
                  for (var i = 0; i < visible.length; i++) {
                    if (!fixed.contains(i)) freeSum += visible[i].value;
                  }
                  final freeRoom = math.max(0.0, avail - fixed.length * minSeg);
                  var added = false;
                  for (var i = 0; i < visible.length; i++) {
                    if (fixed.contains(i)) continue;
                    final w = freeSum > 0 ? freeRoom * (visible[i].value / freeSum) : 0.0;
                    if (w < minSeg) {
                      fixed.add(i);
                      added = true;
                    }
                  }
                  if (!added || fixed.length == visible.length) {
                    for (var i = 0; i < visible.length; i++) {
                      widths[i] = fixed.contains(i)
                          ? minSeg
                          : (freeSum > 0 ? freeRoom * (visible[i].value / freeSum) : 0.0);
                    }
                    break;
                  }
                }

                return Row(
                  children: [
                    for (var i = 0; i < visible.length; i++) ...[
                      if (i > 0) SizedBox(width: segGap),
                      _SegmentSlice(
                        width: widths[i],
                        color: visible[i].color,
                        dim: activeKey != null && activeKey != visible[i].key,
                        onTap: onTapSegment == null ? null : () => onTapSegment!(visible[i].key),
                      ),
                    ],
                  ],
                );
              },
            ),
    );

    Widget bar = track;
    if (marker != null || reserveMarkerSpace) {
      final tickW = 1.6 * k;
      final tickOver = 2.5 * k;
      bar = LayoutBuilder(
        builder: (context, box) {
          final maxW = box.maxWidth;
          final left = marker != null && maxW.isFinite && maxW > 0
              ? (marker * maxW - tickW / 2).clamp(0.0, math.max(0.0, maxW - tickW)).toDouble()
              : 0.0;
          return SizedBox(
            height: barHeight + tickOver * 2,
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.centerLeft,
              children: [
                Positioned(left: 0, right: 0, child: track),
                if (marker != null)
                  Positioned(
                    left: left,
                    top: 0,
                    bottom: 0,
                    child: IgnorePointer(
                      child: Container(
                        key: const ValueKey('bar-time-marker'),
                        width: tickW,
                        decoration: BoxDecoration(
                          color: markerColor ?? c.fg.withValues(alpha: 0.80),
                          borderRadius: BorderRadius.circular(tickW),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      );
    }

    if (semanticsLabel != null) {
      bar = Semantics(label: semanticsLabel, child: bar);
    }
    return bar;
  }
}

class _SegmentSlice extends StatelessWidget {
  const _SegmentSlice({required this.width, required this.color, required this.dim, this.onTap});

  final double width;
  final Color color;
  final bool dim;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final slice = AnimatedOpacity(
      duration: TapMotion.fast,
      opacity: dim ? 0.25 : 1,
      child: SizedBox(
        width: width,
        height: double.infinity,
        child: ColoredBox(color: color),
      ),
    );
    if (onTap == null) return slice;
    return GestureDetector(onTap: onTap, child: slice);
  }
}

/// 2×2 高資訊密度圖例裡的一項。
class LegendItem {
  const LegendItem({
    required this.key,
    required this.label,
    required this.value,
    required this.color,
    this.share,
    this.circle = false,
    this.hollow = false,
  });

  final String key;
  final String label;
  final String value;
  final Color color;

  /// 可選的次要百分比（例如 `42%`）。
  final String? share;

  /// 圖例指示點改為圓形（預設為圓角方形）。
  final bool circle;

  /// 圖例指示點改為空心框（如「剩余可用」）。
  final bool hollow;
}

/// 參考圖風格的 2×2 緊湊色塊圖例：兩欄對齊、圓角色塊、等寬數值，可選點擊與懸停高亮。
class LegendGrid extends StatelessWidget {
  const LegendGrid({
    super.key,
    required this.items,
    this.activeKey,
    this.litKey,
    this.onTap,
    this.onHover,
    this.compact = false,
  });

  final List<LegendItem> items;
  final String? activeKey;

  /// 懸停或選中時高亮的項目鍵值。
  final String? litKey;
  final ValueChanged<String>? onTap;
  final void Function(String key, bool on)? onHover;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final k = cssPx(context);
    final rows = <List<LegendItem>>[];
    for (var i = 0; i < items.length; i += 2) {
      rows.add(items.sublist(i, math.min(i + 2, items.length)));
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: (compact ? 4 : 5) * k,
      children: [
        for (final pair in rows)
          Row(
            spacing: 10 * k,
            children: [
              for (final item in pair)
                Expanded(
                  child: _LegendTile(
                    item: item,
                    active: activeKey == item.key,
                    dim: litKey != null && litKey != item.key,
                    compact: compact,
                    onTap: onTap == null ? null : () => onTap!(item.key),
                    onHover: onHover == null ? null : (on) => onHover!(item.key, on),
                  ),
                ),
              if (pair.length == 1) const Expanded(child: SizedBox.shrink()),
            ],
          ),
      ],
    );
  }
}

class _LegendTile extends StatelessWidget {
  const _LegendTile({
    required this.item,
    required this.active,
    required this.dim,
    required this.compact,
    this.onTap,
    this.onHover,
  });

  final LegendItem item;
  final bool active;
  final bool dim;
  final bool compact;
  final VoidCallback? onTap;
  final ValueChanged<bool>? onHover;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final fontSize = compact ? 10.2143 : 10.6786;
    final lineHeight = compact ? 14.8107 : 15.5;
    final row = AnimatedOpacity(
      duration: TapMotion.fast,
      opacity: dim ? 0.45 : 1,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: onTap != null ? 5 * k : 0, vertical: onTap != null ? 3 * k : 0),
        decoration: BoxDecoration(
          color: active ? c.muted : null,
          borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
        ),
        child: Row(
          spacing: 5 * k,
          children: [
            Container(
              width: (compact ? 6.5 : 7.5) * k,
              height: (compact ? 6.5 : 7.5) * k,
              decoration: BoxDecoration(
                color: item.hollow ? null : item.color,
                border: item.hollow ? Border.all(color: item.color, width: 1.4 * k) : null,
                shape: item.circle ? BoxShape.circle : BoxShape.rectangle,
                borderRadius: item.circle ? null : BorderRadius.circular(2 * k),
              ),
            ),
            Expanded(
              child: Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(fontSize, height: lineHeight, color: c.mutedFg),
              ),
            ),
            Text(
              item.value,
              maxLines: 1,
              softWrap: false,
              style: TapText.sans(
                fontSize,
                height: lineHeight,
                weight: FontWeight.w500,
                color: c.fg,
              ).copyWith(fontFeatures: metricTabular),
            ),
            if (item.share != null)
              Text(
                item.share!,
                maxLines: 1,
                softWrap: false,
                style: TapText.sans(
                  fontSize - 0.5,
                  height: lineHeight,
                  color: c.mutedFg,
                ).copyWith(fontFeatures: metricTabular),
              ),
          ],
        ),
      ),
    );
    if (onTap == null) return row;
    return FocusTap(
      onTap: onTap!,
      radius: TapSizes.radiusXs * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        toggled: active,
        label: '${item.label} ${item.value}${item.share != null ? ' ${item.share}' : ''}',
        onTap: onTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (event) {
            if (event.kind == PointerDeviceKind.mouse) onHover?.call(true);
          },
          onExit: (_) => onHover?.call(false),
          child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: row),
        ),
      ),
    );
  }
}

/// 大號粗體百分比與水平條並排（參考圖「上下文 18% ━━━」的核心構圖）。
class PercentBarRow extends StatelessWidget {
  const PercentBarRow({
    super.key,
    required this.percent,
    required this.bar,
    this.warn = false,
    this.size = 22,
    this.minLabelWidth,
  });

  final int percent;
  final Widget bar;
  final bool warn;
  final double size;

  /// 同卡多列時對齊各列進度條起點的最小百分比欄寬（會乘 [cssPx]）。
  final double? minLabelWidth;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final p = metricPalette(context);
    final color = warn ? p.warnText : c.fg;
    Widget label = Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$percent',
            style: TapText.sans(
              size,
              height: size * 1.1,
              weight: FontWeight.w700,
              color: color,
              letterSpacing: -0.02 * size,
            ).copyWith(fontFeatures: metricTabular),
          ),
          TextSpan(
            text: '%',
            style: TapText.sans(
              size * 0.56,
              height: size * 1.1,
              weight: FontWeight.w500,
              color: warn ? p.warnText : c.mutedFg,
            ).copyWith(fontFeatures: metricTabular),
          ),
        ],
      ),
      maxLines: 1,
      softWrap: false,
    );
    if (minLabelWidth != null) {
      label = ConstrainedBox(
        constraints: BoxConstraints(minWidth: minLabelWidth! * k),
        child: label,
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      spacing: 10 * k,
      children: [
        label,
        Expanded(child: bar),
      ],
    );
  }
}
