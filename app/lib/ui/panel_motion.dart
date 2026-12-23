// 手勢用線性位置接上彈簧，避免拖動時再套一次進場曲線。彈簧取自 Flutter 官方 Cupertino route 的 CASpringAnimation 參數。
import 'package:flutter/physics.dart';
import 'package:flutter/gestures.dart' show VelocityTracker;
import 'package:flutter/widgets.dart';

import '../theme/theme.dart' show tapEase;

const panelSpring = SpringDescription(mass: 1, stiffness: 522.35, damping: 45.7099552);

/// 放手沒有位移，不把它當成新的速度樣本；重複座標會讓二次擬合把停頓推算成反向甩動。
/// 停住超過一小段時間就不保留慣性，與框架的停止取樣時間窗一致。
double panelReleaseVelocity(VelocityTracker tracker, {required Duration releasedAt, required Duration lastMoveAt}) =>
    releasedAt - lastMoveAt > const Duration(milliseconds: 100) ? 0 : tracker.getVelocity().pixelsPerSecond.dx;

SpringSimulation panelSimulation({
  required double start,
  required double end,
  double velocity = 0,
  double extent = 400,
}) => SpringSimulation(
  panelSpring,
  start,
  end,
  velocity,
  tolerance: Tolerance(distance: 1 / extent.clamp(1, double.infinity), velocity: 0.03),
);

/// 使用者手勢與回彈全程保持線性；直到彈簧落定才通知 Navigator 結束手勢，避免曲線在途中切換。
mixin PanelGestureRoute<T> on PageRoute<T> {
  bool _panelLinear = false;
  bool _panelSettling = false;
  NavigatorState? _gestureNavigator;
  double? _exitVelocity;
  double _panelExtent = 400;

  double? get panelEntranceStart => null;
  double get panelEntranceVelocity => 0;
  double get panelEntranceExtent => 400;
  bool get panelLinearMotion => _panelLinear;
  double get panelShown => _panelLinear
      ? (animation?.value ?? 1)
      : (animation?.status == AnimationStatus.reverse ? Curves.easeIn : tapEase).transform(animation?.value ?? 1);

  void beginPanelGesture() {
    final shown = panelShown;
    _panelSettling = false;
    controller?.removeStatusListener(_panelStatus);
    controller?.stop();
    if (!_panelLinear) {
      _panelLinear = true;
      controller?.value = shown;
      changedInternalState();
    }
    if (_gestureNavigator == null) {
      _gestureNavigator = navigator;
      _gestureNavigator?.didStartUserGesture();
    }
  }

  void dragPanel(double shown, {required double extent}) {
    _panelExtent = extent;
    controller?.value = shown.clamp(0.0, 1.0);
  }

  void settlePanel({required bool close, required double velocity, required double extent}) {
    final control = controller;
    if (control == null) {
      _finishPanelGesture();
      return;
    }
    _panelExtent = extent;
    _panelSettling = true;
    control.removeStatusListener(_panelStatus);
    control.addStatusListener(_panelStatus);
    if (close && isCurrent) {
      _exitVelocity = velocity;
      navigator?.pop();
    } else {
      control.animateWith(panelSimulation(start: control.value, end: 1, velocity: velocity, extent: extent));
    }
    if (!control.isAnimating) _finishPanelGesture();
  }

  /// 往右滑放手（ui/swipe_lock.dart 的 PanelSwipeBack）：頁面用 PopScope 擋住返回時（還有沒保存的更改）先回彈，再交給
  /// 頁面處理。
  void settleSwipe({required bool close, required double velocity, required double extent}) {
    final blocked = close && popDisposition == RoutePopDisposition.doNotPop;
    settlePanel(close: close && !blocked, velocity: velocity, extent: extent);
    if (blocked) onPopInvokedWithResult(false, null);
  }

  @override
  Simulation? createSimulation({required bool forward}) {
    if (forward && panelEntranceStart != null) {
      _panelLinear = true;
      _panelSettling = true;
      _panelExtent = panelEntranceExtent;
      controller?.addStatusListener(_panelStatus);
      return panelSimulation(
        start: controller?.value ?? panelEntranceStart!,
        end: 1,
        velocity: panelEntranceVelocity,
        extent: _panelExtent,
      );
    }
    final exit = _exitVelocity;
    if (!forward && exit != null) {
      _exitVelocity = null;
      return panelSimulation(start: controller?.value ?? 1, end: 0, velocity: exit, extent: _panelExtent);
    }
    return super.createSimulation(forward: forward);
  }

  void _panelStatus(AnimationStatus status) {
    if (_panelSettling && (status == AnimationStatus.completed || status == AnimationStatus.dismissed)) {
      _finishPanelGesture();
    }
  }

  void _finishPanelGesture() {
    controller?.removeStatusListener(_panelStatus);
    _panelSettling = false;
    _panelLinear = false;
    final owner = _gestureNavigator;
    _gestureNavigator = null;
    owner?.didStopUserGesture();
    changedInternalState();
  }

  @override
  void dispose() {
    controller?.removeStatusListener(_panelStatus);
    final owner = _gestureNavigator;
    _gestureNavigator = null;
    owner?.didStopUserGesture();
    super.dispose();
  }
}
