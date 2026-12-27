// 等你決定的線頭：從布裡垂出來、另一頭繫著一顆圓珠停在問題旁邊的一條線。
//
// - [RopeSim] 是物理，不依賴 Flutter：固定步長、沒有隨機，同樣的輸入得到同樣的結果。
// - [WeaveRope] 是畫面：拉動圓珠、捲動時輕輕晃、決定後把線收回布裡。讀屏與鍵盤不靠它，頁面上另有按鈕。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'strand.dart';

enum RopeState {
  /// 圓珠繫在問題旁邊（剛放開時正在彈回去）。
  tied,

  /// 圓珠被抓著。
  held,

  /// 正在收回布裡。
  retracting,

  /// 已經收完，畫面上什麼都沒有。
  gone,
}

/// 一條垂著的線（Verlet）：第一個節點縫在布上，最後一個是圓珠。單位是邏輯像素與秒。
class RopeSim {
  RopeSim(double startX, double startY, double endX, double endY)
    : _x0 = startX,
      _y0 = startY,
      _homeX = endX,
      _homeY = endY,
      _beadX = endX,
      _beadY = endY {
    settle();
  }

  static const nodes = 16;

  /// 固定的步長：畫面更新率不同，線的軟硬與快慢仍然一樣。
  static const dt = 1 / 120;

  /// 線比兩端的距離長多少：垂下來的弧度由它決定。
  static const slack = 1.32;

  /// 拉遠時最多再從布裡抽出多長。
  static const spare = 170.0;

  /// 收回布裡要多久。
  static const retractSeconds = 0.52;

  static const _gravity = 1512 * dt * dt;
  static const _damping = 0.9644;
  static const _iterations = 14;

  /// 收回時幾乎沒有慣性，也輕得多：尾端沿著線原來的樣子跟進去。
  /// 照平時的重力與阻尼，尾端會先往下掉，線越短甩得越快，最後從起點的另一邊飛出去。
  static const _retractGravity = 0.35, _retractDamping = 0.78;

  /// 相鄰兩節折超過約 40 度就撐開（甩得最快的瞬間會到 60 度出頭）：隔一個節點的兩點至少距離一節的這麼多倍。
  /// 線有粗細，折成尖角或在圓珠旁邊捲成一團都不像線。
  static const _bend = 1.879;

  /// 一步最多動多遠：手指一下子跳開時，線不會被甩出畫面。
  static const _fastest = 30.0;

  /// 圓珠彈回去的彈簧：每秒 26 弧度，稍微過頭一次。
  static const _spring = 26.0;
  static const _springDamping = 0.52;

  double _x0, _y0, _homeX, _homeY, _beadX, _beadY;
  double _beadVx = 0, _beadVy = 0;
  final Float64List _x = Float64List(nodes), _y = Float64List(nodes);
  final Float64List _px = Float64List(nodes), _py = Float64List(nodes);
  final Float64List _vx = Float64List(nodes), _vy = Float64List(nodes);
  double _length = 0, _pulledLength = 0, _out = 0, _spent = 0;
  int _quiet = 0;
  bool _asleep = true;
  RopeState _state = RopeState.tied;

  RopeState get state => _state;

  /// 現在放出來多長。
  double get length => _length;

  /// 垂著不動時多長。
  double get restLength => math.max(24, _distance(_x0, _y0, _homeX, _homeY) * slack);

  /// 已經靜止：不必再算、不必再畫。
  bool get asleep => _asleep;

  (double, double) get start => (_x0, _y0);
  (double, double) get home => (_homeX, _homeY);
  (double, double) get bead => (_x[nodes - 1], _y[nodes - 1]);

  /// 圓珠離原位多遠。
  double get pull => _distance(_beadX, _beadY, _homeX, _homeY);

  /// 折線實際多長。
  double get measured {
    var sum = 0.0;
    for (var i = 1; i < nodes; i++) {
      sum += _distance(_x[i - 1], _y[i - 1], _x[i], _y[i]);
    }
    return sum;
  }

  /// 還沒滿一步的時間佔一步的比例：畫的時候補在兩步之間，120 Hz 與 60 Hz 都滑順。
  double get _ahead => _asleep ? 1 : _spent / dt;

  /// 第 [i] 個節點要畫在哪裡。
  (double, double) at(int i) {
    if (i == nodes - 1 && _state == RopeState.held) return (_beadX, _beadY);
    final t = _ahead;
    return (_px[i] + (_x[i] - _px[i]) * t, _py[i] + (_y[i] - _py[i]) * t);
  }

  /// 直接到靜止的樣子：從長度正確的弧線開始鬆弛，不會從糾在一起的狀態掉下來。
  void settle() {
    if (_state == RopeState.retracting || _state == RopeState.gone) return;
    if (_state == RopeState.tied) {
      _beadX = _homeX;
      _beadY = _homeY;
      _beadVx = _beadVy = 0;
    }
    _length = _wanted();
    final d = _distance(_x0, _y0, _beadX, _beadY);
    // 拋物線的弧長約為 d + 8/3 × 垂度² / d
    final sag = d < 1 ? _length / 2 : math.sqrt(math.max(0, (_length - d) * d * 3 / 8));
    // 兩端上下對齊時所有節點落在同一條直線上，多出來的長度沒有方向可以彎：先往旁邊鼓起
    final aside = sag * math.max(0, 1 - (_beadX - _x0).abs() / math.max(1, d) * 3);
    for (var i = 0; i < nodes; i++) {
      final k = i / (nodes - 1);
      _x[i] = _px[i] = _x0 + (_beadX - _x0) * k + 4 * aside * k * (1 - k);
      _y[i] = _py[i] = _y0 + (_beadY - _y0) * k + 4 * sag * k * (1 - k);
      _vx[i] = _vy[i] = 0;
    }
    for (var n = 0; n < 480; n++) {
      if (_move(0.90) < 0.002) break;
    }
    _stop();
  }

  /// 兩端換位置（版面變了）：近的讓線自己晃過去，遠的直接到新的平衡位置。
  void anchor(double startX, double startY, double endX, double endY) {
    if (startX == _x0 && startY == _y0 && endX == _homeX && endY == _homeY) return;
    final far = _distance(startX, startY, _x0, _y0) > 80 || _distance(endX, endY, _homeX, _homeY) > 80;
    _x0 = startX;
    _y0 = startY;
    _homeX = endX;
    _homeY = endY;
    if (far) {
      settle();
    } else {
      _wake();
    }
  }

  void grab() {
    if (_state != RopeState.tied) return;
    _state = RopeState.held;
    _beadVx = _beadVy = 0;
    _wake();
  }

  /// 把圓珠拉到這裡。線會再抽出一段，抽到底之後就拉不動。
  void drag(double x, double y) {
    if (_state != RopeState.held) return;
    final reach = (restLength + spare) / 1.02, d = _distance(_x0, _y0, x, y);
    final k = d > reach ? reach / d : 1.0;
    _beadX = _x0 + (x - _x0) * k;
    _beadY = _y0 + (y - _y0) * k;
    _wake();
  }

  /// 放開：圓珠彈回原位。
  void release() {
    if (_state != RopeState.held) return;
    _state = RopeState.tied;
    _wake();
  }

  /// 收回布裡：尾端放開，線從布上那一頭被吸進去，越來越快。
  void retract() {
    if (_state == RopeState.retracting || _state == RopeState.gone) return;
    _state = RopeState.retracting;
    _pulledLength = _length;
    _out = 0;
    _wake();
  }

  /// 立即收完（減少動態效果）。
  void vanish() {
    _state = RopeState.gone;
    _length = 0;
    _stop();
  }

  /// 捲動時的晃動：[dy] 是這一次捲了多少。線的中段往旁邊盪，兩端不動。
  void sway(double dy) {
    if (_state != RopeState.tied || dy == 0) return;
    const most = 0.5;
    for (var i = 1; i < nodes - 1; i++) {
      final k = math.sin(math.pi * i / (nodes - 1));
      _vx[i] = (_vx[i] - dy * 0.02 * k).clamp(-most * k, most * k);
    }
    _wake();
  }

  /// 前進 [seconds]，傳回還有沒有在動。
  bool advance(double seconds) {
    if (_asleep) return false;
    _spent += seconds;
    while (_spent >= dt && !_asleep) {
      _spent -= dt;
      _step();
    }
    return !_asleep;
  }

  void _step() {
    switch (_state) {
      case RopeState.gone:
        return _stop();
      case RopeState.held:
        _length += (_wanted() - _length) * (_wanted() > _length ? 1 : 0.12);
      case RopeState.tied:
        final ax = (_homeX - _beadX) * _spring * _spring - _beadVx * 2 * _springDamping * _spring;
        final ay = (_homeY - _beadY) * _spring * _spring - _beadVy * 2 * _springDamping * _spring;
        _beadVx += ax * dt;
        _beadVy += ay * dt;
        _beadX += _beadVx * dt;
        _beadY += _beadVy * dt;
        final wanted = _wanted();
        _length += (wanted - _length) * (wanted > _length ? 1 : 0.12);
      case RopeState.retracting:
        _out += dt / retractSeconds;
        if (_out >= 1) return vanish();
        _length = _pulledLength * (1 - math.pow(_out, 1.7));
    }
    final free = _state == RopeState.retracting;
    final still = _move(free ? _retractDamping : _damping) < 0.012 && !free;
    final home = _state == RopeState.held || (pull < 0.05 && _beadVx.abs() + _beadVy.abs() < 1);
    _quiet = still && home && (_wanted() - _length).abs() < 0.1 ? _quiet + 1 : 0;
    if (_quiet >= 10) _stop();
  }

  /// 這一刻該放出多長：平時是 [restLength]，拉遠時跟著抽出來。
  double _wanted() => math.max(restLength, math.min(restLength + spare, _distance(_x0, _y0, _beadX, _beadY) * 1.02));

  /// 走一步，傳回動得最多的節點動了多少。
  double _move(double damping) {
    const last = nodes - 1;
    final free = _state == RopeState.retracting, segment = _length / last;
    final gravity = free ? _gravity * _retractGravity : _gravity;
    for (var i = 0; i < nodes; i++) {
      _px[i] = _x[i];
      _py[i] = _y[i];
      _x[i] += _vx[i] * damping;
      _y[i] += _vy[i] * damping + gravity;
    }
    for (var n = 0; n < _iterations; n++) {
      _x[0] = _x0;
      _y[0] = _y0;
      if (!free) {
        _x[last] = _beadX;
        _y[last] = _beadY;
      }
      for (var i = 2; i < nodes; i++) {
        _keep(i - 2, i, segment * _bend, atLeast: true, free: free);
      }
      for (var i = 1; i < nodes; i++) {
        _keep(i - 1, i, segment, free: free);
      }
    }
    _tighten(segment, free: free);
    var most = 0.0;
    for (var i = 0; i < nodes; i++) {
      _vx[i] = (_x[i] - _px[i]).clamp(-_fastest, _fastest);
      _vy[i] = (_y[i] - _py[i]).clamp(-_fastest, _fastest);
      most = math.max(most, _vx[i].abs() + _vy[i].abs());
    }
    return most;
  }

  /// 把兩個節點修正到相距 [want]（[atLeast] 時夠遠就不動）。釘住的那一端不動，由另一端補足。
  void _keep(int from, int to, double want, {required bool free, bool atLeast = false}) {
    final dx = _x[to] - _x[from], dy = _y[to] - _y[from], d = math.sqrt(dx * dx + dy * dy);
    if (d < 1e-9 || (atLeast && d >= want)) return;
    final a = from == 0 ? 0.0 : (to == nodes - 1 && !free ? 1.0 : 0.5), f = (d - want) / d;
    _x[from] += dx * f * a;
    _y[from] += dy * f * a;
    _x[to] -= dx * f * (1 - a);
    _y[to] -= dy * f * (1 - a);
  }

  /// 圓珠一下子被拉遠或線正在收的時候，只靠反覆修正會來不及，看起來像被拉長：再從兩端逐段收緊。
  void _tighten(double segment, {required bool free}) {
    const last = nodes - 1;
    for (var n = 0; n < 16; n++) {
      var over = false;
      for (var i = 1; i <= last; i++) {
        over = _pullIn(i, i - 1, segment) || over;
      }
      if (free) return;
      _x[last] = _beadX;
      _y[last] = _beadY;
      if (!over) return;
      for (var i = last - 1; i > 0; i--) {
        _pullIn(i, i + 1, segment);
      }
    }
  }

  /// 第 [i] 個節點離 [to] 太遠時拉回一節之內，傳回有沒有超過容許的誤差。
  bool _pullIn(int i, int to, double segment) {
    final dx = _x[i] - _x[to], dy = _y[i] - _y[to], d = math.sqrt(dx * dx + dy * dy);
    if (d <= segment) return false;
    _x[i] = _x[to] + dx * segment / d;
    _y[i] = _y[to] + dy * segment / d;
    return d > segment * 1.01;
  }

  void _wake() {
    if (_asleep) _spent = 0;
    _asleep = false;
    _quiet = 0;
  }

  void _stop() {
    _asleep = true;
    _spent = 0;
    _px.setAll(0, _x);
    _py.setAll(0, _y);
    _vx.fillRange(0, nodes, 0);
    _vy.fillRange(0, nodes, 0);
  }

  static double _distance(double ax, double ay, double bx, double by) =>
      math.sqrt((ax - bx) * (ax - bx) + (ay - by) * (ay - by));
}

/// 從外面控制一條 [WeaveRope]。
class WeaveRopeController {
  _WeaveRopeState? _rope;

  /// 把線收回布裡，收完呼叫 [onDone]。畫面上沒有線時立即呼叫；收到一半元件被移除時不再呼叫。
  void retract([VoidCallback? onDone]) {
    final rope = _rope;
    if (rope == null) {
      onDone?.call();
    } else {
      rope._retract(onDone);
    }
  }

  /// 讓線晃一下：線不在捲動區裡面時，由頁面在捲動時呼叫。
  void sway(double dy) => _rope?._sway(dy);
}

/// 線頭。放在能蓋住布與問題的一層（`Positioned.fill`），只有圓珠附近接收手指與滑鼠，其餘照常穿透。
///
/// 換成另一個問題時給新的 key：收回去的線不會自己再出現。
class WeaveRope extends StatefulWidget {
  const WeaveRope({
    required this.start,
    required this.end,
    required this.color,
    this.onPull,
    this.controller,
    this.width = 3.6,
    super.key,
  });

  /// 布上的起點與問題旁的終點（這一層的座標）。
  final Offset start;
  final Offset end;
  final Color color;

  /// 拉離 [threshold] 以上再放開：等於按下按鈕。在這裡面直接收線時，會從拉開的位置收回去。
  final VoidCallback? onPull;
  final WeaveRopeController? controller;
  final double width;

  static const threshold = 64.0;

  /// 抓得到的範圍（以圓珠為中心的正方形）。
  static const grabSize = 48.0;

  @override
  State<WeaveRope> createState() => _WeaveRopeState();
}

class _WeaveRopeState extends State<WeaveRope> with SingleTickerProviderStateMixin {
  late final RopeSim _sim = RopeSim(widget.start.dx, widget.start.dy, widget.end.dx, widget.end.dy);
  late final Ticker _ticker = createTicker(_tick);
  final _look = _RopeLook();
  final _done = <VoidCallback>[];
  Duration? _last;
  bool _calm = false, _armed = false;
  Offset _grip = Offset.zero;
  ScrollPosition? _scroll;
  double _pixels = 0;

  @override
  void initState() {
    super.initState();
    widget.controller?._rope = this;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _calm = MediaQuery.disableAnimationsOf(context);
    if (_calm) _still();
    final scroll = Scrollable.maybeOf(context)?.position;
    if (scroll == _scroll) return;
    _scroll?.removeListener(_scrolled);
    _scroll = scroll?..addListener(_scrolled);
    if (scroll != null && scroll.hasPixels) _pixels = scroll.pixels;
  }

  @override
  void didUpdateWidget(WeaveRope old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      if (old.controller?._rope == this) old.controller!._rope = null;
      widget.controller?._rope = this;
    }
    if (old.start != widget.start || old.end != widget.end) {
      _sim.anchor(widget.start.dx, widget.start.dy, widget.end.dx, widget.end.dy);
      _run();
    }
  }

  @override
  void dispose() {
    if (widget.controller?._rope == this) widget.controller!._rope = null;
    _scroll?.removeListener(_scrolled);
    _ticker.dispose();
    _look.dispose();
    super.dispose();
  }

  /// 減少動態效果：不經過中間的樣子，直接到平衡位置（或收完）。
  void _still() {
    if (_sim.state == RopeState.retracting) {
      _sim.vanish();
      _finish();
    }
    _sim.settle();
    _look.jump();
    if (_ticker.isActive) _ticker.stop();
  }

  void _run() {
    if (_calm) return _still();
    if (_ticker.isActive || (_sim.asleep && _look.settled)) return;
    _last = null;
    _ticker.start();
  }

  void _tick(Duration now) {
    final last = _last, seconds = last == null ? 0.0 : math.min(0.05, (now - last).inMicroseconds / 1e6);
    _last = now;
    final moving = _sim.advance(seconds), looking = _look.advance(seconds);
    if (!moving && !looking) _ticker.stop();
    if (_sim.state == RopeState.gone) _finish();
  }

  void _finish() {
    final done = [..._done];
    _done.clear();
    for (final call in done) {
      call();
    }
  }

  void _retract(VoidCallback? onDone) {
    if (_sim.state == RopeState.gone) return onDone?.call();
    if (onDone != null) _done.add(onDone);
    _armed = false;
    _look.aim(held: false, armed: false);
    _sim.retract();
    _run();
  }

  void _scrolled() {
    final pixels = _scroll!.pixels, dy = pixels - _pixels;
    _pixels = pixels;
    _sway(dy);
  }

  void _sway(double dy) {
    if (_calm) return;
    _sim.sway(dy);
    _run();
  }

  void _down(Offset at) {
    final (x, y) = _sim.bead;
    // 抓到哪裡就從哪裡拉，圓珠不會跳到手指底下
    _grip = Offset(x, y) - at;
    _sim.grab();
    _look.aim(held: true, armed: false);
    _run();
  }

  void _move(Offset at) {
    final to = at + _grip;
    _sim.drag(to.dx, to.dy);
    final armed = (to - widget.end).distance >= WeaveRope.threshold;
    if (armed != _armed) {
      _armed = armed;
      // 拉到了：放開就會送出
      if (armed && widget.onPull != null) unawaited(HapticFeedback.selectionClick());
      _look.aim(held: true, armed: armed);
    }
    _run();
  }

  void _up({required bool cancelled}) {
    if (_sim.state != RopeState.held) return;
    final fire = _armed && !cancelled && widget.onPull != null;
    _armed = false;
    _look.aim(held: false, armed: false);
    if (fire) {
      unawaited(HapticFeedback.lightImpact());
      widget.onPull!();
      if (!mounted) return;
    }
    _sim.release();
    _run();
  }

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: RepaintBoundary(
      child: ValueListenableBuilder(
        valueListenable: _look.held,
        builder: (context, held, child) => MouseRegion(
          cursor: held ? SystemMouseCursors.grabbing : SystemMouseCursors.grab,
          hitTestBehavior: HitTestBehavior.deferToChild,
          child: child,
        ),
        child: RawGestureDetector(
          behavior: HitTestBehavior.deferToChild,
          gestures: {
            _BeadRecognizer: GestureRecognizerFactoryWithHandlers<_BeadRecognizer>(
              _BeadRecognizer.new,
              (r) => r
                ..onDown = _down
                ..onMove = _move
                ..onUp = _up,
            ),
          },
          child: CustomPaint(
            size: Size.infinite,
            painter: _RopePainter(sim: _sim, look: _look, color: widget.color, width: widget.width),
          ),
        ),
      ),
    ),
  );
}

/// 碰到圓珠就由它接手：這一層通常在捲動區裡，等到分得出方向才接手的話，直著拉會先變成捲動。
class _BeadRecognizer extends OneSequenceGestureRecognizer {
  void Function(Offset at)? onDown;
  void Function(Offset at)? onMove;
  void Function({required bool cancelled})? onUp;
  int? _pointer;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (_pointer != null) return;
    super.addAllowedPointer(event);
    _pointer = event.pointer;
    resolve(GestureDisposition.accepted);
    onDown?.call(event.localPosition);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerMoveEvent) {
      onMove?.call(event.localPosition);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      onUp?.call(cancelled: event is PointerCancelEvent);
      stopTrackingPointer(event.pointer);
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) => _pointer = null;

  @override
  String get debugDescription => 'weave rope';
}

/// 圓珠的大小：抓著時變大，拉到會送出的距離再變大一點。
class _RopeLook extends ChangeNotifier {
  final ValueNotifier<bool> held = ValueNotifier(false);
  double _size = 0, _to = 0;

  /// 0 是平時、1 是抓著、1.6 是放開就會送出。
  double get size => _size;
  bool get settled => _size == _to;

  void aim({required bool held, required bool armed}) {
    _to = armed ? 1.6 : (held ? 1 : 0);
    this.held.value = held;
  }

  void jump() {
    _size = _to;
    notifyListeners();
  }

  bool advance(double seconds) {
    _size += (_to - _size) * (1 - math.exp(-seconds * 22));
    if ((_to - _size).abs() < 0.01) _size = _to;
    notifyListeners();
    return !settled;
  }

  @override
  void dispose() {
    held.dispose();
    super.dispose();
  }
}

class _RopePainter extends CustomPainter {
  _RopePainter({required this.sim, required this.look, required this.color, required this.width})
    : super(repaint: look);

  final RopeSim sim;
  final _RopeLook look;
  final Color color;
  final double width;

  static Offset _offset((double, double) p) => Offset(p.$1, p.$2);

  @override
  bool hitTest(Offset position) =>
      (sim.state == RopeState.tied || sim.state == RopeState.held) &&
      Rect.fromCenter(
        center: _offset(sim.bead),
        width: WeaveRope.grabSize,
        height: WeaveRope.grabSize,
      ).contains(position);

  @override
  void paint(Canvas canvas, Size size) {
    if (sim.state == RopeState.gone) return;
    const last = RopeSim.nodes - 1;
    final points = [for (var i = 0; i <= last; i++) _offset(sim.at(i))];
    final path = Path()..moveTo(points.first.dx, points.first.dy);
    for (var i = 1; i < last; i++) {
      final mid = (points[i] + points[i + 1]) / 2;
      path.quadraticBezierTo(points[i].dx, points[i].dy, mid.dx, mid.dy);
    }
    path.lineTo(points.last.dx, points.last.dy);
    // 線從布裡穿出來的那個孔
    canvas.drawOval(
      Rect.fromCenter(center: points.first + const Offset(0, 0.6), width: width * 1.9, height: width * 1.3),
      Paint()..color = const Color(0x4D000000),
    );
    paintStrand(canvas, path, color, width);

    // 收到最後，圓珠跟著線一起鑽進布裡
    final fade = sim.state == RopeState.retracting ? math.min(1.0, sim.length / 36) : 1.0;
    final at = points.last, r = (width * 1.4 + look.size * 2) * fade;
    if (r < 0.3) return;
    canvas
      ..drawCircle(at + Offset(0, r * 0.45), r, Paint()..color = const Color(0x2E000000))
      ..drawCircle(
        at,
        r,
        Paint()
          ..shader = RadialGradient(
            center: const Alignment(-0.35, -0.45),
            radius: 1.05,
            colors: [
              Color.lerp(color, const Color(0xFFFFFFFF), 0.42)!,
              color,
              Color.lerp(color, const Color(0xFF000000), 0.18)!,
            ],
            stops: const [0, 0.5, 1],
          ).createShader(Rect.fromCircle(center: at, radius: r)),
      );
  }

  @override
  bool shouldRepaint(_RopePainter old) => old.sim != sim || old.color != color || old.width != width;
}
