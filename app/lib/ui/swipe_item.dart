// 手機上會話列往右滑出常用動作（像 iPhone 郵件列往右滑）：置顶、标为已读／未读、隐藏。往左滑是收起會話欄（抽屜），
// 所以動作放在左邊、往右滑出來；打開時往左滑收回。滑過一半（或往右一甩）放開就停在打開的位置，點一個動作做完收回。
// 第一次打開會話欄時最上面那一列往右露一下動作再回去（`peek`），告訴你可以滑。
// 對應 web/src/SwipeItem.tsx 與 sidebarNav.css 的 .swipe-actions、.swipe-action、.nav-item.can-swipe、.nav-item.is-peek。
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:flutter/widgets.dart';

import '../theme/color_mix.dart' show colorMix;
import '../theme/theme.dart';
import 'icon.dart';

/// 動作的底色（像 iPhone 的滑動動作，淺色、深色都配白字）：品牌色、藍、灰。
enum SwipeTone { brand, info, muted }

class SwipeAction {
  const SwipeAction({required this.id, required this.label, required this.icon, required this.tone, required this.run});

  final String id;
  final String label;
  final TapIcon icon;
  final SwipeTone tone;
  final VoidCallback run;
}

/// 一個動作的寬度。
const _actionWidth = 64.0;

/// 放開時的速度超過這個（px/s）就照方向打開或收回，不看滑了多遠（網頁端是 0.4 px/ms）。
const _flick = 400.0;

class SwipeItem extends StatefulWidget {
  const SwipeItem({
    super.key,
    required this.actions,
    required this.open,
    required this.onOpen,
    required this.child,
    this.peek = false,
    this.background,
  });

  /// 沒有（選擇中、改名中）就是一般的列。
  final List<SwipeAction>? actions;
  final bool open;
  final ValueChanged<bool> onOpen;
  final Widget child;

  /// 第一次打開會話欄時往右露一下動作，告訴你可以滑（見 Sidebar；網頁端 sidebarNav.css 的 `.nav-item.is-peek`）。
  final bool peek;

  /// 列滑開時覆蓋底層動作的墊底色；未指定時沿用抽屜底色 `sidebarBg`。
  final Color? background;

  @override
  State<SwipeItem> createState() => _SwipeItemState();
}

/// 露一下的過程（`@keyframes swipe-peek`，1.5 秒、每一段 --ease）：前 30% 往右移到 56，停到 60%，再回到原位。
double peekOffset(double t) {
  if (t <= 0.3) return 56 * tapEase.transform(t / 0.3);
  if (t <= 0.6) return 56;
  return 56 * (1 - tapEase.transform(((t - 0.6) / 0.4).clamp(0.0, 1.0)));
}

class _SwipeItemState extends State<SwipeItem> with TickerProviderStateMixin {
  // 打開、收回：TapMotion.normal、--ease。
  late final _slide = AnimationController(vsync: this, duration: TapMotion.normal);
  // 往右露一下（1.5 秒）。
  late final _peek = AnimationController(vsync: this, duration: const Duration(milliseconds: 1500));
  double _offset = 0;
  bool _dragging = false;
  bool _pastHalf = false;
  double _from = 0;
  double _to = 0;

  double get _width => (widget.actions?.length ?? 0) * _actionWidth;

  /// 露一下時多移的那一段（沒在露時是 0）。
  double get _peekShift => _peek.isAnimating ? peekOffset(_peek.value) : 0;

  @override
  void initState() {
    super.initState();
    _offset = widget.open ? _width : 0;
    _slide.addListener(() => setState(() => _offset = _from + (_to - _from) * tapEase.transform(_slide.value)));
    _peek.addListener(() => setState(() {}));
    if (widget.peek) WidgetsBinding.instance.addPostFrameCallback((_) => _startPeek());
  }

  @override
  void didUpdateWidget(SwipeItem old) {
    super.didUpdateWidget(old);
    if (old.open != widget.open && !_dragging) {
      _stopPeek();
      _animateTo(widget.open ? _width : 0);
    }
    if (widget.peek && !old.peek) _startPeek();
  }

  @override
  void dispose() {
    _slide.dispose();
    _peek.dispose();
    super.dispose();
  }

  /// 收著、能滑時露一下；系統要求減少動態效果時不露（`prefers-reduced-motion`）。
  void _startPeek() {
    if (!mounted || widget.open || _dragging || _offset != 0 || (widget.actions?.isEmpty ?? true)) return;
    if (MediaQuery.disableAnimationsOf(context)) return;
    _peek.forward(from: 0);
  }

  /// 露到一半就要打開、收回或拖動：從現在看到的位置接著走。
  void _stopPeek() {
    if (!_peek.isAnimating) return;
    _offset += _peekShift;
    _peek.stop();
    _peek.value = 0;
  }

  void _animateTo(double target) {
    _from = _offset;
    _to = target;
    _slide.forward(from: 0);
  }

  void _start(DragStartDetails details) {
    _stopPeek();
    _slide.stop();
    _dragging = true;
    _pastHalf = _width > 0 && _offset > _width / 2;
  }

  void _update(DragUpdateDetails details) {
    final limit = _width;
    var next = _offset + details.delta.dx;
    // 收著時只接往右滑；拉過頭有阻力。
    if (next < 0) next = 0;
    if (next > limit) next = limit + (next - limit) * 0.3;
    final pastHalf = limit > 0 && next > limit / 2;
    if (pastHalf != _pastHalf) {
      _pastHalf = pastHalf;
      HapticFeedback.selectionClick();
    }
    setState(() => _offset = next);
  }

  void _end(DragEndDetails details) {
    _dragging = false;
    final limit = _width;
    final speed = details.velocity.pixelsPerSecond.dx;
    final opened = speed > _flick
        ? true
        : speed < -_flick
        ? false
        : _offset > limit / 2;
    _animateTo(opened ? limit : 0);
    if (opened != widget.open) widget.onOpen(opened);
  }

  @override
  Widget build(BuildContext context) {
    final actions = widget.actions;
    if (actions == null || actions.isEmpty) return widget.child;
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final shift = _offset + _peekShift;
    final shown = shift > 0;
    return ClipRect(
      // 閒置未滑開時不裁切，避免切掉活躍會話卡的外圍陰影；滑開時裁切以防內容溢出抽屜。
      clipBehavior: shown ? Clip.hardEdge : Clip.none,
      // 收著時只接往右滑（往左滑交給抽屜收起會話欄）：自己判斷方向，不用水平拖曳的手勢搶走往左的滑動。
      child: RawGestureDetector(
        gestures: {
          _RightwardDrag: GestureRecognizerFactoryWithHandlers<_RightwardDrag>(
            () => _RightwardDrag(() => widget.open || _offset > 0),
            (recognizer) => recognizer
              ..onStart = _start
              ..onUpdate = _update
              ..onEnd = _end,
          ),
        },
        child: Stack(
          children: [
            if (shown)
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: _width,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm),
                  child: Row(
                    children: [
                      for (final action in actions)
                        Expanded(
                          child: Semantics(
                            button: true,
                            label: action.label,
                            excludeSemantics: true,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () {
                                widget.onOpen(false);
                                action.run();
                              },
                              child: ColoredBox(
                                // 深色模式採高對比深色階以確保白色圖示與文字對比度 > 6:1。
                                color: switch (action.tone) {
                                  SwipeTone.brand => c.brandFill,
                                  SwipeTone.info => dark ? colorMix(c.link, 0.48, const Color(0xff141413)) : c.link,
                                  SwipeTone.muted =>
                                    dark ? colorMix(c.mutedFg, 0.35, const Color(0xff1d1d1b)) : c.mutedFg,
                                },
                                child: Center(
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        TapIconView(
                                          action.icon,
                                          size: 17,
                                          color: action.tone == SwipeTone.brand ? c.brandFg : const Color(0xffffffff),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          action.label,
                                          maxLines: 1,
                                          style: TapText.sans(
                                            10.2143,
                                            weight: FontWeight.w500,
                                            letterSpacing: noSpacing,
                                            color: action.tone == SwipeTone.brand ? c.brandFg : const Color(0xffffffff),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            Transform.translate(
              offset: Offset(shift, 0),
              // 能滑的列墊底色（預設與抽屜 sidebarBg 一致），動作墊在底下，列移開才露出來。
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: widget.background ?? c.sidebarBg,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm),
                ),
                child: widget.child,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 只在往右（打開時兩個方向都接）的水平拖曳才接手：收著時往左滑留給抽屜收起會話欄，上下移動是捲清單。
class _RightwardDrag extends HorizontalDragGestureRecognizer {
  _RightwardDrag(this.isOpen);

  final bool Function() isOpen;
  Offset? _down;
  var _accepted = false;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _down = event.position;
    _accepted = false;
    super.addAllowedPointer(event);
  }

  @override
  void acceptGesture(int pointer) {
    _accepted = true;
    super.acceptGesture(pointer);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _down = null;
    _accepted = false;
    super.didStopTrackingLastPointer(pointer);
  }

  @override
  void handleEvent(PointerEvent event) {
    final down = _down;
    if (event is PointerMoveEvent && down != null && !_accepted && !isOpen()) {
      final dx = event.position.dx - down.dx;
      final dy = event.position.dy - down.dy;
      // 移過 8px 門檻再判方向以避開觸屏微抖；需明顯往右（dx > |dy| * 1.25）才接手，其餘讓給抽屜與清單捲動。
      if (dx.abs() >= 8 || dy.abs() >= 8) {
        if (dx <= 0 || dx <= dy.abs() * 1.25) {
          resolve(GestureDisposition.rejected);
          return;
        }
      }
    }
    super.handleEvent(event);
  }
}
