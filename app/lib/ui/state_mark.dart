// 會話的狀態記號：在忙（缺口慢慢轉的細圈）、等你（琥珀點）、有新回复（品牌色點），其餘什麼都不畫。
// 用外框時（ui/notch_frame.dart）會話欄的每一列、標籤與窄欄都把它放在固定的一欄，不疊在圖示上，掃一眼那一欄就知道哪個要你看。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../api/models.dart';
import '../logic/format.dart' show isSessionBusy;
import '../logic/seen.dart' show needsYou;
import '../theme/theme.dart';

enum MarkKind { none, busy, waiting, unread, blocked }

/// 一個會話這一刻的記號：等你最優先，再來是在忙，最後是有新回复。
MarkKind markOf(Session session, int now, {required bool unread}) {
  if (needsYou(session)) return MarkKind.waiting;
  if (isSessionBusy(session, now)) return MarkKind.busy;
  return unread ? MarkKind.unread : MarkKind.none;
}

/// 記號畫在 [size] 見方的正中間；[MarkKind.none] 時照樣佔著那一格，狀態變了旁邊的字不動。
class StateMark extends StatelessWidget {
  const StateMark(this.kind, {super.key, this.size = 10});

  final MarkKind kind;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    Widget dot(Color color) => DecoratedBox(
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      child: SizedBox.square(dimension: size * 0.7),
    );
    return SizedBox.square(
      dimension: size,
      child: Center(
        child: switch (kind) {
          MarkKind.none => null,
          MarkKind.busy => BusyRing(size: size),
          MarkKind.waiting => dot(c.warning),
          MarkKind.unread => dot(c.brandFill),
          MarkKind.blocked => dot(c.destructive),
        },
      ),
    );
  }
}

/// 畫面上所有的細圈共用一個每 100ms 走一格的計時器：同時轉、一秒只重畫 10 次，十幾個會話在忙時也不佔滿畫面更新。
class _Beat extends ChangeNotifier {
  static final instance = _Beat();
  static const steps = 14;

  Timer? _timer;
  var step = 0;

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    _timer ??= Timer.periodic(const Duration(milliseconds: 100), (_) {
      step = (step + 1) % steps;
      notifyListeners();
    });
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (hasListeners) return;
    _timer?.cancel();
    _timer = null;
  }
}

/// 在忙的細圈：淡淡的一整圈，上面四分之一圈深色慢慢轉。系統設了減少動態效果時停在右上角。
class BusyRing extends StatefulWidget {
  const BusyRing({super.key, this.size = 10});

  final double size;

  @override
  State<BusyRing> createState() => _BusyRingState();
}

class _BusyRingState extends State<BusyRing> {
  var _listening = false;
  var _step = 0;

  void _tick() => setState(() => _step = _Beat.instance.step);

  void _listen(bool on) {
    if (on == _listening) return;
    _listening = on;
    on ? _Beat.instance.addListener(_tick) : _Beat.instance.removeListener(_tick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 沒在畫面上的分頁（TickerMode 停用）與減少動態效果時不轉。
    _listen(TickerMode.valuesOf(context).enabled && !MediaQuery.disableAnimationsOf(context));
  }

  @override
  void dispose() {
    _listen(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return RepaintBoundary(
      child: CustomPaint(
        size: Size.square(widget.size),
        painter: _RingPainter(turn: _step / _Beat.steps, track: c.fg.withValues(alpha: 0.16), arc: c.fg2),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  const _RingPainter({required this.turn, required this.track, required this.arc});

  final double turn;
  final Color track;
  final Color arc;

  @override
  void paint(Canvas canvas, Size size) {
    final width = size.shortestSide * 0.16;
    final rect = (Offset.zero & size).deflate(width / 2);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..color = track;
    canvas.drawOval(rect, paint);
    paint
      ..color = arc
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, (turn - 0.25) * 2 * math.pi, math.pi * 0.62, false, paint);
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.turn != turn || old.track != track || old.arc != arc;
}
