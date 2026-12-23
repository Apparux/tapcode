// 按住時的底色：對應網頁端按鈕的 `:active`，手指與滑鼠按下去都有、放開就退；共用的文字按鈕
// （`.text-button:active`）是品牌色薄染。TapTextButton 本來就有；自己畫字的小按鈕用 [PressFill] 包住原本的點擊區，
// 排法與無障礙語意都不變。
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'form.dart' show cssPx;
import 'key_focus.dart';

/// 取代原本的 `GestureDetector(behavior: HitTestBehavior.opaque, onTap: …)`：按著時在 [child] 後面畫 [fill]（沒給時是
/// 品牌色薄染），圓角 [radius]（沒給時是文字按鈕的 7 個 CSS 像素，電腦上乘 desktopPx）。[onTap] 是 null 時按不下、
/// 不變色。按著時要換字色的（`.agents-back .text-button:active`）用 [builder]，拿到「按著沒有」。
class PressFill extends StatefulWidget {
  const PressFill({
    super.key,
    required this.onTap,
    this.child,
    this.builder,
    this.fill,
    this.radius,
    this.excludeFromSemantics = false,
  }) : assert((child == null) != (builder == null), '給 child 或 builder 其中一個');

  final VoidCallback? onTap;
  final Widget? child;
  final Widget Function(BuildContext context, bool down)? builder;
  final Color? fill;
  final double? radius;

  /// 外層已經寫好語意（名稱與點擊）時不再讓手勢多掛一層（同 GestureDetector 的 excludeFromSemantics）。
  final bool excludeFromSemantics;

  @override
  State<PressFill> createState() => _PressFillState();
}

class _PressFillState extends State<PressFill> {
  var _down = false;

  @override
  void didUpdateWidget(PressFill old) {
    super.didUpdateWidget(old);
    // 按著的期間變成按不下（送出中、確認鍵還沒好）：放開之前不再畫按著的底，之後也不留著。
    if (widget.onTap == null) _down = false;
  }

  void _set(bool down) {
    if (_down != down) setState(() => _down = down);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final down = _down && enabled;
    final radius = widget.radius ?? TapSizes.radiusSm * 7 / 8 * cssPx(context);
    // 鍵盤焦點（ui/key_focus.dart）：這些小按鈕在網頁端也是 button，Tab 移得到、外框照圓角。
    return FocusTap(
      onTap: widget.onTap,
      radius: radius,
      onPress: _set,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: widget.excludeFromSemantics,
        // 按不下時一個手勢都不掛（跟原本只給 onTap: null 一樣，不搶外層的點擊）。
        onTapDown: enabled ? (_) => _set(true) : null,
        onTapCancel: enabled ? () => _set(false) : null,
        onTapUp: enabled ? (_) => _set(false) : null,
        onTap: widget.onTap,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: down ? widget.fill ?? TapTheme.colorsOf(context).brandSoft : null,
            borderRadius: BorderRadius.circular(radius),
          ),
          child: widget.builder?.call(context, down) ?? widget.child,
        ),
      ),
    );
  }
}
