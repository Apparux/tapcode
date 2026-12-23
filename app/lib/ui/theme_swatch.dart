// 主題的小預覽（web/src/ThemeStore.tsx 的 ThemePreview 與 themeStore.css 的 .theme-preview）：縮小的介面——左邊 28% 是側欄
// （三條，第三條是強調色），右邊是你的訊息、兩行字與一顆主要按鈕，用那個主題的顏色、漸層與圓角畫（logic/themes.dart 的
// previewOf，CSS 的寫法交給 ui/css_paint.dart）。比例照網頁端的百分比：側欄上下內距是它寬的 18%、左右 14%，三條各高 7%、
// 間隔 9%；右邊上下內距是它寬的 12%、左右 10%，氣泡 46%×16%，兩行字 86%、58% 寬、7% 高，按鈕 18%×16% 貼著右下。
// 清單裡的是 76×50（照字級縮放）、圓角 7；主題頁的大預覽撐滿寬度、16:7、圓角 12。跟隨系統時右下半邊是深色（[split]）。
// 外觀頁的主題選擇：主題包的那幾格用 [ThemeSwatch.fill]（撐滿那一格、3:2）；「默认」那一格另有一份只畫官方顏色的
// （pages/settings/appearance_page.dart 的 ThemePreview）。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../logic/themes.dart';
import '../theme/theme.dart';
import 'css_paint.dart';
import 'form.dart' show cssPx;

class ThemeSwatch extends StatelessWidget {
  const ThemeSwatch({super.key, required this.colors, this.split, this.large = false, this.fill = false});

  final ThemePreviewColors colors;

  /// 跟隨系統：右下半邊用這一套（深色）畫，框線用頁面的線色。
  final ThemePreviewColors? split;

  /// 主題頁上面那一張：撐滿寬度、16:7、圓角 12。
  final bool large;

  /// 外觀裡主題選擇的一格（`.theme-option .theme-preview`）：撐滿那一格的寬、3:2，圓角照清單裡的。
  final bool fill;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final painter = _SwatchPainter(
      colors: colors,
      split: split,
      k: k,
      radius: (large ? TapSizes.radiusLg : TapSizes.radiusSm * 7 / 8) * k,
      frame: split == null ? null : c.border,
      viewport: MediaQuery.sizeOf(context),
    );
    final paint = CustomPaint(painter: painter);
    return ExcludeSemantics(
      child: large
          ? AspectRatio(aspectRatio: 16 / 7, child: paint)
          : fill
          ? AspectRatio(aspectRatio: 3 / 2, child: paint)
          // `calc(76 * var(--u))` × `calc(50 * var(--u))`：照字級，不乘 cssPx。
          : SizedBox(width: 76 * 13 / 14, height: 50 * 13 / 14, child: paint),
    );
  }
}

/// 一套顏色換成畫得出來的（認不得的照官方同一種深淺的）。
class _Scene {
  _Scene(ThemePreviewColors colors, ThemePreviewColors fallback)
    : bg = CssPaint.parse(colors.bg) ?? CssPaint.parse(fallback.bg)!,
      surface = CssPaint.parse(colors.surface) ?? CssPaint.parse(fallback.surface)!,
      bubble = CssPaint.parse(colors.bubble) ?? CssPaint.parse(fallback.bubble)!,
      fg = cssColor(colors.fg) ?? cssColor(fallback.fg)!,
      accent = cssColor(colors.accent) ?? cssColor(fallback.accent)!,
      border = cssColor(colors.border) ?? cssColor(fallback.border)!,
      radiusXs = _px(colors.radiusXs) ?? TapSizes.radiusXs,
      radiusPill = _px(colors.radiusPill) ?? TapSizes.radiusPill;

  final CssPaint bg;
  final CssPaint surface;
  final CssPaint bubble;
  final Color fg;
  final Color accent;
  final Color border;
  final double radiusXs;
  final double radiusPill;

  static double? _px(String? text) => text == null ? null : double.tryParse(text.replaceAll('px', ''));
}

class _SwatchPainter extends CustomPainter {
  _SwatchPainter({
    required this.colors,
    required this.split,
    required this.k,
    required this.radius,
    required this.frame,
    required this.viewport,
  });

  final ThemePreviewColors colors;
  final ThemePreviewColors? split;
  final double k;
  final double radius;

  /// 跟隨系統時的框線（頁面的線色）；平常照主題的。
  final Color? frame;
  final Size viewport;

  void _scene(Canvas canvas, Rect box, _Scene p) {
    p.bg.paint(canvas, box, viewport);
    final inner = box.deflate(k);
    // 側欄（28%）：底色、右邊一條 1 的線（`box-shadow: inset -1px 0 0`）、三條。
    final side = inner.width * 0.28;
    final sideRect = Rect.fromLTWH(inner.left, inner.top, side, inner.height);
    p.surface.paint(canvas, sideRect, viewport);
    canvas.drawRect(Rect.fromLTWH(sideRect.right - k, sideRect.top, k, sideRect.height), Paint()..color = p.border);
    final padY = side * 0.18;
    final padX = side * 0.14;
    final sideHeight = inner.height - padY * 2;
    final bar = math.max(2 * k, sideHeight * 0.07);
    final barGap = sideHeight * 0.09;
    for (var index = 0; index < 3; index++) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(inner.left + padX, inner.top + padY + index * (bar + barGap), side - padX * 2, bar),
          Radius.circular(2 * k),
        ),
        Paint()..color = index == 2 ? p.accent : p.fg.withValues(alpha: p.fg.a * 0.22),
      );
    }
    // 右邊：你的訊息、兩行字、主要按鈕。
    final main = inner.width - side;
    final left = inner.left + side + main * 0.10;
    final top = inner.top + main * 0.12;
    final width = main * 0.80;
    final height = inner.height - main * 0.24;
    final gap = height * 0.09;
    final bubble = Rect.fromLTWH(left + width - width * 0.46, top, width * 0.46, height * 0.16);
    canvas.save();
    canvas.clipRRect(_round(bubble, p.radiusXs * 4 / 5 * k));
    p.bubble.paint(canvas, bubble, viewport);
    canvas.restore();
    final line = math.max(2 * k, height * 0.07);
    final first = bubble.bottom + gap;
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(left, first, width * 0.86, line), Radius.circular(2 * k)),
      Paint()..color = p.fg.withValues(alpha: p.fg.a * 0.70),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(left, first + line + gap, width * 0.58, line), Radius.circular(2 * k)),
      Paint()..color = p.fg.withValues(alpha: p.fg.a * 0.35),
    );
    final button = Rect.fromLTWH(
      left + width - width * 0.18,
      top + height - height * 0.16,
      width * 0.18,
      height * 0.16,
    );
    canvas.drawRRect(_round(button, p.radiusPill * k), Paint()..color = p.accent);
  }

  /// 圓角最多是短邊的一半（CSS 的圓角大到放不下時一樣收成膠囊）。
  static RRect _round(Rect rect, double radius) =>
      RRect.fromRectAndRadius(rect, Radius.circular(math.min(radius, rect.shortestSide / 2)));

  @override
  void paint(Canvas canvas, Size size) {
    final box = Offset.zero & size;
    final outer = RRect.fromRectAndRadius(box, Radius.circular(radius));
    final light = _Scene(colors, officialPreview['light']!);
    canvas.save();
    canvas.clipRRect(outer);
    _scene(canvas, box, light);
    final dark = split;
    if (dark != null) {
      canvas.clipPath(
        Path()
          ..moveTo(size.width, 0)
          ..lineTo(size.width, size.height)
          ..lineTo(0, size.height)
          ..close(),
      );
      _scene(canvas, box, _Scene(dark, officialPreview['dark']!));
    }
    canvas.restore();
    canvas.drawRRect(
      outer.deflate(k / 2),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = k
        ..color = frame ?? light.border,
    );
  }

  @override
  bool shouldRepaint(_SwatchPainter old) =>
      old.colors != colors || old.split != split || old.k != k || old.radius != radius || old.viewport != viewport;
}
