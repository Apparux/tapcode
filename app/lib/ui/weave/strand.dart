// 布外面的紗：線頭、流蘇、梭子拖著的線、從側欄一路走到輸入卡的那條線。
// 底色先畫一條，再沿著它斜斜地畫一股一股的亮面：兩股紗捻在一起時，光就是這樣斜著跨過去的。
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

/// 沿著 [path] 畫一條紗。[width] 是粗細；[shadow] 為真時底下有影子；[dark] 只影響影子與暗部的深淺。
void paintStrand(
  Canvas canvas,
  Path path,
  Color color,
  double width, {
  bool shadow = true,
  double opacity = 1,
  bool dark = false,
}) {
  if (opacity <= 0) return;
  final line = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round
    ..strokeWidth = width;
  if (shadow) {
    final tint = dark ? Color.fromRGBO(0, 0, 0, 0.45 * opacity) : Color.fromRGBO(60, 40, 20, 0.16 * opacity);
    canvas
      ..save()
      ..translate(0, width * 0.75)
      ..drawPath(path, line..color = tint)
      ..restore();
  }
  final body = Color.lerp(const Color(0xFF000000), color, dark ? 0.66 : 0.74)!;
  canvas.drawPath(path, line..color = body.withValues(alpha: opacity));
  final points = strandTwist(path, width);
  if (points.isEmpty) return;
  canvas.drawRawPoints(
    ui.PointMode.lines,
    points,
    Paint()
      ..strokeCap = StrokeCap.round
      ..strokeWidth = width * 0.5
      ..color = Color.lerp(color, const Color(0xFFFFFFFF), dark ? 0.22 : 0.3)!.withValues(alpha: opacity),
  );
}

/// 捻紋：每隔 1.5 倍粗細一股，斜著跨過去。一次算成一整串線段，畫的時候只送一次。
Float32List strandTwist(Path path, double width) {
  final step = width * 1.5, along = width * 0.42, across = width * 0.3, points = <double>[];
  for (final metric in path.computeMetrics()) {
    for (var at = step / 2; at < metric.length; at += step) {
      final tangent = metric.getTangentForOffset(at);
      if (tangent == null) continue;
      final p = tangent.position, t = tangent.vector;
      points
        ..add(p.dx - t.dx * along - t.dy * across)
        ..add(p.dy - t.dy * along + t.dx * across)
        ..add(p.dx + t.dx * along + t.dy * across)
        ..add(p.dy + t.dy * along - t.dx * across);
    }
  }
  return Float32List.fromList(points);
}
