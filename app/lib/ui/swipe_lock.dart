// 一次手勢只走一個方向（iOS 原生的感覺）。手機上自己看原始指標判斷方向的橫向手勢共用：往右滑返回、收起（推入的一頁
// ui/page_sheet.dart、右側欄 pages/session/inspector.dart，都用這裡的 [PanelSwipeBack]）、從左緣拉出會話欄（ui/drawer.dart）、
// 從右緣拉出右側欄（pages/session/session_screen.dart）。
// - 按下時在手勢競技場（gesture arena）佔一個位子（[SwipeLock.down]）。原始指標的 Listener 不在競技場裡：以前判定為橫向之後，
//   手指下的捲動區照樣在移過 touch slop（18）時接手，導致手機橫向返回滑動時頁面同時上下捲動。
// - 判定為橫向時宣告勝出（[SwipeLock.claim]）：同一根手指的其他手勢全部退出，捲動區不再上下捲、放手也沒有慣性，長按、點擊、
//   選字、橫向捲動區也不再接手。方向的門檻照舊（移出 10 才判斷，比捲動的 18 早），直向捲動不會因此變得難啟動。
// - 判定為直向、放手、第二根手指碰到時退出（[SwipeLock.release]），捲動照常；之後橫向的滑動不再啟動。
// - 別的手勢先接手了（長按之後拖動、拖著選字）：這一劃不滑。手指下是平台的畫面（網頁框，SwipeYield 的 native）時，它一按下就
//   接手、競技場管不到，滑動照舊跟著手指。
// 本來就是競技場裡的辨識器的橫向手勢（標題左右滑 pages/session/swipe_title.dart、會話欄打開時往左推回 ui/drawer.dart 的水平
// 拖曳、會話列往右滑出動作 ui/swipe_item.dart）勝出時其他手勢一樣退出，不用這個。
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:flutter/widgets.dart';

import 'panel_motion.dart';
import 'swipe_yield.dart';

class _SwallowPointer implements GestureArenaMember {
  const _SwallowPointer();
  static const instance = _SwallowPointer();

  @override
  void acceptGesture(int pointer) {}

  @override
  void rejectGesture(int pointer) {}
}

/// 一根手指的橫向滑動在手勢競技場裡的位子。
class SwipeLock implements GestureArenaMember {
  GestureArenaEntry? _entry;
  int? _pointer;
  var _lost = false;
  var _claimed = false;

  /// 按下：在 [event] 這根手指的競技場佔位子。要在 Listener 的 onPointerDown 裡呼叫（這時競技場還沒關上）。
  void down(PointerDownEvent event) {
    release();
    _pointer = event.pointer;
    _lost = false;
    _claimed = false;
    _entry = GestureBinding.instance.gestureArena.add(event.pointer, this);
  }

  /// 判定為橫向：宣告勝出，捲動區、長按、點擊這些同一根手指的手勢退出。別的手勢已經先接手時回 false（這一劃不要滑）；
  /// 手指下是平台的畫面時照舊回 true。
  bool claim() {
    final pointer = _pointer;
    if (pointer == null) return false;
    if (_claimed) return true;
    if (_lost) return SwipeYield.nativeAt(pointer);
    _claimed = true;
    _entry?.resolve(GestureDisposition.accepted);
    return true;
  }

  /// 判定為直向、放手、取消：退出，不擋別的手勢（還沒勝出時才有作用）。放手時在 Listener 的 onPointerUp 裡呼叫，比競技場
  /// 清場早：清場時只剩裡面的手勢，點擊照常由它們決定。
  void release() {
    final entry = _entry;
    _entry = null;
    _pointer = null;
    _claimed = false;
    entry?.resolve(GestureDisposition.rejected);
  }

  @override
  void acceptGesture(int pointer) {}

  @override
  void rejectGesture(int pointer) {
    if (pointer == _pointer) _lost = true;
  }
}

/// 整頁往右拖返回或收起（手機上推入的一頁、右側欄那一頁；web/src/Sheet.tsx 的觸控手勢）：橫著拖超過 10 才算，先上下移
/// 的是捲動；判定為橫向時用 [SwipeLock] 鎖住方向，頁面裡的捲動區不再上下捲。放手時拖過三分之一寬或近期速度超過
/// 0.4 px/ms 就收起，不然彈回；頁面用 PopScope 擋住返回時先彈回，再交給頁面處理（[PanelGestureRoute.settleSwipe]）。
/// 只認一根手指（還沒開始拖就有第二根手指碰到的是雙指縮放這類）；手指下的內容要自己處理的讓給內容（[SwipeYield]：框裡
/// 還能往左捲的網頁、圖表；[ScrollBack]：往左捲過的程式碼、表格、圖片列）。
class PanelSwipeBack extends StatefulWidget {
  const PanelSwipeBack({
    super.key,
    required this.route,
    required this.child,
    this.canSwipe,
    this.edgeOnly = false,
    this.edgeWidth = 24.0,
    this.onInterceptSwipe,
  });

  final PanelGestureRoute<dynamic> route;
  final Widget child;

  /// 回傳 false 時禁止拖出整頁（例如正處於二級子視圖）；若同時提供 [onInterceptSwipe]，右滑將改走攔截回呼。
  final bool Function()? canSwipe;

  /// 為 true 時僅從左緣 [edgeWidth] 像素內按下才觸發右滑手勢。
  final bool edgeOnly;

  /// [edgeOnly] 為 true 時的左緣觸發寬度（預設 24px）。
  final double edgeWidth;

  /// 當 [canSwipe] 回傳 false 或 `route.popDisposition == RoutePopDisposition.doNotPop` 時，
  /// 右滑達門檻直接呼叫此回呼（例如只彈出 Inspector 的二級子視圖），不再將整頁拖出再彈回。
  final VoidCallback? onInterceptSwipe;

  @override
  State<PanelSwipeBack> createState() => _PanelSwipeBackState();
}

class _PanelSwipeBackState extends State<PanelSwipeBack> {
  final _lock = SwipeLock();
  final _scrolls = ScrollBack();
  Offset? _start;
  var _active = false;
  var _intercepting = false;
  var _interceptDx = 0.0;
  var _touch = false;
  VelocityTracker? _velocity;
  Duration? _lastMoveAt;
  double _initial = 1;

  /// 跟著哪一根手指。只跟第一根：拖到一半又有手指碰到畫面（握著手機的另一隻手）時不重新開始，不然導覽器的
  /// 「手勢進行中」沒有結束，會導致退出頁面後整個畫面無法點擊。
  int? _pointer;

  @override
  void dispose() {
    // 拖到一半頁面被拿掉：退出競技場。「手勢進行中」與放手後的回彈由 route 保管。
    _lock.release();
    super.dispose();
  }

  void _down(PointerDownEvent event) {
    if (_pointer != null) {
      // 還沒開始拖就有第二根手指碰到：是雙指縮放（框裡的網頁、PDF）這類，這一劃不收起。
      // 已經在拖的照舊跟著第一根，並吃掉第二根手指的競技場，避免滑退途中另一隻手誤觸頁面內的按鈕推入新頁。
      if (_active) {
        GestureBinding.instance.gestureArena
            .add(event.pointer, _SwallowPointer.instance)
            .resolve(GestureDisposition.accepted);
      } else {
        _start = null;
        _intercepting = false;
        _lock.release();
      }
      return;
    }
    if (widget.edgeOnly && event.localPosition.dx > widget.edgeWidth) return;
    final allowPanel = widget.canSwipe?.call() ?? true;
    final intercept =
        widget.onInterceptSwipe != null && (!allowPanel || widget.route.popDisposition == RoutePopDisposition.doNotPop);
    if (!allowPanel && !intercept) return;
    // 手指下的內容自己要這一劃（框裡的網頁捲到右邊、捲過的程式碼還能往左捲、圖表）。
    if (SwipeYield.claimed(event.pointer) || _scrolls.under(event.position, event.viewId, context.findRenderObject())) {
      return;
    }
    _pointer = event.pointer;
    _start = event.position;
    _active = false;
    _intercepting = intercept;
    _interceptDx = 0;
    _touch = event.kind == PointerDeviceKind.touch || event.kind == PointerDeviceKind.stylus;
    _velocity = VelocityTracker.withKind(event.kind)..addPosition(event.timeStamp, event.position);
    _lastMoveAt = event.timeStamp;
    _lock.down(event);
  }

  void _move(PointerMoveEvent event) {
    final start = _start;
    if (start == null || event.pointer != _pointer) return;
    _velocity?.addPosition(event.timeStamp, event.position);
    _lastMoveAt = event.timeStamp;
    final dx = event.position.dx - start.dx;
    final dy = event.position.dy - start.dy;
    if (!_active) {
      // 先往上下移的是捲動，不是收起：退出競技場，交給捲動。
      if (dy.abs() > 10 && dy.abs() > dx.abs()) {
        _start = null;
        _intercepting = false;
        _lock.release();
        return;
      }
      if (dx < 10) return;
      // 別的手勢先接手了（長按之後拖動、拖著選字）：這一劃不收起。
      if (!_lock.claim()) {
        _start = null;
        _intercepting = false;
        return;
      }
      _active = true;
      if (!_intercepting) {
        _initial = widget.route.panelShown;
        widget.route.beginPanelGesture();
      }
    }
    if (_intercepting) {
      _interceptDx = dx;
      return;
    }
    final width = context.size!.width;
    widget.route.dragPanel(_initial - math.max(0, dx) / width, extent: width);
  }

  void _end(PointerEvent event, {bool cancel = false}) {
    if (event.pointer != _pointer) return;
    _lock.release();
    final active = _active;
    final intercepting = _intercepting;
    final interceptDx = _interceptDx;
    final touch = _touch;
    final tracker = _velocity;
    final speed = tracker == null
        ? 0.0
        : panelReleaseVelocity(tracker, releasedAt: event.timeStamp, lastMoveAt: _lastMoveAt ?? event.timeStamp);
    _velocity = null;
    _lastMoveAt = null;
    _pointer = null;
    _start = null;
    _active = false;
    _intercepting = false;
    _interceptDx = 0;
    _touch = false;
    if (!active) return;
    if (intercepting) {
      if (!cancel && (speed >= 400 || interceptDx >= 48)) {
        if (touch) HapticFeedback.selectionClick();
        widget.onInterceptSwipe?.call();
      }
      return;
    }
    final width = context.size!.width;
    final close = !cancel && (speed.abs() >= 400 ? speed > 0 : (widget.route.animation?.value ?? 1) < 2 / 3);
    widget.route.settleSwipe(close: close, velocity: cancel ? 0 : -speed / width, extent: width);
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: _down,
    onPointerMove: _move,
    onPointerUp: _end,
    onPointerCancel: (event) => _end(event, cancel: true),
    child: NotificationListener<Notification>(onNotification: _scrolls.note, child: widget.child),
  );
}
