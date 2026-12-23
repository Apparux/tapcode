// 設定裡的下拉選單與輸入框的外框（一套樣子，取代以前各頁自己畫的三種選單與幾種輸入框）：
// - 下拉選單：電腦 34、觸控 40 高，圓角 8；淺色是表面底加較深的框，深色是較亮的底；指標移上去底色與框變深，選單開著
//   或鍵盤聚焦時框是品牌色並外加 2 的品牌色光暈，右邊上下箭頭由灰變深。選單裡現在選的那一項前面一個品牌色的勾，其他
//   留空對齊；項目可以有一行說明。
// - 輸入框：比卡片深一階的凹入底，指標移上去框變深；聚焦時底變亮、品牌色框與 3 的光暈；有錯時危險紅框與紅光暈。
// 這幾個中性色在 OKLab 裡混：在 OKLCH 裡混，近白色的色相被當成 0°，與米色混出偏粉紅的底。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../theme/color_mix.dart' show MixSpace;
import '../theme/theme.dart';
import 'context_menu.dart';
import 'controls.dart' show mix;
import 'form.dart' show cssPx;
import 'icon.dart';
import 'key_focus.dart';
import 'ui_scale.dart';

/// 下拉選單的字（13×縮放）。
TextStyle tapSelectTextStyle(BuildContext context) =>
    TapText.sans(12.0714, height: 18.1071, color: TapTheme.colorsOf(context).fg);

/// 下拉選單有多高：電腦 34、觸控 40。
double tapSelectHeight(BuildContext context) => UiScale.touchOf(context) ? 40 : 34 * cssPx(context);

/// 下拉選單。[width] 不給時照最長的那一項（至少 180、最多 260，地方不夠時跟著窄）；[fill] 撐滿可用的寬（手機上
/// 欄位排在名稱下面時）。[notes] 是選單裡各項名稱下面的一行說明（「当前文件值」）。
class TapSelect<T> extends StatefulWidget {
  const TapSelect({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
    this.notes = const {},
    this.width,
    this.fill = false,
    this.beforeOpen,
  });

  /// 無障礙名稱。
  final String label;
  final T value;
  final List<(T, String)> options;
  final Map<T, String> notes;
  final ValueChanged<T>? onChanged;
  final double? width;
  final bool fill;

  /// 打開選單之前做的事（先存好正在打的欄位，見 AutoText.flush）。
  final VoidCallback? beforeOpen;

  @override
  State<TapSelect<T>> createState() => _TapSelectState<T>();
}

class _TapSelectState<T> extends State<TapSelect<T>> {
  var _hover = false;
  var _open = false;

  String get _text {
    for (final (value, text) in widget.options) {
      if (value == widget.value) return text;
    }
    return '${widget.value}';
  }

  void _show(BuildContext context) {
    final onChanged = widget.onChanged;
    if (onChanged == null || _open) return;
    widget.beforeOpen?.call();
    final rect = overlayRect(context);
    setState(() => _open = true);
    showContextMenu(
      context,
      x: rect.left,
      y: rect.bottom + 4,
      flipY: rect.top - 4,
      dropdown: true,
      onClose: () {
        if (mounted) setState(() => _open = false);
      },
      items: [
        for (final (value, text) in widget.options)
          MenuEntry(
            id: '$value',
            label: text,
            note: widget.notes[value],
            icon: value == widget.value ? TapIcon.check : null,
            run: () {
              if (value != widget.value) onChanged(value);
            },
          ),
      ],
    );
  }

  double _contentWidth(BuildContext context) {
    final k = cssPx(context);
    final style = tapSelectTextStyle(context);
    var widest = 0.0;
    for (final (_, text) in widget.options) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      widest = math.max(widest, painter.width);
      painter.dispose();
    }
    // 左內距 11、字與箭頭之間 8、箭頭 14、右內距 9、框 2。
    return (widest + (11 + 8 + 14 + 9 + 2) * k).clamp(180 * k, 260 * k);
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final enabled = widget.onChanged != null;
    Widget face(bool focused) {
      final active = _open || focused;
      final Color bg;
      final Color border;
      if (theme.dark) {
        bg = _hover && enabled ? c.buttonHoverBg : mix(c.muted, 0.65, c.panelBg, space: MixSpace.oklab);
        border = c.borderStrong;
      } else {
        bg = _hover && enabled ? c.buttonHoverBg : c.surface;
        border = _hover && enabled ? c.borderStrong : mix(c.borderStrong, 0.55, c.border, space: MixSpace.oklab);
      }
      return AnimatedContainer(
        duration: TapMotion.fast,
        height: tapSelectHeight(context),
        width: widget.fill ? double.infinity : widget.width ?? _contentWidth(context),
        padding: EdgeInsets.only(left: 11 * k, right: 9 * k),
        decoration: BoxDecoration(
          color: bg,
          border: Border.all(color: active ? c.brand : border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          boxShadow: [
            if (active)
              BoxShadow(
                color: c.brand.withValues(alpha: theme.dark ? 0.3 : 0.18),
                spreadRadius: 2 * k,
              ),
          ],
        ),
        child: Row(
          spacing: 8 * k,
          children: [
            Expanded(
              child: Text(_text, maxLines: 1, overflow: TextOverflow.ellipsis, style: tapSelectTextStyle(context)),
            ),
            TapIconView(TapIcon.chevronsUpDown, size: 14 * k, color: active ? c.fg : c.mutedFg),
          ],
        ),
      );
    }

    // 鍵盤（網頁端是 `<select>`）：Tab 移得到、Enter／空白鍵打開選單；聚焦的樣子與選單開著時相同。
    final body = Builder(
      builder: (context) => FocusTap.builder(
        onTap: enabled ? () => _show(context) : null,
        builder: (_, focused) => Semantics(
          container: true,
          button: true,
          enabled: enabled,
          label: widget.label,
          value: _text,
          onTap: enabled ? () => _show(context) : null,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: enabled ? () => _show(context) : null,
              child: Opacity(opacity: enabled ? 1 : 0.5, child: face(focused)),
            ),
          ),
        ),
      ),
    );
    // 照字寬時靠左、地方不夠跟著窄（網頁端 `max-width: 100%`）。
    return widget.fill ? body : Align(alignment: Alignment.centerLeft, child: body);
  }
}

/// 輸入框的外框（[focused]、[hovered]、[error] 時各換一種樣子），裡面放 CupertinoTextField 之類沒有外框的輸入。
BoxDecoration tapFieldDecoration(
  BuildContext context, {
  bool focused = false,
  bool hovered = false,
  bool error = false,
}) {
  final theme = TapTheme.of(context);
  final c = theme.colors;
  final k = cssPx(context);
  final dark = theme.dark;
  final rest = dark ? c.surface : mix(c.muted, 0.65, c.bg, space: MixSpace.oklab);
  final restBorder = dark ? c.border : mix(c.borderStrong, 0.45, c.border, space: MixSpace.oklab);
  final Color border;
  final List<BoxShadow> glow;
  if (error) {
    border = c.destructive;
    glow = [
      BoxShadow(
        color: c.destructive.withValues(alpha: dark ? 0.22 : 0.14),
        spreadRadius: 3 * k,
      ),
    ];
  } else if (focused) {
    border = c.brand;
    glow = [
      BoxShadow(
        color: c.brand.withValues(alpha: dark ? 0.22 : 0.14),
        spreadRadius: 3 * k,
      ),
    ];
  } else {
    border = hovered ? c.borderStrong : restBorder;
    glow = const [];
  }
  return BoxDecoration(
    color: focused ? c.panelBg : rest,
    borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
    border: Border.all(color: border, width: k),
    boxShadow: glow,
  );
}

/// 輸入框的外框：照 [tapFieldDecoration] 畫，指標移上去自己換成懸停的樣子。
class TapFieldFrame extends StatefulWidget {
  const TapFieldFrame({
    super.key,
    required this.focused,
    required this.child,
    this.error = false,
    this.padding,
    this.constraints,
    this.height,
    this.alignment = Alignment.centerLeft,
  });

  final bool focused;
  final bool error;
  final Widget child;
  final EdgeInsetsGeometry? padding;
  final BoxConstraints? constraints;
  final double? height;
  final AlignmentGeometry alignment;

  @override
  State<TapFieldFrame> createState() => _TapFieldFrameState();
}

class _TapFieldFrameState extends State<TapFieldFrame> {
  var _hover = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    cursor: SystemMouseCursors.text,
    onEnter: (_) => setState(() => _hover = true),
    onExit: (_) => setState(() => _hover = false),
    child: AnimatedContainer(
      duration: TapMotion.fast,
      height: widget.height,
      constraints: widget.constraints,
      padding: widget.padding,
      alignment: widget.alignment,
      decoration: tapFieldDecoration(context, focused: widget.focused, hovered: _hover, error: widget.error),
      child: widget.child,
    ),
  );
}
