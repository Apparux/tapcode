// 共用的上下文實心圓與額度圈（會話頁狀態列 status_row.dart 與團隊頁成員名稱旁狀態共用，不複製繪製程式碼）。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../logic/limits.dart';
import '../theme/theme.dart';
import 'controls.dart' show mix;
import 'form.dart' show cssPx;

const _transparent = Color(0x00000000);

/// 額度用到這麼多，那一段換成提醒的顏色（QuotaRing.tsx 的 QUOTA_HIGH，跟額度小框一樣）。
const quotaHigh = 80;

/// 模型自己的每週額度是整個方案每週額度的幾成（Fable 是一半）：在外圈逆時針畫時照這個比例換算（MODEL_WEEK_SHARE）。
const modelWeekShare = 0.5;

/// JS 的 Math.round：剛好一半時往正無限大進位。
int _round(num value) {
  final down = value.floor();
  return value - down >= 0.5 ? down + 1 : down;
}

/// 上下文實心圓（會話狀態列 `.option-context` 與團隊成員名稱旁共用）：淡淡的圓底（字色的兩成）上，從 12 點鐘方向
/// 順時針塗用了多少的扇形（品牌色，八成以上提醒色）。
class ContextPie extends StatelessWidget {
  const ContextPie({super.key, required this.percent, required this.color, this.size = 14, this.high});

  final int percent;

  /// 底圈所依的基準字色（繪製時取兩成透明度）。
  final Color color;

  /// 元件邊長（CSS 像素，會乘 `cssPx(context)`）。
  final double size;

  /// 是否換提醒色（省略時照 `percent >= 80`）。
  final bool? high;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final warn = high ?? percent >= quotaHigh;
    return CustomPaint(
      size: Size.square(size * cssPx(context)),
      painter: ContextPiePainter(
        percent: percent,
        track: mix(color, 0.2, _transparent),
        value: warn ? c.warning : c.brand,
      ),
    );
  }
}

/// 上下文的實心圓畫筆：16 格座標裡半徑 7 的圓底，從 12 點鐘方向順時針塗扇形。
class ContextPiePainter extends CustomPainter {
  ContextPiePainter({required this.percent, required this.track, required this.value});

  final int percent;
  final Color track;
  final Color value;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 16;
    final center = Offset(8 * scale, 8 * scale);
    final radius = 7 * scale;
    canvas.drawCircle(center, radius, Paint()..color = track);
    final share = math.min(100, percent);
    if (share <= 0) return;
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      -math.pi / 2,
      share / 100 * 2 * math.pi,
      true,
      Paint()..color = value,
    );
  }

  @override
  bool shouldRepaint(ContextPiePainter old) => old.percent != percent || old.track != track || old.value != value;
}

/// 額度圈（QuotaRing.tsx、quotaRing.css）：外圈是本週（只有模型自己的每週額度時也畫外圈給它），內圈是 5 小時；用了
/// 多少就從 12 點鐘方向順時針畫多長，一點都沒用時也留一個點。底圈是字色的兩成二，弧線是字色，用到八成以上的那一段
/// 換成提醒色；模型自己的每週額度用品牌色在外圈從 12 點鐘方向逆時針畫（照 [modelWeekShare] 換算成本週的量）。
class QuotaRing extends StatelessWidget {
  const QuotaRing({super.key, required this.parts, required this.color, this.size = 16});

  final RingParts parts;
  final Color color;

  /// 元件邊長（CSS 像素，會乘 `cssPx(context)`）。
  final double size;

  /// 有沒有東西可畫（QuotaRing 沒有圈時不佔位置）。
  static bool drawn(RingParts parts) => parts.week != null || parts.model != null || parts.short != null;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return CustomPaint(
      size: Size.square(size * cssPx(context)),
      painter: QuotaRingPainter(parts: parts, color: color, brand: c.brand, high: mix(c.warning, 0.8, c.fg)),
    );
  }
}

/// 額度圈畫筆。
class QuotaRingPainter extends CustomPainter {
  QuotaRingPainter({required this.parts, required this.color, required this.brand, required this.high});

  final RingParts parts;
  final Color color;
  final Color brand;
  final Color high;

  @override
  void paint(Canvas canvas, Size size) {
    // 外圈是本週，內圈是 5 小時。
    final rings = [
      if (parts.week != null || parts.model != null) (week: true, limit: parts.week),
      if (parts.short != null) (week: false, limit: parts.short),
    ];
    if (rings.isEmpty) return;
    // 一圈、兩圈的半徑與線寬（18 格的座標）：兩圈時線細一點，圈與圈之間留一點空。
    final radii = rings.length == 1 ? const [6.75] : const [7.5, 3.75];
    final stroke = rings.length == 1 ? 2.5 : 2.25;
    canvas.save();
    canvas.scale(size.width / 18);
    const center = Offset(9, 9);
    for (final (index, ring) in rings.indexed) {
      final radius = radii[index];
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..color = mix(color, 0.22, _transparent),
      );
      final limit = ring.limit;
      if (limit != null) _arc(canvas, limit, radius, stroke);
      final model = parts.model;
      if (ring.week && model != null) _arc(canvas, model, radius, stroke, share: modelWeekShare, reverse: true);
    }
    canvas.restore();
  }

  /// 一段弧線：從 12 點鐘方向畫，用了幾成畫幾成（`share` 換算成外圈的量）；`reverse` 往逆時針。線頭是圓的。
  void _arc(Canvas canvas, Limit limit, double radius, double stroke, {double share = 1, bool reverse = false}) {
    final used = math.min(100, _round(limit.usedPercent));
    final sweep = math.max(1, used * share) / 100 * 2 * math.pi;
    canvas.drawArc(
      Rect.fromCircle(center: const Offset(9, 9), radius: radius),
      -math.pi / 2,
      reverse ? -sweep : sweep,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..color = used >= quotaHigh
            ? high
            : reverse
            ? brand
            : color,
    );
  }

  @override
  bool shouldRepaint(QuotaRingPainter old) =>
      old.parts != parts || old.color != color || old.brand != brand || old.high != high;
}
