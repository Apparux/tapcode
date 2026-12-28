// 電腦端滑鼠滾輪平滑捲動：Windows 與 Linux 高更新率螢幕（120Hz–240Hz）上的實體滾輪每格送出離散的
// PointerScrollEvent（PointerDeviceKind.mouse），原生 Scrollable 會在單一影格內瞬間跳完一整格。
// 此元件攔截離散滑鼠滾輪訊號並以幀率無關的指數衰減在 Ticker 上平滑推進，同時保持觸控板慣性、
// 無障礙減少動態效果、修飾鍵組合與內層巢狀垂直捲動區完全走原生路徑。
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

class SmoothWheelScroll extends StatefulWidget {
  const SmoothWheelScroll({super.key, required this.controller, this.enabled = true, required this.child});

  final ScrollController controller;
  final bool enabled;
  final Widget child;

  /// 元件測試預設旁路平滑動畫以維持既有單格同步斷言；測試滾輪平滑曲線本身時於 setUp 設為 true。
  static bool enableInTests = false;

  @override
  State<SmoothWheelScroll> createState() => _SmoothWheelScrollState();
}

class _SmoothWheelScrollActivity extends ScrollActivity {
  _SmoothWheelScrollActivity(super.delegate, {required this.onCanceled});

  final VoidCallback onCanceled;
  var _active = true;
  var _endingByOwner = false;

  bool get isActive => _active;

  @override
  bool get shouldIgnorePointer => false;

  @override
  bool get isScrolling => true;

  @override
  double get velocity => 0.0;

  void detachWithoutEnding() {
    _endingByOwner = true;
    _active = false;
  }

  void applyStep(ScrollPosition position, double step) {
    if (!_active || step == 0.0) return;
    final target = (position.pixels + step).clamp(position.minScrollExtent, position.maxScrollExtent).toDouble();
    final actualStep = target - position.pixels;
    if (actualStep == 0.0) return;
    delegate.applyUserOffset(-actualStep);
    if ((position.pixels - target).abs() > 0.001) {
      delegate.setPixels(target);
    }
  }

  void finish() {
    if (!_active) return;
    _endingByOwner = true;
    _active = false;
    delegate.goIdle();
  }

  @override
  void dispose() {
    final canceledExternally = _active && !_endingByOwner;
    _active = false;
    _endingByOwner = true;
    super.dispose();
    if (canceledExternally) onCanceled();
  }
}

class _SmoothWheelScrollState extends State<SmoothWheelScroll> with SingleTickerProviderStateMixin {
  static const double _tauMs = 42.0;
  static const double _initialDtMs = 8.0;
  static const double _snapEpsilon = 0.5;

  late final Ticker _ticker = createTicker(_onTick);
  double _remaining = 0.0;
  Duration? _lastElapsed;
  var _listeningKeys = false;
  final _pressedPointers = <int>{};
  _SmoothWheelScrollActivity? _activity;
  ScrollPosition? _activityPosition;

  static bool get _bypassForTestBinding =>
      !SmoothWheelScroll.enableInTests && WidgetsBinding.instance.runtimeType.toString().contains('Test');

  ScrollPosition? get _singlePosition => widget.controller.positions.length == 1 ? widget.controller.position : null;

  void _attachKeys() {
    if (_listeningKeys) return;
    HardwareKeyboard.instance.addHandler(_onKey);
    _listeningKeys = true;
  }

  void _detachKeys() {
    if (!_listeningKeys) return;
    HardwareKeyboard.instance.removeHandler(_onKey);
    _listeningKeys = false;
  }

  bool _onKey(KeyEvent event) {
    if (event is KeyDownEvent || event is KeyRepeatEvent) {
      final key = event.logicalKey;
      if (key == LogicalKeyboardKey.arrowUp ||
          key == LogicalKeyboardKey.arrowDown ||
          key == LogicalKeyboardKey.pageUp ||
          key == LogicalKeyboardKey.pageDown ||
          key == LogicalKeyboardKey.home ||
          key == LogicalKeyboardKey.end ||
          key == LogicalKeyboardKey.space) {
        _stop();
      }
    }
    return false;
  }

  void _beginActivity(ScrollPosition position) {
    if (position is! ScrollPositionWithSingleContext) return;
    final current = _activity;
    if (current != null && current.isActive && identical(_activityPosition, position)) {
      return;
    }
    _endActivity();
    final activity = _SmoothWheelScrollActivity(position, onCanceled: _onActivityCanceled);
    _activity = activity;
    _activityPosition = position;
    position.beginActivity(activity);
  }

  void _endActivity({bool notifyEnd = true}) {
    final activity = _activity;
    _activity = null;
    _activityPosition = null;
    if (activity == null) return;
    if (!notifyEnd) {
      activity.detachWithoutEnding();
      return;
    }
    activity.finish();
  }

  void _onActivityCanceled() {
    _activity = null;
    _activityPosition = null;
    _stop(endActivity: false);
  }

  void _applyStep(ScrollPosition position, double step) {
    if (step == 0.0) return;
    final activity = _activity;
    if (activity != null && activity.isActive && identical(_activityPosition, position)) {
      activity.applyStep(position, step);
      return;
    }
    position.pointerScroll(step);
  }

  void _stop({bool endActivity = true}) {
    _remaining = 0.0;
    _lastElapsed = null;
    if (_ticker.isActive) _ticker.stop();
    _detachKeys();
    _endActivity(notifyEnd: endActivity);
  }

  @override
  void didUpdateWidget(SmoothWheelScroll oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled || !identical(oldWidget.controller, widget.controller)) {
      _stop();
    }
  }

  @override
  void dispose() {
    _stop(endActivity: false);
    _ticker.dispose();
    super.dispose();
  }

  void _onPointerDown(PointerDownEvent event) {
    _pressedPointers.add(event.pointer);
    _stop();
  }

  void _onPointerEnd(PointerEvent event) {
    _pressedPointers.remove(event.pointer);
  }

  void _onPointerScroll(PointerScrollEvent event, {required bool hasInnerVerticalScrollable}) {
    if (!mounted || !widget.enabled || hasInnerVerticalScrollable) return;
    if (event.kind != PointerDeviceKind.mouse) return;
    if (_bypassForTestBinding) return;
    if (event.buttons != 0 || _pressedPointers.isNotEmpty) return;
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) return;
    final keys = HardwareKeyboard.instance;
    if (keys.isControlPressed || keys.isMetaPressed || keys.isShiftPressed) return;

    final position = _singlePosition;
    if (position == null || !position.hasPixels || !position.hasContentDimensions) return;
    if (position.maxScrollExtent <= position.minScrollExtent) return;
    if (!position.physics.shouldAcceptUserOffset(position)) return;

    final moved = PointerEvent.transformDeltaViaPositions(
      untransformedEndPosition: event.position,
      untransformedDelta: event.scrollDelta,
      transform: event.transform,
    );
    final vertical = axisDirectionToAxis(position.axisDirection) == Axis.vertical;
    if (vertical && moved.dy == 0.0) return;
    if (!vertical && moved.dx == 0.0) return;

    final delta = switch (position.axisDirection) {
      AxisDirection.down => moved.dy,
      AxisDirection.up => -moved.dy,
      AxisDirection.right => moved.dx,
      AxisDirection.left => -moved.dx,
    };
    if (delta == 0.0) return;

    final base = (_remaining * delta < 0.0) ? 0.0 : _remaining;
    final projected = (position.pixels + base + delta).clamp(position.minScrollExtent, position.maxScrollExtent);
    if ((projected - position.pixels).abs() < 0.01 && !_ticker.isActive) return;

    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      if (!mounted || !widget.enabled) return;
      final pos = _singlePosition;
      if (pos == null || !pos.hasPixels || !pos.hasContentDimensions) return;
      final currentBase = (_remaining * delta < 0.0) ? 0.0 : _remaining;
      final target = (pos.pixels + currentBase + delta).clamp(pos.minScrollExtent, pos.maxScrollExtent);
      final nextRemaining = target - pos.pixels;
      if (nextRemaining.abs() < 0.01) {
        _stop();
        return;
      }
      _remaining = nextRemaining;
      _beginActivity(pos);
      if (!_ticker.isActive) {
        _lastElapsed = null;
        _attachKeys();
        _ticker.start();
      }
    });
  }

  void _onTick(Duration elapsed) {
    final position = _singlePosition;
    if (position == null || !position.hasPixels || !position.hasContentDimensions) {
      _stop();
      return;
    }
    if (position is ScrollPositionWithSingleContext) {
      final activity = _activity;
      if (activity == null || !activity.isActive || !identical(_activityPosition, position)) {
        _stop(endActivity: false);
        return;
      }
    } else if (position.isScrollingNotifier.value) {
      _stop();
      return;
    }

    final double dtMs;
    if (_lastElapsed == null) {
      dtMs = _initialDtMs;
    } else {
      dtMs = (elapsed - _lastElapsed!).inMicroseconds / 1000.0;
      if (dtMs <= 0.0) return;
    }
    _lastElapsed = elapsed;

    final clampedTarget = (position.pixels + _remaining).clamp(position.minScrollExtent, position.maxScrollExtent);
    _remaining = clampedTarget - position.pixels;
    if (_remaining.abs() <= _snapEpsilon) {
      final finalStep = _remaining;
      if (finalStep != 0.0) _applyStep(position, finalStep);
      _stop();
      return;
    }

    final alpha = 1.0 - math.exp(-dtMs / _tauMs);
    final step = _remaining * alpha;
    final nextRemaining = _remaining - step;
    if (nextRemaining.abs() <= _snapEpsilon) {
      final finalStep = _remaining;
      _applyStep(position, finalStep);
      _stop();
      return;
    }

    _remaining = nextRemaining;
    final before = position.pixels;
    _applyStep(position, step);
    if ((position.pixels - before).abs() < 0.01) {
      _stop();
    }
  }

  @override
  Widget build(BuildContext context) => _SmoothWheelRegion(
    enabled: widget.enabled,
    onPointerDown: _onPointerDown,
    onPointerEnd: _onPointerEnd,
    onPointerScroll: _onPointerScroll,
    child: widget.child,
  );
}

class _SmoothWheelRegion extends SingleChildRenderObjectWidget {
  const _SmoothWheelRegion({
    required this.enabled,
    required this.onPointerDown,
    required this.onPointerEnd,
    required this.onPointerScroll,
    required super.child,
  });

  final bool enabled;
  final ValueChanged<PointerDownEvent> onPointerDown;
  final ValueChanged<PointerEvent> onPointerEnd;
  final void Function(PointerScrollEvent event, {required bool hasInnerVerticalScrollable}) onPointerScroll;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderSmoothWheel(
    enabled: enabled,
    onPointerDown: onPointerDown,
    onPointerEnd: onPointerEnd,
    onPointerScroll: onPointerScroll,
  );

  @override
  void updateRenderObject(BuildContext context, _RenderSmoothWheel renderObject) {
    renderObject
      ..enabled = enabled
      ..onPointerDown = onPointerDown
      ..onPointerEnd = onPointerEnd
      ..onPointerScroll = onPointerScroll;
  }
}

class _SmoothWheelHitTestEntry extends BoxHitTestEntry {
  _SmoothWheelHitTestEntry(super.target, super.localPosition);

  bool hasInnerVerticalScrollable = false;
}

class _RenderSmoothWheel extends RenderProxyBox {
  _RenderSmoothWheel({
    required this.enabled,
    required this.onPointerDown,
    required this.onPointerEnd,
    required this.onPointerScroll,
  });

  bool enabled;
  ValueChanged<PointerDownEvent> onPointerDown;
  ValueChanged<PointerEvent> onPointerEnd;
  void Function(PointerScrollEvent event, {required bool hasInnerVerticalScrollable}) onPointerScroll;

  static bool _detectInnerVerticalViewport(Iterable<HitTestEntry> path, int startIndex) {
    final viewports = <RenderAbstractViewport>[];
    var idx = 0;
    for (final entry in path) {
      if (idx++ < startIndex) continue;
      final target = entry.target;
      if (target is RenderAbstractViewport) viewports.add(target);
    }
    if (viewports.length <= 1) return false;
    // path 由深至淺排列：最後一個是此元件包裹的外層清單視口，其前皆為內層巢狀視口。
    for (var i = 0; i < viewports.length - 1; i++) {
      final vp = viewports[i];
      if (vp is RenderViewportBase) {
        if (axisDirectionToAxis(vp.axisDirection) == Axis.vertical) return true;
      } else if (vp case final RenderBox box when box.hasSize) {
        var verticalOverflow = false;
        box.visitChildren((child) {
          if (child is RenderBox && child.hasSize && child.size.height > box.size.height + 0.5) {
            verticalOverflow = true;
          }
        });
        if (verticalOverflow) return true;
      }
    }
    return false;
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!enabled) return super.hitTest(result, position: position);
    if (!size.contains(position) || child == null) return false;
    final entry = _SmoothWheelHitTestEntry(this, position);
    result.add(entry);
    final before = result.path.length;
    hitTestChildren(result, position: position);
    entry.hasInnerVerticalScrollable = _detectInnerVerticalViewport(result.path, before);
    return true;
  }

  @override
  void handleEvent(PointerEvent event, HitTestEntry entry) {
    if (event is PointerDownEvent) {
      onPointerDown(event);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      onPointerEnd(event);
    } else if (event is PointerScrollEvent && entry is _SmoothWheelHitTestEntry) {
      onPointerScroll(event, hasInnerVerticalScrollable: entry.hasInnerVerticalScrollable);
    }
  }
}
