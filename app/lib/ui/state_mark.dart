// 會話的狀態記號：在忙（原地緩慢明暗變化的游標短條）、等你（琥珀點）、受阻（紅點）、有新回复（品牌色點），其餘留空。
// 用外框時（ui/notch_frame.dart）會話欄的每一列、標籤與窄欄都把它放在固定的一欄，不疊在圖示上，掃一眼那一欄就知道哪個要你看；
// 標籤頁總覽卡片也共用同一個游標短條元件。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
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
          MarkKind.busy => BusyCaret(size: size),
          MarkKind.waiting => dot(c.warning),
          MarkKind.unread => dot(c.brandFill),
          MarkKind.blocked => dot(c.destructive),
        },
      ),
    );
  }
}

/// 畫面上所有的游標短條共用一個每 350ms 走一拍的計時器（10 拍 = 3.5 秒呼吸週期）：
/// 峰值與谷值各停留兩拍，明暗值未變化的節拍不發通知、不觸發重畫（每週期僅重畫 8 次，平均每秒約 2.29 次，任一秒內最多 3 次）。
class _Beat extends ChangeNotifier {
  static final instance = _Beat();
  static const tick = Duration(milliseconds: 350);

  /// 10 拍對稱呼吸曲線（0.28 ↔ 0.94）：第 0→1 拍與第 5→6 拍明暗相同，自動略過重畫。
  static const opacities = <double>[0.94, 0.94, 0.78, 0.56, 0.36, 0.28, 0.28, 0.36, 0.56, 0.78];

  Timer? _timer;
  var step = 0;

  bool get isTimerActive => _timer?.isActive ?? false;
  double get opacity => opacities[step];

  static int _quantizeAlpha(double a) => (a * 255).round();

  void _advance() {
    final prevAlpha = _quantizeAlpha(opacities[step]);
    step = (step + 1) % opacities.length;
    final nextAlpha = _quantizeAlpha(opacities[step]);
    if (nextAlpha == prevAlpha) return;
    notifyListeners();
  }

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    _timer ??= Timer.periodic(tick, (_) => _advance());
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (hasListeners) return;
    _timer?.cancel();
    _timer = null;
    step = 0;
  }
}

/// 在忙的終端游標短條：10px 格內為 3.0×7.6 邏輯像素、圓角 1.1、次要字色 [TapColors.fg2]，隨 [size] 等比例縮放。
/// 只做緩慢明暗呼吸、不位移；開啟系統減少動態效果、分頁不在畫面上（[TickerMode] 停用）或 [staticOnly] 時退訂計時器並停在靜止亮度。
class BusyCaret extends LeafRenderObjectWidget {
  const BusyCaret({super.key, this.size = 10, this.staticOnly = false});

  final double size;
  final bool staticOnly;

  /// 減少動態效果或背景分頁時的靜止不透明度。
  static const double staticOpacity = 0.86;

  /// 共用呼吸計時器的單拍間隔。
  static const Duration beatInterval = _Beat.tick;

  @visibleForTesting
  static bool get debugTimerActive => _Beat.instance.isTimerActive;

  @visibleForTesting
  static int get debugStep => _Beat.instance.step;

  @visibleForTesting
  static double get debugOpacity => _Beat.instance.opacity;

  @visibleForTesting
  static RRect caretRRect(Size size, Matrix4 transform, double ratio) =>
      RenderBusyCaret.caretRRect(size, transform, ratio);

  static double _ratioOf(BuildContext context) {
    MediaQuery.maybeDevicePixelRatioOf(context);
    return View.maybeOf(context)?.devicePixelRatio ?? 1;
  }

  bool _shouldAnimate(BuildContext context) =>
      !staticOnly && TickerMode.valuesOf(context).enabled && !MediaQuery.disableAnimationsOf(context);

  @override
  RenderBusyCaret createRenderObject(BuildContext context) =>
      RenderBusyCaret(size, TapTheme.colorsOf(context).fg2, _shouldAnimate(context), _ratioOf(context));

  @override
  void updateRenderObject(BuildContext context, RenderBusyCaret renderObject) {
    renderObject
      ..markSize = size
      ..color = TapTheme.colorsOf(context).fg2
      ..animate = _shouldAnimate(context)
      ..devicePixelRatio = _ratioOf(context);
  }
}

class RenderBusyCaret extends RenderBox {
  RenderBusyCaret(this._markSize, this._color, this._animate, this._devicePixelRatio);

  double _markSize;
  set markSize(double value) {
    if (value == _markSize) return;
    _markSize = value;
    markNeedsLayout();
  }

  Color _color;
  set color(Color value) {
    if (value == _color) return;
    _color = value;
    if (_effectiveColor.toARGB32() != _paintedArgb) markNeedsPaint();
  }

  bool _animate;
  set animate(bool value) {
    if (value == _animate) return;
    _animate = value;
    _syncListening();
    if (_effectiveColor.toARGB32() != _paintedArgb) markNeedsPaint();
  }

  double _devicePixelRatio;
  set devicePixelRatio(double value) {
    if (value == _devicePixelRatio) return;
    _devicePixelRatio = value;
    markNeedsPaint();
  }

  var _listening = false;
  int? _paintedArgb;
  var _debugPaintCount = 0;

  @visibleForTesting
  int get debugPaintCount => _debugPaintCount;

  @override
  bool get isRepaintBoundary => true;

  Color get _effectiveColor {
    final opacity = _animate ? _Beat.instance.opacity : BusyCaret.staticOpacity;
    return _color.withValues(alpha: (_color.a * opacity).clamp(0.0, 1.0));
  }

  void _onBeat() {
    if (!_animate || !attached) return;
    if (_effectiveColor.toARGB32() == _paintedArgb) return;
    markNeedsPaint();
  }

  void _setListening(bool shouldListen) {
    if (shouldListen == _listening) return;
    _listening = shouldListen;
    if (shouldListen) {
      _Beat.instance.addListener(_onBeat);
    } else {
      _Beat.instance.removeListener(_onBeat);
    }
  }

  void _syncListening() => _setListening(attached && _animate);

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _syncListening();
  }

  @override
  void detach() {
    _setListening(false);
    super.detach();
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.constrain(Size.square(_markSize));

  @override
  void performLayout() {
    size = computeDryLayout(constraints);
  }

  /// 將游標短條的四條直邊對齊實體像素格線（含電腦版 14/13 整體縮放與 1、1.25、1.5、2 倍螢幕），避免次像素邊緣發虛；
  /// 有旋轉、斜切或透視變換時退回邏輯座標。
  @visibleForTesting
  static RRect caretRRect(Size size, Matrix4 transform, double ratio) {
    final m = transform.storage;
    final sx = m[0] * ratio;
    final sy = m[5] * ratio;
    final tx = m[12] * ratio;
    final ty = m[13] * ratio;
    if (m[1] != 0 || m[4] != 0 || m[3] != 0 || m[7] != 0 || sx <= 0 || sy <= 0) {
      final w = size.width * 0.30;
      final h = size.height * 0.76;
      final r = math.min(math.min(w, h) / 2, size.shortestSide * 0.11);
      final rect = Rect.fromCenter(center: size.center(Offset.zero), width: w, height: h);
      return RRect.fromRectAndRadius(rect, Radius.circular(r));
    }
    final boxWPx = sx * size.width;
    final boxHPx = sy * size.height;
    final wPx = math.max(1, (boxWPx * 0.30).round()).toDouble();
    final hPx = math.max(1, (boxHPx * 0.76).round()).toDouble();
    final leftPx = (tx + (boxWPx - wPx) / 2).roundToDouble();
    final topPx = (ty + (boxHPx - hPx) / 2).roundToDouble();
    final rightPx = leftPx + wPx;
    final bottomPx = topPx + hPx;
    final rPx = math.min(math.min(wPx, hPx) / 2, math.min(boxWPx, boxHPx) * 0.11);
    return RRect.fromRectAndRadius(
      Rect.fromLTRB((leftPx - tx) / sx, (topPx - ty) / sy, (rightPx - tx) / sx, (bottomPx - ty) / sy),
      Radius.elliptical(rPx / sx, rPx / sy),
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    _debugPaintCount++;
    final color = _effectiveColor;
    _paintedArgb = color.toARGB32();
    if (size.isEmpty || color.a <= 0) return;
    final rrect = caretRRect(size, getTransformTo(null), _devicePixelRatio).shift(offset);
    context.canvas.drawRRect(rrect, Paint()..color = color);
  }
}
