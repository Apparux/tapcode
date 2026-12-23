// Android 左右側欄手勢排除區與正文橫滑協調元件：
// - 僅於原生 Android 手機版且當前路由位於最頂層（ModalRoute.isCurrentOf(context)）時，向 `tap-code/gesture-exclusion`
//   同步左右 200dp 實體像素排除矩形；抽屜打開、推入二級頁／右側欄／對話框或元件卸載時立即送空清單釋放，恢復系統全高邊緣返回。
// - 透過 InheritedWidget（[AndroidGestureExclusionScope]）向子樹的 [TapDrawer] 與 [SessionScreen] 暴露當前已排除的貼邊縱向區間
//   與正文橫滑開關，使貼邊起滑（dx=0 / dx=width）與正文任意位置橫滑皆可拉出左右側欄。
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../logic/android_gesture_exclusion.dart';
import 'platform.dart' show isWebApp;

class AndroidGestureExclusionChannel {
  AndroidGestureExclusionChannel._();

  static const MethodChannel _channel = MethodChannel('tap-code/gesture-exclusion');
  static List<PhysicalIntRect>? _lastSent;

  static bool get _supported => !isWebApp && defaultTargetPlatform == TargetPlatform.android;

  /// 測試重置去重快取，確保每個測試獨立觀測首次通道呼叫。
  @visibleForTesting
  static void debugReset() {
    _lastSent = null;
  }

  static void sync(List<PhysicalIntRect> rects) {
    if (!_supported) {
      _lastSent = null;
      return;
    }
    final prev = _lastSent;
    if (prev != null && listEquals(prev, rects)) return;
    _lastSent = List<PhysicalIntRect>.unmodifiable(rects);
    unawaited(_send(rects));
  }

  static Future<void> _send(List<PhysicalIntRect> rects) async {
    try {
      await _channel.invokeMethod<void>('setRects', [for (final r in rects) r.toJson()]);
    } on MissingPluginException {
      // 單元／元件測試未掛載原生實作時靜默略過。
    } on PlatformException {
      // 個別 ROM 拒絕呼叫時不中斷介面運作。
    }
  }
}

class AndroidGestureExclusionScope extends InheritedWidget {
  const AndroidGestureExclusionScope({
    super.key,
    required this.plan,
    required this.bodySwipeEnabled,
    required super.child,
  });

  final AndroidSidebarExclusionPlan plan;
  final bool bodySwipeEnabled;

  static AndroidGestureExclusionScope? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AndroidGestureExclusionScope>();

  /// [globalY]（`PointerEvent.position.dy`）處是否已排除左側系統返回手勢，可從螢幕最左緣 `dx=0` 起滑拉出左抽屜。
  static bool allowsLeftBezelAt(BuildContext context, double globalY) =>
      maybeOf(context)?.plan.allowsLeftBezelAt(globalY) ?? false;

  /// [globalY]（`PointerEvent.position.dy`）處是否已排除右側系統返回手勢，可從螢幕最右緣 `dx=width` 起滑拉出右側欄。
  static bool allowsRightBezelAt(BuildContext context, double globalY) =>
      maybeOf(context)?.plan.allowsRightBezelAt(globalY) ?? false;

  /// 是否允許在會話正文區任意位置橫滑拉出右側欄。
  static bool bodySwipeEnabledOf(BuildContext context) => maybeOf(context)?.bodySwipeEnabled ?? false;

  @override
  bool updateShouldNotify(AndroidGestureExclusionScope oldWidget) =>
      oldWidget.plan != plan || oldWidget.bodySwipeEnabled != bodySwipeEnabled;
}

class AndroidSidebarGestureExclusion extends StatefulWidget {
  const AndroidSidebarGestureExclusion({
    super.key,
    required this.excludeLeft,
    required this.excludeRight,
    this.allowBodySwipe = false,
    required this.child,
  });

  final bool excludeLeft;
  final bool excludeRight;
  final bool allowBodySwipe;
  final Widget child;

  @override
  State<AndroidSidebarGestureExclusion> createState() => _AndroidSidebarGestureExclusionState();
}

class _AndroidSidebarGestureExclusionState extends State<AndroidSidebarGestureExclusion> {
  var _sentNonEmpty = false;

  bool get _activeOnPlatform => !isWebApp && defaultTargetPlatform == TargetPlatform.android;

  void _scheduleSync(List<PhysicalIntRect> rects) {
    if (!_activeOnPlatform) {
      if (_sentNonEmpty) {
        _sentNonEmpty = false;
        AndroidGestureExclusionChannel.sync(const []);
      }
      return;
    }
    _sentNonEmpty = rects.isNotEmpty;
    AndroidGestureExclusionChannel.sync(rects);
  }

  @override
  void dispose() {
    if (_sentNonEmpty) {
      _sentNonEmpty = false;
      AndroidGestureExclusionChannel.sync(const []);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 訂閱視窗尺寸、鍵盤與手勢邊距變更，並訂閱當前路由是否仍在最頂層（推入右側欄、設定、彈窗時自動變為 false）。
    MediaQuery.sizeOf(context);
    MediaQuery.viewInsetsOf(context);
    MediaQuery.viewPaddingOf(context);
    MediaQuery.systemGestureInsetsOf(context);
    final isCurrentRoute = ModalRoute.isCurrentOf(context) ?? true;

    final plan = (!_activeOnPlatform || !isCurrentRoute)
        ? AndroidSidebarExclusionPlan.empty
        : () {
            final view = View.of(context);
            return computeAndroidSidebarExclusion(
              physicalSize: view.physicalSize,
              devicePixelRatio: view.devicePixelRatio,
              gestureLeftPx: view.systemGestureInsets.left,
              gestureRightPx: view.systemGestureInsets.right,
              paddingTopPx: view.viewPadding.top,
              paddingBottomPx: view.viewPadding.bottom,
              keyboardBottomPx: view.viewInsets.bottom,
              excludeLeft: widget.excludeLeft,
              excludeRight: widget.excludeRight,
            );
          }();

    _scheduleSync(plan.rectsPx);

    return AndroidGestureExclusionScope(
      plan: plan,
      bodySwipeEnabled: _activeOnPlatform && isCurrentRoute && widget.allowBodySwipe,
      child: widget.child,
    );
  }
}
