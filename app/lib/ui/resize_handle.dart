// 拖動調整寬度、高度的把手（web/src/ResizeHandle.tsx、ShellDock.tsx 的 .shell-dock-handle 與 styles.css 的 .resize-handle）：
// 拖動調整、雙擊恢復預設、鍵盤方向鍵每次 16（CSS 像素）。滑鼠移上去、拖動中、用鍵盤聚焦時，靠邊那一條 2 寬的線變成
// --brand-fill（停 120 毫秒才變、150 毫秒漸變：游標只是經過時不閃）。整個把手的大小與位置由外面決定（左右側欄 7 寬、
// 對話下面的終端 8 高）；只有電腦版有，拖動的手勢不進語意樹，語意改以可加減的值呈現。
import 'dart:async';

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';

/// 那一條線在把手的哪一邊：左側欄的右緣（[right]）、右側欄的左緣（[left]）、上下拖的把手離上緣 3（[top]）；右側欄卡片左邊
/// 那 8 的空隙裡、離左邊 3（[gutter]，拖的時候卡片的邊就是指示，線不亮）。
enum ResizeBar { left, right, top, gutter }

class ResizeHandle extends StatefulWidget {
  const ResizeHandle({
    super.key,
    required this.label,
    required this.bar,
    required this.value,
    required this.onDrag,
    this.onStart,
    this.onEnd,
    this.onReset,
    this.onStep,
    this.px = 1,
  });

  /// 無障礙名稱（「调整会话栏宽度」）。
  final String label;
  final ResizeBar bar;

  /// 現在的寬度或高度（CSS 像素，語意的值）。
  final double value;

  /// 拖動：手指移了多少（邏輯像素，左右拖是 x、上下拖是 y）。
  final ValueChanged<double> onDrag;
  final VoidCallback? onStart;

  /// 放手或取消。
  final VoidCallback? onEnd;

  /// 雙擊：恢復預設。
  final VoidCallback? onReset;

  /// 方向鍵：1 是變大、-1 是變小（左右拖的是 → ←，右側欄反過來由外面換；上下拖的是 ↑ ↓）。
  final ValueChanged<int>? onStep;

  /// 網頁端的固定 CSS 像素換成這裡的（電腦上是 desktopPx）。
  final double px;

  @override
  State<ResizeHandle> createState() => _ResizeHandleState();
}

class _ResizeHandleState extends State<ResizeHandle> {
  var _hover = false;
  var _dragging = false;
  var _focused = false;
  var _lit = false;
  Timer? _delay;

  bool get _rows => widget.bar == ResizeBar.top;

  void _update() {
    final want =
        (_hover && !(_dragging && widget.bar == ResizeBar.gutter)) ||
        (_dragging && widget.bar != ResizeBar.gutter) ||
        (_focused && FocusManager.instance.highlightMode == FocusHighlightMode.traditional);
    if (want == _lit) {
      _delay?.cancel();
      return;
    }
    _delay?.cancel();
    _delay = Timer(const Duration(milliseconds: 120), () {
      if (mounted) setState(() => _lit = want);
    });
  }

  @override
  void dispose() {
    _delay?.cancel();
    super.dispose();
  }

  void _start() {
    _dragging = true;
    _update();
    widget.onStart?.call();
  }

  void _end() {
    if (!_dragging) return;
    _dragging = false;
    _update();
    widget.onEnd?.call();
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    final step = widget.onStep;
    if (step == null || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final grow = _rows ? LogicalKeyboardKey.arrowUp : LogicalKeyboardKey.arrowRight;
    final shrink = _rows ? LogicalKeyboardKey.arrowDown : LogicalKeyboardKey.arrowLeft;
    if (key == grow) {
      step(1);
      return KeyEventResult.handled;
    }
    if (key == shrink) {
      step(-1);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = widget.px;
    final line = AnimatedContainer(duration: TapMotion.fast, color: _lit ? c.brandFill : const Color(0x00000000));
    final bar = switch (widget.bar) {
      ResizeBar.left => Positioned(left: 0, top: 0, bottom: 0, width: 2 * px, child: line),
      ResizeBar.gutter => Positioned(left: 3 * px, top: 0, bottom: 0, width: 2 * px, child: line),
      ResizeBar.right => Positioned(right: 0, top: 0, bottom: 0, width: 2 * px, child: line),
      ResizeBar.top => Positioned(left: 0, right: 0, top: 3 * px, height: 2 * px, child: line),
    };
    final step = widget.onStep;
    return Semantics(
      label: widget.label,
      value: '${widget.value.round()}',
      increasedValue: step == null ? null : '${(widget.value + 16).round()}',
      decreasedValue: step == null ? null : '${(widget.value - 16).round()}',
      onIncrease: step == null ? null : () => step(1),
      onDecrease: step == null ? null : () => step(-1),
      child: Focus(
        onKeyEvent: _key,
        onFocusChange: (focused) {
          _focused = focused;
          _update();
        },
        child: MouseRegion(
          cursor: _rows ? SystemMouseCursors.resizeRow : SystemMouseCursors.resizeColumn,
          onEnter: (_) {
            _hover = true;
            _update();
          },
          onExit: (_) {
            _hover = false;
            _update();
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            // 從按下的那一刻算起：不然開始拖動前移動的那一小段（約 8）不算進去。
            dragStartBehavior: DragStartBehavior.down,
            onHorizontalDragStart: _rows ? null : (_) => _start(),
            onHorizontalDragUpdate: _rows ? null : (details) => widget.onDrag(details.delta.dx),
            onHorizontalDragEnd: _rows ? null : (_) => _end(),
            onHorizontalDragCancel: _rows ? null : _end,
            onVerticalDragStart: _rows ? (_) => _start() : null,
            onVerticalDragUpdate: _rows ? (details) => widget.onDrag(details.delta.dy) : null,
            onVerticalDragEnd: _rows ? (_) => _end() : null,
            onVerticalDragCancel: _rows ? _end : null,
            onDoubleTap: widget.onReset,
            child: Stack(
              children: [
                const Positioned.fill(child: SizedBox.shrink()),
                bar,
              ],
            ),
          ),
        ),
      ),
    );
  }
}
