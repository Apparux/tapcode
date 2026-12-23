// 對話裡選字的小工具列（web/src/QuoteBar.tsx、quoteBar.css）：在回覆、思考、命令輸出裡選一段字，浮出「引用」與
// 「顺便问」。電腦上在選取範圍上方 8（放不下時在下方）；觸控裝置在下方（讓開系統自己的選單與選取把手），下方放
// 不下時貼在對話區底部。選字、算位置在對話視圖（conversation.dart）。照選單的樣子：浮起面、細邊、浮層陰影，
// 出現時從上方落下（menu-in 160ms）。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../theme/theme.dart';
import '../../ui/controls.dart' show TouchHitPad;
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';

/// 工具列大約多高（決定放上面還是下面，網頁端 BAR_HEIGHT）。
const quoteBarHeight = 48.0;

/// 工具列在對話區裡的位置：[center] 是選取範圍的水平中線，[top] 是工具列的上緣（[above] 時是下緣）。
typedef QuotePlace = ({double center, double top, bool above});

/// 照選取範圍（對話區裡的座標）算工具列放哪裡（網頁端 QuoteBar 的 measure）。
/// [bottomInset] 為底部浮層（如 `LivePill`、`JumpButton`）所佔安全高度：觸控端下方放不下時優先退讓至選區上方，避免相撞。
QuotePlace quotePlace({
  required double top,
  required double bottom,
  required double center,
  required double height,
  required bool touch,
  double bottomInset = 0,
}) {
  final safeBottom = math.max(8.0 + quoteBarHeight, height - 8 - bottomInset);
  if (touch) {
    // 系統的選單在選取範圍上方：先放在下方，空出選取把手的高度；
    // 下方放不下（或會撞到底部浮層）時貼齊底部安全線，不往選區上方撞系統原生的選字選單。
    final below = bottom + 30;
    return below + quoteBarHeight <= safeBottom
        ? (center: center, top: below, above: false)
        : (center: center, top: safeBottom, above: true);
  }
  return top - 8 - quoteBarHeight >= 8
      ? (center: center, top: top - 8, above: true)
      : (center: center, top: (bottom + 8).clamp(8.0, safeBottom - quoteBarHeight).toDouble(), above: false);
}

/// 浮在對話區上的工具列：放在 [place]，左右不超出對話區（各留 8）。
class QuoteBar extends StatelessWidget {
  const QuoteBar({super.key, required this.place, this.onCopy, this.onQuote, this.onAside});

  final QuotePlace place;
  final VoidCallback? onCopy;
  final VoidCallback? onQuote;
  final VoidCallback? onAside;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final bar = Semantics(
      container: true,
      label: '选中的文字',
      child: Container(
        padding: EdgeInsets.all(4 * px),
        decoration: BoxDecoration(
          color: c.panelBg,
          border: Border.all(color: c.border),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd),
          boxShadow: TapTheme.of(context).shadows.shadowOverlay,
        ).withInset(TapTheme.of(context).shadows.overlayInset),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 2 * px,
          children: [
            if (onCopy != null) _QuoteButton(icon: TapIcon.copy, label: '复制', onTap: onCopy!),
            if (onQuote != null) _QuoteButton(icon: TapIcon.textQuote, label: '引用', onTap: onQuote!),
            if (onAside != null) _QuoteButton(icon: TapIcon.messageCircleQuestion, label: '顺便问', onTap: onAside!),
          ],
        ),
      ),
    );
    final still = MediaQuery.disableAnimationsOf(context);
    return CustomSingleChildLayout(
      delegate: _Place(place),
      child: still
          ? bar
          : TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: 1),
              duration: TapMotion.fast,
              curve: tapEase,
              // 從上方 4 落下、從 97% 放大（menu-in）。
              builder: (context, t, child) => Opacity(
                opacity: t,
                child: Transform.translate(
                  offset: Offset(0, -4 * (1 - t)),
                  child: Transform.scale(scale: 0.97 + 0.03 * t, child: child),
                ),
              ),
              child: bar,
            ),
    );
  }
}

class _Place extends SingleChildLayoutDelegate {
  _Place(this.place);

  final QuotePlace place;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size child) {
    final left = (place.center - child.width / 2).clamp(
      8.0,
      (size.width - child.width - 8).clamp(8.0, double.infinity),
    );
    final rawTop = place.above ? place.top - child.height : place.top;
    final top = rawTop.clamp(8.0, math.max(8.0, size.height - child.height - 8)).toDouble();
    return Offset(left, top);
  }

  @override
  bool shouldRelayout(_Place old) => old.place != place;
}

/// 一顆按鈕（`.quote-button`）：圖示（muted-fg）加字，電腦上滑過時淡底，觸控按下有明顯反饋且熱區至少 40px。
class _QuoteButton extends StatefulWidget {
  const _QuoteButton({required this.icon, required this.label, required this.onTap});

  final TapIcon icon;
  final String label;
  final VoidCallback onTap;

  @override
  State<_QuoteButton> createState() => _QuoteButtonState();
}

class _QuoteButtonState extends State<_QuoteButton> {
  var _hover = false;
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    return TouchHitPad(
      minWidth: touch ? 44 : 0,
      minHeight: touch ? 40 : 0,
      child: FocusTap(
        onTap: widget.onTap,
        radius: TapSizes.radiusXs * 6 / 5,
        onPress: (down) => setState(() => _down = down),
        child: Semantics(
          container: true,
          button: true,
          label: widget.label,
          onTap: widget.onTap,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (_) => setState(() => _down = true),
              onTapCancel: () => setState(() => _down = false),
              onTapUp: (_) => setState(() => _down = false),
              onTap: widget.onTap,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 100),
                constraints: BoxConstraints(minHeight: touch ? 40 : 32 * 13 / 14),
                padding: EdgeInsets.symmetric(horizontal: touch ? 12 : 10 * px),
                decoration: BoxDecoration(
                  color: _down
                      ? c.fg.withValues(alpha: 0.09)
                      : _hover && !touch
                      ? c.muted
                      : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6 * px,
                  children: [
                    TapIconView(widget.icon, size: 14 * px, color: _down ? c.fg : c.mutedFg),
                    Text(widget.label, style: TapText.sans(12.5357, color: c.fg)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
