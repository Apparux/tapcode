// 與電腦頂欄「对话／终端」一致的通用文字切換條（SegmentedSwitch）：
// - 淡底槽高 28、內距 2、圓角 9，不畫硬外框；選中底塊高 24、圓角 7，以 150ms 滑動至目標格（減少動態效果時直接切換）；
// - 每格預先按粗體（w600）及角標佔好精確寬度，切換前後文字與鄰近按鈕零位移；
// - 支援兩格或多格（如「对话／需求／统计」「按需求／按时间」「正文／需求摘要」），可附帶數字角標（如「需求 1」）；
// - 中性面色一律以 sRGB 混合，深色模式底塊附細外環與輕陰影，兼容自訂反色主題。
import 'package:flutter/widgets.dart';

import '../theme/color_mix.dart' show MixSpace;
import '../theme/theme.dart';
import 'controls.dart' show TouchHitPad, mix;
import 'form.dart' show cssPx;
import 'key_focus.dart';
import 'notch_frame.dart' show NotchScope;
import 'ui_scale.dart';

class SegmentedSwitchItem<T> {
  const SegmentedSwitchItem({
    required this.value,
    required this.label,
    this.semanticsLabel,
    this.badgeCount = 0,
    this.badgeWarning = true,
    this.itemKey,
  });

  final T value;
  final String label;
  final String? semanticsLabel;
  final int badgeCount;
  final bool badgeWarning;
  final Key? itemKey;
}

class SegmentedSwitch<T> extends StatelessWidget {
  const SegmentedSwitch({
    super.key,
    required this.items,
    required this.value,
    required this.onChanged,
    this.semanticsLabel,
    this.surfaceColor,
    this.compact = false,
    this.horizontalPad,
  });

  final List<SegmentedSwitchItem<T>> items;
  final T value;
  final ValueChanged<T> onChanged;
  final String? semanticsLabel;
  final Color? surfaceColor;
  final bool compact;
  final double? horizontalPad;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final px = cssPx(context);
    final touch = UiScale.touchOf(context);
    final notch = NotchScope.of(context);

    final baseSurface = surfaceColor ?? notch?.page ?? c.sessionBg;
    final chromeBase = notch?.chrome ?? mix(c.fg, theme.dark ? 0.06 : 0.045, baseSurface, space: MixSpace.srgb);
    final track = surfaceColor == null && notch != null
        ? Color.alphaBlend(c.fg.withValues(alpha: 0.07), notch.chrome)
        : mix(c.fg, theme.dark ? 0.08 : 0.06, chromeBase, space: MixSpace.srgb);

    double level(Color col) => (col.r + col.g + col.b) / 3;
    final rawThumb =
        surfaceColor ?? notch?.page ?? (theme.dark ? mix(c.fg, 0.09, c.panelBg, space: MixSpace.srgb) : c.panelBg);
    final thumbColor = (level(rawThumb) - level(track)).abs() < 0.045
        ? (notch?.chrome ?? mix(c.fg, theme.dark ? 0.14 : 0.0, baseSurface, space: MixSpace.srgb))
        : rawThumb;

    final trackH = (compact ? 26.0 : 28.0) * px;
    final pad = 2.0 * px;
    final thumbH = trackH - pad * 2;
    final hPad = (horizontalPad ?? (compact ? 8.5 : 10.5)) * px;
    final fontSize = compact ? 11.5 : 12.0714;

    final boldStyle = TapText.sans(
      fontSize,
      height: 16,
      weight: FontWeight.w600,
      color: c.fg,
    ).copyWith(leadingDistribution: TextLeadingDistribution.even);

    final badgeStyle = TapText.sans(
      10.2,
      height: 14.0,
      weight: FontWeight.w600,
      color: c.warning,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()], leadingDistribution: TextLeadingDistribution.even);

    final scaler = MediaQuery.textScalerOf(context);
    final dir = Directionality.maybeOf(context) ?? TextDirection.ltr;

    // 以粗體精確量測每一格寬度，讓不同字數或帶角標的分頁底塊精準貼合且切換時零排版抖動。
    final widths = <double>[];
    for (final item in items) {
      final tp = TextPainter(
        text: TextSpan(text: item.label, style: boldStyle),
        textDirection: dir,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      var w = tp.width + hPad * 2;
      tp.dispose();
      if (item.badgeCount > 0) {
        final badgeText = item.badgeCount > 99 ? '99+' : '${item.badgeCount}';
        final bp = TextPainter(
          text: TextSpan(text: badgeText, style: badgeStyle),
          textDirection: dir,
          textScaler: scaler,
          maxLines: 1,
        )..layout();
        final pillW = (bp.width + 9.0 * px).clamp(16.0 * px, 48.0 * px);
        bp.dispose();
        w += 5.0 * px + pillW;
      }
      widths.add(w.ceilToDouble());
    }

    var activeIdx = items.indexWhere((it) => it.value == value);
    if (activeIdx < 0) activeIdx = 0;

    var activeLeft = 0.0;
    for (var i = 0; i < activeIdx; i++) {
      activeLeft += widths[i];
    }
    final activeWidth = widths[activeIdx];
    final totalInnerWidth = widths.fold<double>(0.0, (a, b) => a + b);
    final animDuration = MediaQuery.disableAnimationsOf(context) ? Duration.zero : TapMotion.fast;

    final trackBox = RepaintBoundary(
      child: Container(
        height: trackH,
        padding: EdgeInsets.all(pad),
        decoration: BoxDecoration(color: track, borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * px)),
        child: SizedBox(
          width: totalInnerWidth,
          height: thumbH,
          child: Stack(
            children: [
              AnimatedPositioned(
                left: activeLeft,
                top: 0,
                width: activeWidth,
                height: thumbH,
                duration: animDuration,
                curve: TapMotion.ease,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: thumbColor,
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * px),
                    boxShadow: [
                      if (theme.dark) BoxShadow(color: c.fg.withValues(alpha: 0.08), spreadRadius: px),
                      BoxShadow(
                        color: theme.dark ? const Color(0x4d000000) : c.fg.withValues(alpha: 0.1),
                        offset: Offset(0, px),
                        blurRadius: 2 * px,
                      ),
                    ],
                  ),
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < items.length; i++)
                    SizedBox(
                      width: widths[i],
                      height: thumbH,
                      child: _SegmentedSwitchWord(
                        key: items[i].itemKey,
                        label: items[i].label,
                        semanticsLabel: items[i].semanticsLabel,
                        badgeCount: items[i].badgeCount,
                        badgeWarning: items[i].badgeWarning,
                        on: i == activeIdx,
                        px: px,
                        fontSize: fontSize,
                        touch: touch,
                        onTap: () => onChanged(items[i].value),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );

    if (semanticsLabel == null) return trackBox;
    return Semantics(label: semanticsLabel, explicitChildNodes: true, child: trackBox);
  }
}

class _SegmentedSwitchWord extends StatefulWidget {
  const _SegmentedSwitchWord({
    super.key,
    required this.label,
    this.semanticsLabel,
    required this.badgeCount,
    required this.badgeWarning,
    required this.on,
    required this.px,
    required this.fontSize,
    required this.touch,
    required this.onTap,
  });

  final String label;
  final String? semanticsLabel;
  final int badgeCount;
  final bool badgeWarning;
  final bool on;
  final double px;
  final double fontSize;
  final bool touch;
  final VoidCallback onTap;

  @override
  State<_SegmentedSwitchWord> createState() => _SegmentedSwitchWordState();
}

class _SegmentedSwitchWordState extends State<_SegmentedSwitchWord> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = widget.px;
    final badgeBg = widget.badgeWarning
        ? mix(c.warning, 0.16, c.panelBg, space: MixSpace.srgb)
        : mix(c.fg, 0.08, c.panelBg, space: MixSpace.srgb);
    final badgeFg = widget.badgeWarning ? c.warning : c.mutedFg;
    final a11yLabel =
        widget.semanticsLabel ?? (widget.badgeCount > 0 ? '${widget.label}，${widget.badgeCount} 项待处理' : widget.label);

    final cell = FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * 7 / 8 * px,
      unit: px,
      child: Semantics(
        button: true,
        selected: widget.on,
        label: a11yLabel,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: widget.touch ? MouseCursor.defer : SystemMouseCursors.click,
          onEnter: widget.touch ? null : (_) => setState(() => _hover = true),
          onExit: widget.touch ? null : (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 5 * px,
                children: [
                  Stack(
                    alignment: Alignment.center,
                    children: [
                      Opacity(opacity: 0, child: Text(widget.label, maxLines: 1, style: _style(c, on: true))),
                      Text(widget.label, maxLines: 1, style: _style(c, on: widget.on)),
                    ],
                  ),
                  if (widget.badgeCount > 0)
                    Container(
                      constraints: BoxConstraints(minWidth: 16 * px),
                      padding: EdgeInsets.symmetric(horizontal: 4.5 * px, vertical: 0.5 * px),
                      decoration: BoxDecoration(
                        color: badgeBg,
                        border: widget.badgeWarning
                            ? Border.all(
                                color: mix(c.warning, 0.32, c.border, space: MixSpace.srgb),
                                width: px,
                              )
                            : null,
                        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                      ),
                      child: Text(
                        widget.badgeCount > 99 ? '99+' : '${widget.badgeCount}',
                        textAlign: TextAlign.center,
                        style: TapText.sans(10.2, height: 14.0, weight: FontWeight.w600, color: badgeFg).copyWith(
                          fontFeatures: const [FontFeature.tabularFigures()],
                          leadingDistribution: TextLeadingDistribution.even,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    return TouchHitPad(minWidth: 38, minHeight: 36, enabled: widget.touch, child: cell);
  }

  TextStyle _style(TapColors c, {required bool on}) => TapText.sans(
    widget.fontSize,
    height: 16,
    weight: on ? FontWeight.w600 : FontWeight.w400,
    color: on || _hover ? c.fg : c.mutedFg,
  ).copyWith(leadingDistribution: TextLeadingDistribution.even);
}
