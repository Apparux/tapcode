// 布面：照捲動位置只建看得見的幾段；手指或滑鼠移過時光跟著走；點織紋選任務；往右拖把布展開。
//
// 這一層只有圖：讀屏與鍵盤一律走右側的文字清單，布排除在語意之外。
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import '../../logic/team_weave.dart';
import 'strand.dart';
import 'yarn_bolt.dart';

Color yarnColor(WeaveRgb c, [double opacity = 1]) => Color(0xFF000000 | c.packed).withValues(alpha: opacity);

/// 團隊的布才有排版（時間 → 位置）。
extension TeamBolt on YarnBolt<WeaveGrid> {
  WeaveLayout get layout => grid.layout;
}

class YarnCloth extends StatefulWidget {
  const YarnCloth({
    required this.bolt,
    required this.viewport,
    this.zoom = 1,
    this.bakeZoom = 1,
    this.keep,
    this.fade = kAlwaysDismissedAnimation,
    this.reveal = kAlwaysCompleteAnimation,
    this.selected,
    this.brand,
    this.onTap,
    this.onStretchStart,
    this.onStretchUpdate,
    this.onStretchEnd,
    super.key,
  });

  final YarnBolt<WeaveGrid> bolt;

  /// 看得見的範圍（上、下，以這塊布的左上角為準的邏輯像素）。
  final ValueListenable<(double, double)> viewport;

  /// 現在放大幾倍；拖曳時每一格都變。
  final double zoom;

  /// 圖片照幾倍烘：拖曳時維持不變，放手才換成 [zoom]。
  final double bakeZoom;
  final YarnKeep? keep;

  /// 其餘部分褪色的進度。
  final Animation<double> fade;

  /// 插入的那一段展開的進度（[WeaveLayout.insert]）。
  final Animation<double> reveal;

  /// 選取的任務：它的派工線會從布邊浮起。
  final WeaveTask? selected;

  /// 浮起的派工線的顏色。
  final Color? brand;

  /// 點到布：點在底布上時傳 null。
  final void Function(WeaveBlock? block)? onTap;
  final GestureDragStartCallback? onStretchStart;
  final GestureDragUpdateCallback? onStretchUpdate;
  final GestureDragEndCallback? onStretchEnd;

  /// 插入的那一段只展開到 [reveal] 時，布上的位置 [y]（邏輯像素、未放大）畫在哪裡。
  static double shownY(WeaveLayout layout, double y, double reveal) {
    final insert = layout.insert;
    if (insert == null || reveal >= 1) return y;
    final thread = layout.metrics.thread, top = insert.row * thread, span = insert.rows * thread;
    if (y <= top) return y;
    return y >= top + span ? y - span * (1 - reveal) : math.min(y, top + span * reveal);
  }

  @override
  State<YarnCloth> createState() => _YarnClothState();
}

class _YarnClothState extends State<YarnCloth> with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _light = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 160),
    reverseDuration: const Duration(milliseconds: 420),
  );
  final ValueNotifier<Offset> _touch = ValueNotifier(Offset.zero);

  WeaveLayout get _layout => widget.bolt.layout;
  double get _thread => _layout.metrics.thread * widget.zoom;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) setState(widget.bolt.dropTiles);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _light.dispose();
    _touch.dispose();
    super.dispose();
  }

  /// 畫面上的位置換成第幾條紗。
  Offset _threads(Offset local) {
    final insert = _layout.insert, t = widget.reveal.value;
    var y = local.dy / _thread;
    if (insert != null && t < 1 && y > insert.row + insert.rows * t) y += insert.rows * (1 - t);
    return Offset(local.dx / _thread, y);
  }

  void _shine(Offset local) {
    _touch.value = _threads(local);
    _light.forward();
  }

  void _dim() => _light.reverse();

  /// 一段一段切開：插入處一定在邊界上，展開時上下兩半才能分開移動。
  List<(int, int)> _tiles() {
    final rows = widget.bolt.grid.height;
    final step = (400 / (_layout.metrics.thread * widget.bakeZoom)).round().clamp(24, YarnBolt.maxTileRows);
    final cut = _layout.insert?.end ?? rows;
    return [
      for (var y = 0; y < cut; y += step) (y, math.min(cut, y + step)),
      for (var y = cut; y < rows; y += step) (y, math.min(rows, y + step)),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final bolt = widget.bolt, thread = _thread;
    final width = bolt.grid.width * thread;
    final tiles = _tiles();
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final bakeThread = _layout.metrics.thread * widget.bakeZoom * ratio;
    final content = AnimatedBuilder(
      animation: Listenable.merge([widget.viewport, widget.reveal]),
      builder: (context, _) {
        final insert = _layout.insert, t = widget.reveal.value;
        final hidden = insert == null ? 0.0 : insert.rows * (1 - t) * thread;
        final cut = insert == null ? double.infinity : insert.end * thread - hidden;
        final (top, bottom) = widget.viewport.value;
        final upper = <Widget>[], lower = <Widget>[];
        for (final (from, to) in tiles) {
          final below = insert != null && from >= insert.end;
          final y = from * thread - (below ? hidden : 0), h = (to - from) * thread;
          if (y + h < top - 80 || y > bottom + 80 || (!below && y >= cut)) continue;
          (below ? lower : upper).add(
            Positioned(
              key: ValueKey((from, to)),
              left: 0,
              top: y,
              width: width,
              height: h,
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _TilePainter(
                    bolt: bolt,
                    from: from,
                    to: to,
                    thread: bakeThread,
                    keep: widget.keep,
                    fade: widget.fade,
                  ),
                ),
              ),
            ),
          );
        }
        return Stack(
          clipBehavior: Clip.none,
          children: [
            if (insert == null)
              ...upper
            else
              Positioned(
                left: 0,
                top: 0,
                width: width,
                height: cut,
                child: ClipRect(child: Stack(children: upper)),
              ),
            ...lower,
            Positioned.fill(
              child: CustomPaint(
                painter: _StitchPainter(
                  bolt: bolt,
                  zoom: widget.zoom,
                  fade: widget.fade,
                  reveal: t,
                  visible: (top, bottom),
                  selected: widget.selected,
                  brand: widget.brand,
                ),
              ),
            ),
          ],
        );
      },
    );
    return ExcludeSemantics(
      child: MouseRegion(
        cursor: widget.onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
        onHover: (e) => _shine(e.localPosition),
        onExit: (_) => _dim(),
        child: Listener(
          onPointerDown: (e) => _shine(e.localPosition),
          onPointerMove: (e) => _shine(e.localPosition),
          onPointerUp: (e) {
            if (e.kind != PointerDeviceKind.mouse) _dim();
          },
          onPointerCancel: (_) => _dim(),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: widget.onTap == null
                ? null
                : (d) {
                    final p = _threads(d.localPosition);
                    widget.onTap!(bolt.grid.blockAt(p.dx, p.dy));
                  },
            onHorizontalDragStart: widget.onStretchStart,
            onHorizontalDragUpdate: widget.onStretchUpdate,
            onHorizontalDragEnd: widget.onStretchEnd,
            child: SizedBox(
              width: width,
              child: Stack(
                clipBehavior: Clip.none,
                fit: StackFit.expand,
                children: [
                  content,
                  RepaintBoundary(
                    child: CustomPaint(
                      painter: _LightPainter(
                        bolt: bolt,
                        thread: thread,
                        pixelRatio: ratio,
                        touch: _touch,
                        strength: _light,
                        keep: widget.keep,
                        fade: widget.fade,
                        reveal: widget.reveal,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TilePainter extends CustomPainter {
  _TilePainter({
    required this.bolt,
    required this.from,
    required this.to,
    required this.thread,
    required this.keep,
    required this.fade,
  }) : super(repaint: fade);

  final YarnBolt<WeaveGrid> bolt;
  final int from;
  final int to;
  final double thread;
  final YarnKeep? keep;
  final Animation<double> fade;

  @override
  void paint(Canvas canvas, Size size) =>
      bolt.paintTile(canvas, Offset.zero & size, from, to, thread: thread, keep: keep, fade: fade.value);

  @override
  bool shouldRepaint(_TilePainter old) =>
      old.bolt != bolt ||
      old.from != from ||
      old.to != to ||
      old.thread != thread ||
      old.keep != keep ||
      old.fade != fade;
}

class _LightPainter extends CustomPainter {
  _LightPainter({
    required this.bolt,
    required this.thread,
    required this.pixelRatio,
    required this.touch,
    required this.strength,
    required this.keep,
    required this.fade,
    required this.reveal,
  }) : super(repaint: Listenable.merge([touch, strength, fade]));

  final YarnBolt<WeaveGrid> bolt;
  final double thread;
  final double pixelRatio;
  final ValueNotifier<Offset> touch;
  final Animation<double> strength;
  final YarnKeep? keep;
  final Animation<double> fade;
  final Animation<double> reveal;

  @override
  void paint(Canvas canvas, Size size) {
    if (strength.value <= 0 || (bolt.layout.insert != null && reveal.value < 1)) return;
    bolt.paintLight(
      canvas,
      origin: Offset.zero,
      thread: thread,
      pixelRatio: pixelRatio,
      touch: touch.value,
      strength: Curves.easeOut.transform(strength.value),
      keep: keep,
      fade: fade.value,
    );
  }

  @override
  bool shouldRepaint(_LightPainter old) =>
      old.bolt != bolt || old.thread != thread || old.pixelRatio != pixelRatio || old.keep != keep || old.fade != fade;
}

/// 縫在布上的東西：驗證通過的白線、使用者說過的話（布邊的小十字）、空閒的摺痕，以及選取任務時浮起的派工線。
class _StitchPainter extends CustomPainter {
  _StitchPainter({
    required this.bolt,
    required this.zoom,
    required this.fade,
    required this.reveal,
    required this.visible,
    required this.selected,
    required this.brand,
  }) : super(repaint: fade);

  final YarnBolt<WeaveGrid> bolt;
  final double zoom;
  final Animation<double> fade;
  final double reveal;
  final (double, double) visible;
  final WeaveTask? selected;
  final Color? brand;

  @override
  void paint(Canvas canvas, Size size) {
    final layout = bolt.layout, m = layout.metrics, input = layout.input, dyes = bolt.grid.dyes;
    final width = bolt.grid.width * m.thread, edge = m.selvage * m.thread;
    final alpha = 1 - fade.value * 0.6;
    final top = visible.$1 / zoom - 40, bottom = visible.$2 / zoom + 40;
    double shown(double y) => YarnCloth.shownY(layout, y, reveal);
    bool out(double y) => y < top || y > bottom;
    canvas
      ..save()
      ..scale(zoom);

    final white = Paint()..color = yarnColor(dyes.white, alpha);
    final shade = Paint()..color = Color.fromRGBO(20, 14, 8, 0.34 * alpha);
    for (final at in input.passes) {
      final y = shown(layout.stitchY(at));
      if (y <= 4 || out(y)) continue;
      for (var x = edge + 5; x < width - 10; x += 12) {
        final r = RRect.fromLTRBR(x, y, x + 7.5, y + 2.1, const Radius.circular(1.05));
        canvas
          ..drawRRect(r.shift(const Offset(0, 1.1)), shade)
          ..drawRRect(r, white);
      }
    }

    if (edge >= 14) {
      final cx = edge / 2, words = [for (final at in input.words) shown(layout.stitchY(at))]..sort();
      final cross = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = 1.6;
      var last = double.negativeInfinity;
      for (final y in words) {
        if (y < 6 || y - last < 9) continue; // 接連說的幾句疊成一個
        last = y;
        if (out(y)) continue;
        for (final (dy, color) in [
          (1.0, Color.fromRGBO(10, 8, 30, 0.5 * alpha)),
          (0.0, yarnColor(dyes.white, alpha)),
        ]) {
          cross.color = color;
          canvas
            ..drawLine(Offset(cx - 3, y - 3 + dy), Offset(cx + 3, y + 3 + dy), cross)
            ..drawLine(Offset(cx + 3, y - 3 + dy), Offset(cx - 3, y + 3 + dy), cross);
        }
      }
    }

    final glow = dyes.dark ? 0.2 : 1.0;
    for (final e in layout.entries) {
      if (e.kind != WeaveEntryKind.gap) continue;
      final rect = Rect.fromLTWH(0, shown(e.y), width, m.gap);
      if (rect.bottom < top || rect.top > bottom) continue;
      canvas.drawRect(
        rect,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              const Color(0x00FFFAF0),
              Color.fromRGBO(255, 250, 240, 0.28 * glow),
              const Color.fromRGBO(16, 10, 4, 0.55),
              const Color.fromRGBO(16, 10, 4, 0.30),
              const Color.fromRGBO(16, 10, 4, 0),
            ],
            stops: const [0, 0.36, 0.5, 0.53, 1],
          ).createShader(rect),
      );
    }

    final task = selected, column = task == null ? -1 : layout.columnOf(task.memberId);
    if (task != null && column >= 0 && fade.value > 0.02) {
      final from = edge * 0.5, to = layout.warpRange(column).$1 * m.thread + 10;
      for (final q in input.dispatches) {
        if (q.memberId != task.memberId || q.code != task.code) continue;
        final y = shown(layout.yOf(q.at));
        if (out(y)) continue;
        final x = from + (to - from) * fade.value;
        paintStrand(
          canvas,
          Path()
            ..moveTo(from, y)
            ..cubicTo(x * 0.4, y - 2.5, x * 0.7, y + 2.5, x, y),
          brand ?? yarnColor(dyes.selvage),
          math.min(3, m.thread),
        );
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_StitchPainter old) =>
      old.bolt != bolt ||
      old.zoom != zoom ||
      old.reveal != reveal ||
      old.visible != visible ||
      old.selected != selected ||
      old.brand != brand ||
      old.fade != fade;
}
