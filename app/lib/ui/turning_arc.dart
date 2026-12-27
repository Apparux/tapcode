// 「正在进行」的圓弧：一圈淡灰的底，上面一段深色的弧勻速轉。比轉圈的圖示輕，跟小字排在同一行時不會搶走文字。系統開了
// 「減少動態效果」時停在原處，弧的形狀仍看得出是進行中。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../theme/theme.dart';

class TurningArc extends StatefulWidget {
  const TurningArc({super.key, this.size = 13, this.color});

  final double size;

  /// 弧的顏色；沒給時是次要文字的顏色。
  final Color? color;

  @override
  State<TurningArc> createState() => _TurningArcState();
}

class _TurningArcState extends State<TurningArc> with SingleTickerProviderStateMixin {
  late final _turn = AnimationController(vsync: this, duration: const Duration(milliseconds: 1150));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _turn.stop();
    } else if (!_turn.isAnimating) {
      _turn.repeat();
    }
  }

  @override
  void dispose() {
    _turn.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return RepaintBoundary(
      child: RotationTransition(
        turns: _turn,
        child: CustomPaint(
          size: Size.square(widget.size),
          painter: _ArcPainter(arc: widget.color ?? c.fg2, ring: c.borderStrong),
        ),
      ),
    );
  }
}

class _ArcPainter extends CustomPainter {
  const _ArcPainter({required this.arc, required this.ring});

  final Color arc;
  final Color ring;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = size.width * 1.5 / 13;
    final rect = Offset(stroke, stroke) & Size(size.width - stroke * 2, size.height - stroke * 2);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round;
    canvas.drawOval(rect, paint..color = ring);
    canvas.drawArc(rect, -math.pi / 2, math.pi * 0.58, false, paint..color = arc);
  }

  @override
  bool shouldRepaint(_ArcPainter old) => old.arc != arc || old.ring != ring;
}
