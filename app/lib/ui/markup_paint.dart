// 圖片標注的畫法：一筆標注畫在畫布的座標上。對應 web/src/markup.ts 的 drawMark（canvas 2D：線頭、轉角都是圓的）。
// 跟網頁端不同：文字用打包的內文字（Inter 加思源黑體，600），網頁端是系統字；網頁端 textBaseline = 'top' 對齊字身
// 方框的上緣，這裡照基線放在 at.y 往下 0.8 倍字級（多數中文字型的字身上緣到基線約是這麼多）。
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

import '../logic/markup.dart';
import '../theme/theme.dart';

/// 畫一筆標注。
void paintMark(Canvas canvas, Mark mark) {
  final color = Color(argbOf(mark.color));
  switch (mark) {
    case TextMark(:final size, :final at, :final text):
      _paintText(canvas, text, at, size, color, Color(outlineFor(mark.color)));
    case PenMark(:final width, :final points):
      final first = points.first;
      if (points.length == 1) {
        // 點一下：畫一個圓點。
        canvas.drawCircle(first, width / 2, Paint()..color = color);
        return;
      }
      // 經過相鄰兩點中點的二次曲線，手指畫的線比較平順。
      final path = Path()..moveTo(first.dx, first.dy);
      final rest = points.sublist(1);
      for (var index = 0; index < rest.length - 1; index++) {
        final point = rest[index];
        final next = rest[index + 1];
        path.quadraticBezierTo(point.dx, point.dy, (point.dx + next.dx) / 2, (point.dy + next.dy) / 2);
      }
      path.lineTo(rest.last.dx, rest.last.dy);
      canvas.drawPath(path, _stroke(color, width));
    case ShapeMark(tool: MarkTool.rect, :final width, :final from, :final to):
      final rect = Rect.fromPoints(from, to);
      final radius = math.min(width * 1.5, math.min(rect.width / 2, rect.height / 2));
      canvas.drawRRect(RRect.fromRectAndRadius(rect, Radius.circular(radius)), _stroke(color, width));
    case ShapeMark(tool: MarkTool.ellipse, :final width, :final from, :final to):
      final center = Offset((from.dx + to.dx) / 2, (from.dy + to.dy) / 2);
      final rx = math.max((to.dx - from.dx).abs() / 2, 0.5);
      final ry = math.max((to.dy - from.dy).abs() / 2, 0.5);
      canvas.drawOval(Rect.fromCenter(center: center, width: rx * 2, height: ry * 2), _stroke(color, width));
    case ShapeMark(:final width, :final from, :final to):
      final head = arrowHead(from, to, width);
      if (head == null) return;
      // 線畫到箭頭底邊的中點，尖端才是銳利的。
      final base = Offset((head.$2.dx + head.$3.dx) / 2, (head.$2.dy + head.$3.dy) / 2);
      canvas.drawLine(from, base, _stroke(color, width));
      final triangle = Path()
        ..moveTo(head.$1.dx, head.$1.dy)
        ..lineTo(head.$2.dx, head.$2.dy)
        ..lineTo(head.$3.dx, head.$3.dy)
        ..close();
      canvas.drawPath(triangle, Paint()..color = color);
      canvas.drawPath(triangle, _stroke(color, math.max(1, width / 3)));
  }
}

Paint _stroke(Color color, double width) => Paint()
  ..color = color
  ..style = PaintingStyle.stroke
  ..strokeWidth = width
  ..strokeCap = StrokeCap.round
  ..strokeJoin = StrokeJoin.round;

/// 文字：一行一行（行距 1.25 倍字級），先描邊（字級的 1/5，至少 2）再填色。
void _paintText(Canvas canvas, String text, Offset at, double size, Color color, Color outline) {
  final lines = text.split('\n');
  final height = size * 1.25;
  for (var index = 0; index < lines.length; index++) {
    final top = at.dy + index * height;
    for (final fill in [false, true]) {
      final painter = TextPainter(
        text: TextSpan(
          text: lines[index],
          style: TapText.sans(size, weight: FontWeight.w600).copyWith(
            foreground: fill
                ? (Paint()..color = color)
                : (Paint()
                    ..color = outline
                    ..style = PaintingStyle.stroke
                    ..strokeWidth = math.max(2, size / 5)
                    ..strokeJoin = StrokeJoin.round
                    ..strokeCap = StrokeCap.round),
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final baseline = painter.computeDistanceToActualBaseline(TextBaseline.alphabetic);
      painter.paint(canvas, Offset(at.dx, top + size * 0.8 - baseline));
      painter.dispose();
    }
  }
}

/// 原圖加上所有標注，畫成畫布大小的一張圖（存檔用）。
Future<ui.Image> renderMarked(ui.Image image, List<Mark> marks, int width, int height) {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawImageRect(
    image,
    Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..filterQuality = FilterQuality.high,
  );
  for (final mark in marks) {
    paintMark(canvas, mark);
  }
  final picture = recorder.endRecording();
  return picture.toImage(width, height).whenComplete(picture.dispose);
}
