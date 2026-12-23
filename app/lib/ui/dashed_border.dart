// 虛線框（CSS 的 `border-style: dashed`）：Chromium 畫 1px 的虛線是 3 實 3 空，沿著圓角走。外觀頁「主题商店」那一格、
// 設定 → Agent 的「添加 CLI」「检测本机的 Agent」那兩列的圖示框用它。
import 'package:flutter/widgets.dart';

class DashedBorder extends CustomPainter {
  DashedBorder(this.color, this.k, this.radius);

  final Color color;

  /// 線寬（電腦上是 cssPx，一條 CSS 像素）；實、空各 3 條線寬。
  final double k;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = k;
    final path = Path()
      ..addRRect(RRect.fromRectAndRadius((Offset.zero & size).deflate(k / 2), Radius.circular(radius)));
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        canvas.drawPath(metric.extractPath(distance, distance + 3 * k), paint);
        distance += 6 * k;
      }
    }
  }

  @override
  bool shouldRepaint(DashedBorder old) => old.color != color || old.k != k || old.radius != radius;
}
