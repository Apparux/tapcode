// 布上方的織機：經線從上面垂下來接到織口，進行中的成員各有一支梭子，帶著自己的線來回織。
//
// - 梭子與開口由同一個相位帶動（[LoomPick]）：梭子飛過時開口張開；到了另一邊停一下，奇偶兩組在這時交換，剛鋪好的那條緯線
//   沉進織口，再往回飛。兩者各自擺動的話，梭子會穿過闔著的經線。
// - 每位成員的快慢不同，由成員 id 推算：同一位成員每次打開都一樣，不會整排同時掉頭。
// - 只有這一層一直在動，所以自己一層 [RepaintBoundary]；沒有人在工作、也沒有還沒走完的過場時不跑 Ticker。
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../logic/team_weave.dart';
import 'strand.dart';
import 'yarn_cloth.dart' show yarnColor;

/// 織機的尺寸：經線的橫向位置跟下方的布是同一個算法（一條紗 = `metrics.thread * zoom`）。
class LoomGeometry {
  LoomGeometry(this.layout, {required this.zoom, required this.height})
    : thread = layout.metrics.thread * zoom,
      narrow = layout.metrics.width < 240;

  final WeaveLayout layout;
  final double zoom;
  final double height;

  /// 一條紗在畫面上多寬。
  final double thread;

  /// 手機的窄布：綜絖只畫一條，梭子小一號。
  final bool narrow;

  int get warps => layout.metrics.warps;
  double get width => warps * thread;

  /// 第 [warp] 條經線的中心。
  double warpX(int warp) => (warp + 0.5) * thread;

  /// 第 [column] 束的左、右邊界。
  (double, double) span(int column) {
    final (from, to) = layout.warpRange(column);
    return (from * thread, to * thread);
  }

  /// 綜絖平時離織口多遠，打緯時往下壓多少。
  late final double heddle = math.min(narrow ? 48.0 : 66.0, height * 0.36);
  late final double stroke = math.max(0, heddle - (narrow ? 12 : 16));
}

/// 梭子的一趟：[phase] 每加 1 是一個單程，整數處正好從一邊出發。
class LoomPick {
  const LoomPick._(this.forward, this.at, this.shed, this.sink);

  factory LoomPick(double phase) {
    final trip = phase.floor(), u = phase - trip;
    final s = math.min(1.0, u / _flight), eased = s * s * (3 - 2 * s);
    // 交換發生在停住的正中間；離交換越遠張得越開，到頂之後維持
    final v = u - _cross + (u < _cross ? 1 : 0), near = math.min(1.0, math.min(v, 1 - v) / 0.24);
    final swaps = u < _cross ? trip : trip + 1;
    return LoomPick._(
      trip.isEven,
      trip.isEven ? eased : 1 - eased,
      math.sin(near * math.pi / 2) * (swaps.isEven ? 1 : -1),
      math.max(0.0, (u - _flight) / (1 - _flight)),
    );
  }

  /// 一趟裡飛行佔多少，其餘停在邊上；奇偶兩組在 [_cross] 交換。
  static const _flight = 0.74;
  static const _cross = (1 + _flight) / 2;

  /// 這一趟是由左往右。
  final bool forward;

  /// 梭子的位置：0 在左、1 在右。
  final double at;

  /// 開口：正值是偶數那組在上面，負值是奇數那組，0 是闔著。
  final double shed;

  /// 停在邊上時，剛鋪好的緯線沉進織口的進度。
  final double sink;
}

/// 打緯：綜絖壓下去的程度（0–1）。下去快、打到織口停一瞬、回來慢，手感才像有重量。
double loomBeat(double t) {
  if (t <= 0 || t >= 1) return 0;
  if (t < _beatDown) return math.pow(t / _beatDown, _beatPower).toDouble();
  if (t < _beatHold) return 1;
  final back = (t - _beatHold) / (1 - _beatHold);
  return 1 - back * back * (3 - 2 * back);
}

const _beatDown = 0.26;
const _beatHold = 0.34;
const _beatPower = 2.2;

class WeaveLoom extends StatefulWidget {
  const WeaveLoom({
    required this.layout,
    required this.dyes,
    required this.height,
    this.zoom = 1,
    this.active = const {},
    this.focus,
    this.beat,
    this.ink,
    super.key,
  });

  final WeaveLayout layout;
  final WeaveDyes dyes;

  /// 經線多長：最上面淡出，最下面接到布。
  final double height;
  final double zoom;

  /// 進行中的成員 id。
  final Set<String> active;

  /// 要突顯的成員 id；null 是全部照常，有值時其餘淡化。
  final String? focus;

  /// 每通知一次就打緯一次（合入時）。
  final Listenable? beat;

  /// 綜絖與梭身的顏色；沒給時照深淺色取墨色或象牙色。
  final Color? ink;

  /// 打緯一次多久，以及從開始到打在織口上多久：布要在打到的那一刻長出來時用。
  static const beatDuration = Duration(milliseconds: 540);
  static final beatImpact = beatDuration * _beatDown;

  @override
  State<WeaveLoom> createState() => _WeaveLoomState();
}

class _WeaveLoomState extends State<WeaveLoom> with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_tick);
  final _motion = _LoomMotion();
  Duration? _last;
  bool? _calm;

  @override
  void initState() {
    super.initState();
    widget.beat?.addListener(_beat);
    _motion.aim(widget.layout.columns, widget.active, widget.focus, jump: true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final calm = MediaQuery.disableAnimationsOf(context);
    if (calm == _calm) return;
    _calm = calm;
    if (calm) _motion.rest();
    _run();
  }

  @override
  void didUpdateWidget(WeaveLoom old) {
    super.didUpdateWidget(old);
    if (old.beat != widget.beat) {
      old.beat?.removeListener(_beat);
      widget.beat?.addListener(_beat);
    }
    _motion.aim(widget.layout.columns, widget.active, widget.focus, jump: _calm ?? false);
    _run();
  }

  @override
  void dispose() {
    widget.beat?.removeListener(_beat);
    _ticker.dispose();
    _motion.dispose();
    super.dispose();
  }

  void _beat() {
    // 沒有人看得到的時候不補打：回到這一頁才看到一下莫名其妙的打緯
    if (!mounted || (_calm ?? false) || _ticker.muted) return;
    _motion.strike();
    _run();
  }

  void _run() {
    final go = !(_calm ?? false) && _motion.moving;
    if (go == _ticker.isActive) return;
    if (go) {
      _last = null;
      _ticker.start();
    } else {
      _ticker.stop();
    }
  }

  void _tick(Duration now) {
    final last = _last;
    _last = now;
    // 停過一陣子（切到別頁、裝置休眠）回來時接著織，不追趕
    _motion.advance(last == null ? 0 : math.min(0.05, (now - last).inMicroseconds / 1e6));
    _run();
  }

  @override
  Widget build(BuildContext context) {
    final geometry = LoomGeometry(widget.layout, zoom: widget.zoom, height: widget.height);
    return ExcludeSemantics(
      child: IgnorePointer(
        child: RepaintBoundary(
          child: SizedBox(
            width: geometry.width,
            height: widget.height,
            child: CustomPaint(
              painter: _LoomPainter(
                geometry: geometry,
                dyes: widget.dyes,
                ink: widget.ink ?? (widget.dyes.dark ? const Color(0xFFF1ECDF) : const Color(0xFF1B1A1E)),
                motion: _motion,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一位成員在織機上的狀態。
class _Weaver {
  _Weaver(this.id) {
    var seed = 7;
    for (final unit in id.codeUnits) {
      seed = (seed * 31 + unit) % 9973;
    }
    // 乘上無理數取小數：id 相近的成員也會散開，不會幾支梭子擠在同一邊一起掉頭
    phase = seed * 0.6180339887 % 1 * 2;
    speed = 1 / (2.5 + seed * 0.7548776662 % 1 * 1.1);
  }

  final String id;

  /// 一秒幾趟：一個單程約 2.5–3.6 秒。
  late final double speed;
  late double phase;

  /// 在織的程度：開始工作時經線染上顏色、梭子浮現，停下來時褪回本色。
  double work = 0, workTo = 0;

  /// 突顯別人時淡化到多少。
  double light = 1, lightTo = 1;

  bool get settled => work == workTo && light == lightTo;
}

class _LoomMotion extends ChangeNotifier {
  final Map<String, _Weaver> _weavers = {};
  double _beat = 0;

  double get press => loomBeat(_beat);
  _Weaver of(String id) => _weavers[id] ??= _Weaver(id);

  /// 還有東西在動：有人在織、有過場沒走完，或正在打緯。
  bool get moving => _beat > 0 || _weavers.values.any((w) => w.workTo > 0 || !w.settled);

  void aim(List<WeaveMember> members, Set<String> active, String? focus, {required bool jump}) {
    final ids = {for (final m in members) m.id};
    _weavers.removeWhere((id, _) => !ids.contains(id));
    for (final id in ids) {
      final fresh = !_weavers.containsKey(id), w = of(id);
      w
        ..workTo = active.contains(id) ? 1 : 0
        ..lightTo = focus == null || focus == id ? 1 : 0.25;
      if (jump || fresh) {
        w
          ..work = w.workTo
          ..light = w.lightTo;
      }
    }
  }

  /// 直接到目的地（減少動態效果）。
  void rest() {
    _beat = 0;
    for (final w in _weavers.values) {
      w
        ..work = w.workTo
        ..light = w.lightTo;
    }
    notifyListeners();
  }

  /// 打緯。正在回升時再打一次，從現在的高度接著壓下去，不跳回最上面。
  void strike() {
    if (_beat > 0 && _beat < _beatHold) return;
    _beat = math.max(1e-6, _beatDown * math.pow(press, 1 / _beatPower));
  }

  void advance(double dt) {
    for (final w in _weavers.values) {
      if (w.work > 0 || w.workTo > 0) w.phase += dt * w.speed;
      w
        ..work = _toward(w.work, w.workTo, dt / 0.6)
        ..light = _toward(w.light, w.lightTo, dt / 0.24);
    }
    if (_beat > 0) {
      _beat += dt / (WeaveLoom.beatDuration.inMilliseconds / 1000);
      if (_beat >= 1) _beat = 0;
    }
    notifyListeners();
  }

  static double _toward(double from, double to, double step) =>
      from < to ? math.min(to, from + step) : math.max(to, from - step);
}

class _LoomPainter extends CustomPainter {
  _LoomPainter({required this.geometry, required this.dyes, required this.ink, required this.motion})
    : super(repaint: motion);

  final LoomGeometry geometry;
  final WeaveDyes dyes;
  final Color ink;
  final _LoomMotion motion;

  static const _white = WeaveRgb(255, 255, 255);
  static const _black = WeaveRgb(0, 0, 0);

  @override
  void paint(Canvas canvas, Size size) {
    final g = geometry, layout = g.layout, m = layout.metrics, h = size.height;
    if (h <= 0 || g.warps <= 0) return;
    final press = motion.press, narrow = g.narrow;
    final bar = h - g.heddle + g.stroke * press;
    final thick = math.min(2.2, g.thread * 0.34);

    // 靜止的經線照顏色分組，一組畫一次：布邊、本色的（束與束之間、右緣、閒著的成員）
    final still = <int, List<(int, int)>>{};
    void add(WeaveRgb color, double alpha, int from, int to) {
      if (to > from) (still[yarnColor(color, alpha).toARGB32()] ??= []).add((from, to));
    }

    add(dyes.selvage, 1, 0, m.selvage);
    var edge = m.selvage;
    final busy = <_Busy>[];
    for (var i = 0; i < layout.columns.length; i++) {
      final member = layout.columns[i], w = motion.of(member.id);
      final (from, to) = layout.warpRange(i);
      add(dyes.linenA, 1, edge, from);
      edge = to;
      final work = Curves.easeInOut.transform(w.work);
      if (work <= 0) {
        add(dyes.linenA, w.light, from, to);
      } else {
        busy.add(_Busy(from, to, LoomPick(w.phase), work, w.light, dyes.memberYarn(member.colorIndex)));
      }
    }
    add(dyes.linenA, 1, edge, g.warps);
    still.forEach((argb, ranges) {
      final points = Float32List(ranges.fold(0, (n, r) => n + (r.$2 - r.$1) * 4));
      var k = 0;
      for (final (from, to) in ranges) {
        for (var x = from; x < to; x++) {
          points[k] = points[k + 2] = g.warpX(x);
          points[k + 3] = h;
          k += 4;
        }
      }
      _lines(canvas, points, Color(argb), thick, h);
    });

    // 進行中的經線：奇偶兩組往兩側讓開，浮上來的亮一點、沉下去的暗一點，看得出是上下開合
    final kink = bar + (narrow ? 0 : 4);
    for (final b in busy) {
      final open = b.pick.shed * b.work * (1 - press), color = mixWeaveRgb(dyes.linenA, b.dye, b.work);
      b.open = open;
      final shift = math.min(4.0, g.thread * 0.42) * open;
      for (final odd in open > 0 ? const [1, 0] : const [0, 1]) {
        final up = odd == 0 ? open : -open, count = _count(b.from, b.to, odd);
        if (count == 0) continue;
        final points = Float32List(count * 8);
        var k = 0;
        for (var x = b.from + ((b.from & 1) == odd ? 0 : 1); x < b.to; x += 2) {
          final cx = g.warpX(x), bent = cx + (odd == 0 ? shift : -shift);
          points[k] = cx;
          points[k + 2] = points[k + 4] = bent;
          points[k + 3] = points[k + 5] = kink;
          points[k + 6] = cx;
          points[k + 7] = h;
          k += 8;
        }
        final tone = up >= 0 ? mixWeaveRgb(color, _white, up * 0.20) : mixWeaveRgb(color, _black, -up * 0.24);
        _lines(canvas, points, yarnColor(tone, b.light), thick * (1 + up * 0.14), h);
      }
    }

    final rod = Paint()
      ..color = ink.withValues(alpha: 0.85)
      ..strokeWidth = 1.2;
    final over = narrow ? 8.0 : 10.0;
    for (final y in narrow ? [bar] : [bar, bar + 8]) {
      canvas.drawLine(Offset(-over, y), Offset(g.width + over, y), rod);
    }

    for (final b in busy) {
      _shuttle(canvas, b, h, press, bar + (narrow ? 0 : 8), thick);
    }
  }

  static int _count(int from, int to, int odd) => (to - from + ((from & 1) == odd ? 1 : 0)) ~/ 2;

  /// 一組同色的線一次畫完；最上面淡出。
  void _lines(Canvas canvas, Float32List points, Color color, double width, double h) {
    canvas.drawRawPoints(
      ui.PointMode.lines,
      points,
      Paint()
        ..strokeWidth = width
        ..shader = ui.Gradient.linear(
          Offset.zero,
          Offset(0, h),
          [color.withValues(alpha: 0), color.withValues(alpha: color.a * 0.75), color],
          const [0, 0.22, 1],
        ),
    );
  }

  void _shuttle(Canvas canvas, _Busy b, double h, double press, double rod, double thick) {
    final g = geometry, narrow = g.narrow, pick = b.pick;
    final x0 = b.from * g.thread, x1 = b.to * g.thread;
    final r = math.min(narrow ? 8.0 : 15.0, (x1 - x0) * 0.28), hq = r * (narrow ? 0.38 : 0.35);
    final alpha = b.work * b.light;
    final sx = x0 + r + (x1 - x0 - 2 * r) * pick.at;
    // 打緯時被綜絖推著往織口走，不會從中間穿過去
    final sy = math.max(h - (narrow ? 12 : 19), math.min(h - hq - 1, rod + hq + 1.5));
    final yarn = yarnColor(b.dye), width = narrow ? 1.4 : 1.8;

    void tail(bool fromLeft, double opacity, double squash) {
      final d = fromLeft ? 1.0 : -1.0, a = fromLeft ? x0 + 2 : x1 - 2, end = sx - d * r * 0.7;
      final near = math.max(0.0, (sx - a) * d);
      canvas
        ..save()
        ..translate(0, h - 1)
        ..scale(1, squash)
        ..translate(0, 1 - h);
      paintStrand(
        canvas,
        Path()
          ..moveTo(a, h - 1)
          ..cubicTo(
            a + d * math.min(near * 0.4, 6),
            h - 5,
            sx - d * math.min(near, r * 1.6),
            h - 3.5,
            end,
            sy + hq * 0.2,
          ),
        yarn,
        width,
        shadow: false,
        opacity: opacity * alpha,
      );
      canvas.restore();
    }

    // 停在邊上時：鋪好的那條沉進織口，同時從這一邊牽出下一趟的線頭
    final sink = Curves.easeIn.transform(pick.sink);
    tail(pick.forward, 1 - sink * sink, (1 - sink) * (1 - press * 0.6));
    if (sink > 0) tail(!pick.forward, sink, 1 - press * 0.6);

    canvas.drawOval(
      Rect.fromCenter(center: Offset(sx, sy + 2.5), width: r * 2, height: hq * 2),
      Paint()..color = Color.fromRGBO(0, 0, 0, 0.18 * alpha),
    );
    final body = Path()
      ..moveTo(sx - r, sy)
      ..quadraticBezierTo(sx, sy - hq * 2, sx + r, sy)
      ..quadraticBezierTo(sx, sy + hq * 2, sx - r, sy);
    canvas
      ..drawPath(body, Paint()..color = ink.withValues(alpha: alpha))
      ..drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(center: Offset(sx, sy), width: r * 0.9, height: hq * 0.76),
          Radius.circular(hq * 0.38),
        ),
        Paint()..color = yarn.withValues(alpha: alpha),
      );

    // 梭子在開口裡：浮上來的那一組壓在它上面。闔著時全透明，兩組交換的那一刻不會跳
    final veil = Curves.easeIn.transform(b.open.abs().clamp(0.0, 1.0));
    if (veil <= 0.02) return;
    final odd = b.open > 0 ? 0 : 1, points = <double>[];
    for (var x = b.from + ((b.from & 1) == odd ? 0 : 1); x < b.to; x += 2) {
      final cx = g.warpX(x), k = 1 - (cx - sx).abs() / r;
      if (k <= 0) continue;
      final half = hq * math.min(1, k * 2) + 0.8;
      points.addAll([cx, sy - half, cx, sy + half]);
    }
    if (points.isEmpty) return;
    canvas.drawRawPoints(
      ui.PointMode.lines,
      Float32List.fromList(points),
      Paint()
        ..strokeWidth = thick * 1.14
        ..color = yarnColor(mixWeaveRgb(b.dye, _white, 0.20), veil * alpha),
    );
  }

  @override
  bool shouldRepaint(_LoomPainter old) =>
      old.geometry.layout != geometry.layout ||
      old.geometry.zoom != geometry.zoom ||
      old.geometry.height != geometry.height ||
      old.dyes != dyes ||
      old.ink != ink;
}

/// 這一格正在織的一束。
class _Busy {
  _Busy(this.from, this.to, this.pick, this.work, this.light, this.dye);

  final int from;
  final int to;
  final LoomPick pick;
  final double work;
  final double light;
  final WeaveRgb dye;
  double open = 0;
}
