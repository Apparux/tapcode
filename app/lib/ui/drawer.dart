// 手機上的會話欄抽屜：從左邊滑出、後面一層遮罩，點遮罩收起。對應 web/src/styles.css 的 `.sidebar.is-drawer`
// （寬 min(86vw, 340px)、--dur-panel 280 毫秒、--ease）與 `.scrim`（淡入 220 毫秒），以及 web/src/App.tsx 的兩個手勢：
// - 收著時從螢幕左緣（24 以內，web/src/edgeSwipe.ts 的 EDGE）往右拉出來；
// - 打開時往左推回去。
// 都跟著手指走，拉過三分之一或快速一甩（0.4 px/ms）就打開／收起，不然彈回。網頁端放開後交回 CSS 的過場（固定
// 280 毫秒）；這裡照放開時手指的速度用物理彈簧接著走，甩得快
// 就收得快。點按鈕、點遮罩照舊是 280 毫秒的過場。
// 一次手勢只走一個方向：從左緣拉出判定為橫向之後，底下的對話、終端不再上下捲（ui/swipe_lock.dart 的 SwipeLock）；往左
// 推回是競技場裡的水平拖曳，勝出時會話欄的清單一樣不再上下捲。先上下移的是捲動，抽屜不動。
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart' show HapticFeedback, KeyEvent, KeyUpEvent, LogicalKeyboardKey;
import 'package:flutter/widgets.dart';

import '../platform/gesture_exclusion.dart' show AndroidGestureExclusionScope;
import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import 'context_menu.dart' show contextMenuOpen;
import 'float_portal.dart' show RouteBackScope;
import 'panel_motion.dart' show panelSimulation, panelReleaseVelocity;
import 'swipe_lock.dart';
import 'swipe_yield.dart';
import 'theme_part.dart';
import 'ui_scale.dart';

/// `--dur-panel`（官方 280ms，主題可以改到 600ms）：按鈕打開、收起會話欄的過場（`.sidebar.is-drawer` 的 transition）。
Duration get panelDuration => TapMotion.panel;

/// 從左緣多少以內按下才算拉出會話欄（web/src/edgeSwipe.ts 的 EDGE）。
const _edge = 24.0;

/// 放開時的速度超過這個（px/s）就照方向打開或收起，不看拉了多遠（網頁端是 0.4 px/ms）。
const _flick = 400.0;

class TapDrawer extends StatefulWidget {
  const TapDrawer({
    super.key,
    required this.open,
    required this.onClose,
    required this.panel,
    required this.child,
    this.onOpen,
    this.onDragStart,
    this.allowBodySwipe = false,
  });

  final bool open;
  final VoidCallback onClose;

  /// 從左緣拉出來打開（沒給就不接這個手勢）。
  final VoidCallback? onOpen;

  /// 開始拉動抽屜時呼叫（可用於收起外部彈層或狀態同步）。
  final VoidCallback? onDragStart;

  /// 是否允許從正文區任意位置水平向右滑動拉出抽屜（Android 手機版搭配 200dp 貼邊排除區使用）。
  final bool allowBodySwipe;

  /// 抽屜裡的東西（會話欄）。
  final Widget panel;

  /// 底下的畫面（會話）。
  final Widget child;

  /// 若位於 [TapDrawer] 的抽屜面板內，回傳抽屜此刻是否露出（已打開或正在拖曳滑出）；不在抽屜內時回傳 null。
  static bool? shownOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_TapDrawerShownScope>()?.shown;

  @override
  State<TapDrawer> createState() => _TapDrawerState();
}

class _TapDrawerShownScope extends InheritedWidget {
  const _TapDrawerShownScope({required this.shown, required super.child});

  final bool shown;

  @override
  bool updateShouldNotify(_TapDrawerShownScope oldWidget) => oldWidget.shown != shown;
}

class _TapDrawerState extends State<TapDrawer> with SingleTickerProviderStateMixin {
  /// 0 收著、1 打開。
  late final _position = AnimationController(vsync: this, value: widget.open ? 1 : 0);

  /// 手指正拉著；放開後彈簧往哪邊去（之後 open 變過來時不再另外跑一次過場）。
  var _dragging = false;
  var _touchDrag = false;
  bool? _settling;
  var _listeningEsc = false;

  final _touches = <int>{};
  int? _edgePointer;
  Offset? _edgeOrigin;
  VelocityTracker? _edgeVelocity;
  Duration _edgeMoveAt = Duration.zero;
  var _edgeAccepted = false;
  var _edgeFromBody = false;
  var _edgeInitial = 0.0;

  /// 從左緣拉出：判定為橫向時讓底下的捲動、長按退出；手指下有可回捲的橫向捲動區時禮讓。
  final _edgeLock = SwipeLock();
  final _scrolls = ScrollBack();

  @override
  void initState() {
    super.initState();
    _syncEscape();
  }

  void _syncEscape() {
    final want = widget.open;
    if (want == _listeningEsc) return;
    _listeningEsc = want;
    if (want) {
      FocusManager.instance.addLateKeyEventHandler(_escape);
    } else {
      FocusManager.instance.removeLateKeyEventHandler(_escape);
    }
  }

  /// 硬體 Esc 收起抽屜（掛在 late 階段，確保抽屜內改名、搜尋、選單等子控制項的 Esc 優先）。
  KeyEventResult _escape(KeyEvent event) {
    if (!widget.open || event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    if (mounted && ModalRoute.of(context)?.isCurrent == false) return KeyEventResult.ignored;
    widget.onClose();
    return KeyEventResult.handled;
  }

  void _edgeDown(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.touch && event.kind != PointerDeviceKind.stylus) return;
    _touches.add(event.pointer);
    if (_touches.length > 1) {
      _cancelOpening();
      return;
    }
    if (widget.open || widget.onOpen == null) return;
    final scale = UiScale.scaleOf(context);
    final gestureInsets = MediaQuery.systemGestureInsetsOf(context);
    final gestureLeft = gestureInsets.left / scale;
    final gestureRight = gestureInsets.right / scale;
    final dx = event.localPosition.dx;
    final bezelAllowed = AndroidGestureExclusionScope.allowsLeftBezelAt(context, event.position.dy);
    final inLeftEdge = bezelAllowed
        ? (dx >= 0 && dx <= gestureLeft + _edge)
        : (dx >= gestureLeft && dx <= gestureLeft + _edge);
    final totalWidth = context.size?.width ?? MediaQuery.sizeOf(context).width;
    final inBody =
        !inLeftEdge && widget.allowBodySwipe && dx > gestureLeft + _edge && dx < totalWidth - (gestureRight + 28.0);
    if (!inLeftEdge && !inBody) return;
    final box = context.findRenderObject();
    if (SwipeYield.claimed(event.pointer) ||
        _scrolls.under(event.position, event.viewId, box) ||
        (inBody && (contextMenuOpen || hitsTextInput(event.position, event.viewId, box)))) {
      return;
    }
    _edgePointer = event.pointer;
    _edgeOrigin = event.localPosition;
    _edgeInitial = _position.value;
    _edgeAccepted = false;
    _edgeFromBody = inBody;
    _edgeVelocity = VelocityTracker.withKind(event.kind)..addPosition(event.timeStamp, event.localPosition);
    _edgeMoveAt = event.timeStamp;
    _edgeLock.down(event);
  }

  void _edgeMove(PointerMoveEvent event) {
    if (event.pointer != _edgePointer) return;
    final origin = _edgeOrigin;
    if (origin == null) return;
    final delta = event.localPosition - origin;
    _edgeVelocity?.addPosition(event.timeStamp, event.localPosition);
    _edgeMoveAt = event.timeStamp;
    if (!_edgeAccepted) {
      if (SwipeYield.claimed(event.pointer)) {
        _clearOpening();
        return;
      }
      if (_edgeFromBody) {
        if ((delta.dy.abs() >= 8 && delta.dy.abs() >= delta.dx.abs()) || delta.dx < -6) {
          _clearOpening();
          return;
        }
        if (delta.dx < 14 || delta.dx <= delta.dy.abs() * 1.8) return;
      } else {
        if (delta.dy.abs() > 10 && delta.dy.abs() > delta.dx.abs() || delta.dx < -10) {
          _clearOpening();
          return;
        }
        if (delta.dx < 10) return;
      }
      // 別的手勢先接手了（長按之後拖動）：這一劃不拉出。
      if (!_edgeLock.claim()) {
        _clearOpening();
        return;
      }
      _edgeAccepted = true;
      _start(touch: true);
    }
    _position.value = (_edgeInitial + delta.dx / _width(context)).clamp(0.0, 1.0);
  }

  void _edgeUp(PointerUpEvent event) {
    _touches.remove(event.pointer);
    if (event.pointer != _edgePointer) return;
    final accepted = _edgeAccepted;
    final tracker = _edgeVelocity;
    final speed = tracker == null
        ? 0.0
        : panelReleaseVelocity(tracker, releasedAt: event.timeStamp, lastMoveAt: _edgeMoveAt);
    _clearOpening();
    if (accepted) {
      _end(
        DragEndDetails(
          primaryVelocity: speed,
          velocity: Velocity(pixelsPerSecond: Offset(speed, 0)),
        ),
        _width(context),
        opening: true,
      );
    }
  }

  void _edgeCancel(PointerCancelEvent event) {
    _touches.remove(event.pointer);
    if (event.pointer == _edgePointer) _cancelOpening();
  }

  void _clearOpening() {
    _edgeLock.release();
    _edgePointer = null;
    _edgeOrigin = null;
    _edgeVelocity = null;
    _edgeAccepted = false;
    _edgeFromBody = false;
  }

  void _cancelOpening() {
    final accepted = _edgeAccepted;
    _clearOpening();
    if (accepted) _cancelDrag();
  }

  /// 中斷手勢只回到既有狀態，不能把曾經拉過的距離當成放開確認。
  void _cancelDrag() {
    if (!_dragging) return;
    _dragging = false;
    _settle(widget.open, _width(context), 0);
  }

  @override
  void didUpdateWidget(TapDrawer old) {
    super.didUpdateWidget(old);
    if (old.open == widget.open) return;
    _syncEscape();
    if (_settling == widget.open) {
      _settling = null;
      return;
    }
    _settling = null;
    _position.animateTo(widget.open ? 1 : 0, duration: panelDuration, curve: tapEase);
  }

  @override
  void dispose() {
    if (_listeningEsc) {
      _listeningEsc = false;
      FocusManager.instance.removeLateKeyEventHandler(_escape);
    }
    _edgeLock.release();
    _position.dispose();
    super.dispose();
  }

  double _width(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width * 0.86;
    return width < 340 ? width : 340.0;
  }

  void _start({bool touch = false}) {
    if (_touches.length > 1) return;
    _dragging = true;
    _touchDrag = touch;
    _position.stop();
    FocusManager.instance.primaryFocus?.unfocus();
    widget.onDragStart?.call();
  }

  void _update(DragUpdateDetails details, double width) {
    if (!_dragging) return;
    _position.value = (_position.value + details.primaryDelta! / width).clamp(0.0, 1.0);
  }

  /// 放開：拉過三分之一或甩得夠快就到那一邊，不然彈回；從手指的速度接著走。
  void _end(DragEndDetails details, double width, {required bool opening}) {
    if (!_dragging) return;
    final touch = _touchDrag;
    _touchDrag = false;
    if (_touches.length > 1) {
      _cancelDrag();
      return;
    }
    _dragging = false;
    final speed = details.primaryVelocity ?? 0;
    // 放手前反向甩回時，以最近的方向為準，不讓先前跨過的距離把抽屜拉向另一邊。
    final open = speed.abs() >= _flick
        ? speed > 0
        : opening
        ? _position.value > 1 / 3
        : _position.value >= 2 / 3;
    _settle(open, width, speed);
    if (open != widget.open) {
      if (touch) HapticFeedback.selectionClick();
      _settling = open;
      open ? widget.onOpen?.call() : widget.onClose();
    }
  }

  void _settle(bool open, double width, double speed) {
    final target = open ? 1.0 : 0.0;
    _position
        .animateWith(panelSimulation(start: _position.value, end: target, velocity: speed / width, extent: width))
        .whenCompleteOrCancel(() {
          if (mounted && !_dragging && _position.isAnimating == false && (_position.value - target).abs() < 0.01) {
            _position.value = target;
          }
        });
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final panelWidth = _width(context);
    final open = widget.open;
    return RouteBackScope(
      active: open,
      allPlatforms: true,
      onPop: widget.onClose,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        // 開啟手勢和右側欄一樣看原始指標；子頁的水平辨識器不能在 arena 裡吃掉左緣拖曳。
        onPointerDown: _edgeDown,
        onPointerMove: _edgeMove,
        onPointerUp: _edgeUp,
        onPointerCancel: _edgeCancel,
        child: Stack(
          children: [
            // 底下的畫面：收著時從左緣往右拉出會話欄（只認按在左緣的；上下移動多的是捲動，留給畫面）。
            Positioned.fill(
              child: NotificationListener<Notification>(
                onNotification: _scrolls.note,
                child: RepaintBoundary(child: widget.child),
              ),
            ),
            // 打開時往左推回去：遮罩與抽屜上都接（抽屜裡往右滑一列是那一列的動作，見 SwipeItem）。
            Positioned.fill(
              child: AnimatedBuilder(
                animation: _position,
                builder: (context, _) {
                  final value = _position.value;
                  final shown = open || value > 0;
                  return IgnorePointer(
                    ignoring: !shown,
                    // 不進無障礙語意：拖動的手勢會讓這一層多出「左右捲動」的動作，網頁版的語意層把它當成捲動區，點擊
                    // 穿過抽屜落到底下的對話（關閉有「关闭会话列表」與抽屜裡的按鈕）。
                    child: GestureDetector(
                      excludeFromSemantics: true,
                      dragStartBehavior: DragStartBehavior.down,
                      onHorizontalDragStart: (details) => _start(
                        touch: details.kind == PointerDeviceKind.touch || details.kind == PointerDeviceKind.stylus,
                      ),
                      onHorizontalDragUpdate: (details) => _update(details, panelWidth),
                      onHorizontalDragEnd: (details) => _end(details, panelWidth, opening: false),
                      onHorizontalDragCancel: _cancelDrag,
                      child: Stack(
                        children: [
                          // 遮罩：收起時透明、點不到；跟著抽屜拉出來的程度變深。
                          Positioned.fill(
                            child: ExcludeSemantics(
                              excluding: !shown,
                              child: Opacity(
                                opacity: value.clamp(0.0, 1.0),
                                child: Semantics(
                                  label: '关闭会话列表',
                                  button: true,
                                  child: GestureDetector(
                                    onTap: widget.onClose,
                                    child: ColoredBox(color: theme.scrim),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          Positioned(
                            top: 0,
                            bottom: 0,
                            left: -panelWidth * 1.02 * (1 - value),
                            width: panelWidth,
                            child: RepaintBoundary(
                              // 主題的掛勾樣式（`[data-part="sidebar"]`，`.sidebar.is-drawer`）：底、框、陰影，與電腦側欄一致。
                              child: ThemePart(
                                part: 'sidebar',
                                effects: false,
                                builder: (context, part) {
                                  final border = Border(right: BorderSide(color: theme.colors.sidebarBorder));
                                  final shadows = value > 0 ? theme.shadows.shadowOverlay : null;
                                  final inset = value > 0 ? theme.shadows.overlayInset : const <BoxShadow>[];
                                  return DecoratedBox(
                                    decoration: PartSurface(
                                      part,
                                      paint: ThemePaints.of(context).sidebar,
                                      color: theme.colors.sidebarBg,
                                      border: border,
                                      shadows: shadows,
                                      inset: inset,
                                      current: theme.colors.fg,
                                    ).decoration(context),
                                    // 不在外層掛名稱：有名稱的容器在 iOS 上會被當成一個元素，裡面的按鈕、會話列就點不到、念不到。
                                    // 收著時不在 Tab 的順序裡，亦以 TickerMode(enabled: open) 停用抽屜內浮層的返回鍵登記；
                                    // 重新打開時抽屜先於內容登記，確保抽屜內的多選與選單永遠排在抽屜之上。
                                    child: ExcludeFocus(
                                      excluding: !shown,
                                      child: ExcludeSemantics(
                                        excluding: !shown,
                                        child: _TapDrawerShownScope(
                                          shown: shown,
                                          child: TickerMode(
                                            enabled: open,
                                            child: Semantics(
                                              container: true,
                                              explicitChildNodes: true,
                                              child: widget.panel,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
