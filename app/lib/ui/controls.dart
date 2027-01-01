// 表單類的共用元件與互動控制項。
// 對應 web/src/styles.css 的 .button、.text-button、.input-label、.check-row、.form-error、.brand-mark、.command-preview。
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart' show BoxHitTestEntry, BoxHitTestResult, RenderProxyBox;
import 'package:flutter/services.dart';

import '../theme/color_mix.dart';
import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import 'css_paint.dart' show CssPaint;
import 'cursor_blink.dart';
import 'icon.dart';
import 'key_focus.dart';
import 'no_select_tap.dart';
import 'theme_part.dart';
import 'ui_scale.dart';
import '../platform/text_input.dart';
import 'menu_focus.dart' show FocusRing;

/// 兩個顏色照比例混合：網頁端的 `color-mix(in oklch, a p%, b)`（算法見 theme/color_mix.dart）。
Color mix(Color a, double share, Color b, {MixSpace space = MixSpace.oklch}) => colorMix(a, share, b, space: space);

/// 僅於命中檢測階段將觸控熱區透明外擴至至少 [minWidth]×[minHeight]，不改變排版尺寸與視覺外觀。
class TouchHitPad extends SingleChildRenderObjectWidget {
  const TouchHitPad({super.key, this.minWidth = 0, this.minHeight = 0, this.enabled = true, required super.child});

  final double minWidth;
  final double minHeight;
  final bool enabled;

  @override
  RenderTouchHitPad createRenderObject(BuildContext context) =>
      RenderTouchHitPad(minWidth: minWidth, minHeight: minHeight, enabled: enabled);

  @override
  void updateRenderObject(BuildContext context, RenderTouchHitPad renderObject) {
    renderObject
      ..minWidth = minWidth
      ..minHeight = minHeight
      ..enabled = enabled;
  }
}

class RenderTouchHitPad extends RenderProxyBox {
  RenderTouchHitPad({required this._minWidth, required this._minHeight, required this._enabled});

  double _minWidth;
  set minWidth(double value) => _minWidth = value;

  double _minHeight;
  set minHeight(double value) => _minHeight = value;

  bool _enabled;
  set enabled(bool value) => _enabled = value;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!_enabled || !hasSize || size.isEmpty || size.contains(position)) {
      return super.hitTest(result, position: position);
    }
    final padX = math.max(0.0, (_minWidth - size.width) / 2);
    final padY = math.max(0.0, (_minHeight - size.height) / 2);
    if (padX <= 0 && padY <= 0) return false;
    if (position.dx < -padX ||
        position.dx > size.width + padX ||
        position.dy < -padY ||
        position.dy > size.height + padY) {
      return false;
    }
    final clamped = Offset(
      position.dx.clamp(0.0, math.max(0.0, size.width - 0.01)),
      position.dy.clamp(0.0, math.max(0.0, size.height - 0.01)),
    );
    if (hitTestChildren(result, position: clamped)) {
      result.add(BoxHitTestEntry(this, position));
      return true;
    }
    return false;
  }
}

/// 主要按鈕（`.button.is-primary`）、一般按鈕（`.button`）；`block` 佔滿寬度。
class TapButton extends StatefulWidget {
  const TapButton({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
    this.primary = false,
    this.block = false,
    this.busy = false,
    this.spin = false,
    this.small = false,
    this.pill = false,
    this.danger = false,
    this.quietDanger = false,
    this.outline = false,
    this.iconSize,
    this.iconStroke = 1.75,
    this.gap,
    this.pressed = false,
    this.leading,
    this.on = false,
    this.width,
    this.height,
    this.trailingIcon,
    this.iconOnly = false,
    this.focusNode,
  });

  final String label;
  final TapIcon? icon;
  final FocusNode? focusNode;

  /// 開著的樣子（標注工具的 `.fb-tools .button.is-on`）：品牌色的框與字、品牌色薄染的底。
  final bool on;

  /// 固定的寬（CSS 像素乘好的數，呼叫的地方自己乘；給了時左右不留內距，內容置中：手機標注那一條的 `.fb-bar .fb-tools .button`
  /// 是 40）。
  final double? width;

  /// 高（呼叫的地方自己乘；沒給時照預設：觸控 42、小的 34，滑鼠 34、28；標注那一條的 `.fb-bar .button.is-small` 是 36）。
  final double? height;

  /// 字後面的圖示（「下一步」後面的 `ChevronRight`），大小照 [iconSize]。
  final TapIcon? trailingIcon;

  /// 只畫圖示（[label] 只當無障礙的名稱：標注那一條的工具與「截图」）。
  final bool iconOnly;

  /// 按下的樣子（`aria-expanded='true'`：「拒绝并说明…」的說明欄開著）：一般按鈕換成滑過的底色，字照常。
  final bool pressed;

  /// 字的行高是字級的幾倍：沒給時 1.5（網頁端根元素的 line-height）；等你的卡片（`.chat-approval`）是 1.55，會換行的方塊
  /// 按鈕高度照字撐開，電腦上差這一點就矮 1。
  final double? leading;

  /// 小一號（`.button.is-small`）：觸控時 34 高（電腦上 28）、左右 10、圓角 7、字小一號。
  final bool small;

  /// 膠囊形（「切换到这台」）。
  final bool pill;

  /// 實心危險確認按鈕（`.button.is-danger`）：實心危險紅底（`destructiveFill`）配白字。
  final bool danger;

  /// 危險操作的入口（`.button.is-quiet-danger`）：淡紅底、紅框、紅字（「拒绝」「不回答」）。
  final bool quietDanger;

  /// 品牌色的框與字（`.button.is-outline`，「新建终端」）。
  final bool outline;

  /// 圖示的大小（`.button svg` 是 17）；沒給時照預設，電腦上乘 desktopPx。給了的照原數（呼叫的地方自己乘）。
  final double? iconSize;
  final double iconStroke;

  /// 圖示與字的間距（`.button` 是 7，`.approval-actions .button` 是 5）；沒給時同 [iconSize] 的規則。
  final double? gap;

  /// 是 null 時按不下（`:disabled`）。
  final VoidCallback? onPressed;
  final bool primary;
  final bool block;

  /// 送出中：圖示換成轉圈（`LoaderCircle`），按鈕淡一點（`aria-busy`）。
  final bool busy;

  /// 只把圖示換成轉圈，樣子照按不按得下（網頁端沒寫 aria-busy 的：「开始会话」送出時是灰的加轉圈）。
  final bool spin;

  @override
  State<TapButton> createState() => _TapButtonState();
}

class _TapButtonState extends State<TapButton> {
  bool _down = false;

  // 字重與大小寫照主題（`.button` 的 `font-weight: var(--button-weight)`、`text-transform: var(--button-transform)`）；
  // 無障礙的名稱照原本的字（網頁端的 text-transform 不改 DOM 裡的字）。主題的掛勾樣式（[part]）寫了字色、字重、字距、大小寫時
  // 照它。
  Widget _label(bool small, Color foreground, PartStyle part, {bool wrap = false}) => Text(
    PartText.text(part, TapType.buttonCase.apply(widget.label)),
    textAlign: wrap ? TextAlign.center : null,
    style: PartText.style(
      part,
      small
          ? TapText.sans(
              11.6071,
              height: 11.6071 * (widget.leading ?? 1.5),
              weight: TapType.button,
              letterSpacing: noSpacing,
              color: foreground,
            )
          : TapText.sans(
              12.5357,
              height: 12.5357 * (widget.leading ?? 1.5),
              weight: TapType.button,
              letterSpacing: noSpacing,
              color: foreground,
            ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final enabled = widget.onPressed != null;
    Color background;
    Color foreground;
    Color border;
    // 一般按鈕按著時的底是 --button-hover-bg（主題包可以是漸層或圖檔，見 ui/theme_surface.dart）。
    CssPaint? paint;
    if ((widget.primary || widget.danger) && !enabled && !widget.busy) {
      // 按不下的主要／危險按鈕是灰的（.button.is-primary:disabled）。
      background = c.muted;
      foreground = c.mutedFg;
      border = const Color(0x00000000);
    } else if (widget.primary) {
      background = _down ? mix(c.primary, 0.86, c.bg) : c.primary;
      foreground = c.primaryFg;
      border = const Color(0x00000000);
    } else if (widget.danger) {
      background = _down ? mix(c.destructiveFill, 0.86, c.bg) : c.destructiveFill;
      foreground = const Color(0xffffffff);
      border = const Color(0x00000000);
    } else if (widget.quietDanger) {
      background = mix(c.destructive, _down ? 0.11 : 0.06, const Color(0x00000000));
      foreground = c.destructive;
      border = mix(c.destructive, 0.28, const Color(0x00000000));
    } else if (widget.on) {
      background = c.brandSoft;
      foreground = c.brand;
      border = c.brand;
    } else {
      final idleBg = theme.dark ? mix(c.fg, 0.06, c.panelBg) : c.panelBg;
      background = _down || widget.pressed ? c.buttonHoverBg : idleBg;
      if (_down || widget.pressed) paint = ThemePaints.of(context).buttonHover;
      foreground = widget.outline ? c.brand : c.fg;
      border = widget.outline ? mix(c.brand, 0.45, const Color(0x00000000)) : c.border;
    }
    final small = widget.small;
    final touch = UiScale.touchOf(context);
    // 網頁端的固定 CSS 像素（內距、框、圓角、圖示）：滑鼠操作時整個畫面放大 14/13，這裡乘回去（見 ui_scale.dart）。
    final k = touch ? 1.0 : desktopPx;
    final iconSize = widget.iconSize ?? 17 * k;
    // 觸控時（pointer: coarse）一般的 42、小的 34；滑鼠操作時是 34、28（網頁端的 CSS 像素，見 ui_scale.dart）。
    final height = widget.height ?? (touch ? (small ? 34.0 : 42.0) : (small ? 28 : 34) * desktopPx);
    // 主題的掛勾樣式（`[data-part="button"]`，theme.css）：底、框、圓角、陰影、字照它，按著時的縮放由 ThemePart 畫。
    final child = ThemePart(
      part: 'button',
      variants: {
        if (widget.primary) 'primary',
        if (widget.danger || widget.quietDanger) 'danger',
        if (small) 'small',
        if (widget.on) 'on',
      },
      disabled: !enabled,
      active: _down || widget.pressed,
      builder: (context, part) {
        final surface = PartSurface(
          part,
          color: background,
          paint: paint,
          border: Border.all(color: border, width: k),
          radius: BorderRadius.circular(
            widget.pill
                ? TapSizes.radiusPill
                : small
                ? TapSizes.radiusSm * 7 / 8 * k
                : TapSizes.radiusSm * k,
          ),
          shadows: scaledShadows(theme.shadows.buttonShadow, k).orNull,
          inset: scaledShadows(theme.shadows.buttonInset, k),
          current: foreground,
          scale: k,
        );
        // 圖示跟著字色（網頁端的 svg 是 currentColor）。
        final ink = part.textColor(inherited: foreground) ?? foreground;
        return Container(
          // 撐滿寬度的按鈕（CLI 選單的長選項）字可以換行：高度照字長高，上下留 4（網頁端 `.approval-actions .button` 的
          // padding-block）；一行時跟其他按鈕一樣高。
          height: widget.block ? null : height,
          constraints: widget.block ? BoxConstraints(minHeight: height) : null,
          width: widget.block ? double.infinity : widget.width,
          padding: EdgeInsets.symmetric(
            horizontal: widget.width != null ? 0 : (small ? 10 : 14) * k,
            vertical: widget.block ? 4 * k : 0,
          ),
          // 陰影照主題（`box-shadow: var(--button-shadow)`，官方是 none）；按著時的底是 --button-hover-bg（主題包可以是漸層或
          // 圖檔，見 ui/theme_surface.dart）。
          decoration: surface.decoration(context),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (widget.busy || widget.spin)
                Spinner(size: iconSize, color: ink)
              else if (widget.icon != null)
                TapIconView(widget.icon!, size: iconSize, stroke: widget.iconStroke, color: ink),
              if (!widget.iconOnly && (widget.busy || widget.spin || widget.icon != null))
                SizedBox(width: widget.gap ?? 7 * k),
              // 撐滿寬度的按鈕（寬度一定有限）：字比按鈕寬時換行、置中（CLI 選單的長選項）；放得下時照原樣。
              if (widget.iconOnly)
                const SizedBox.shrink()
              else if (widget.block)
                Flexible(child: _label(small, foreground, part, wrap: true))
              else
                _label(small, foreground, part),
              if (widget.trailingIcon != null) ...[
                SizedBox(width: widget.gap ?? 7 * k),
                TapIconView(widget.trailingIcon!, size: iconSize, stroke: widget.iconStroke, color: ink),
              ],
            ],
          ),
        );
      },
    );
    // 鍵盤：Tab 移得到、Enter／空白鍵按下，用鍵盤移到時畫焦點的外框（ui/key_focus.dart；圓角跟著按鈕）。
    // 外層包 TouchHitPad 讓命中檢測於 FocusTap/Semantics 裁剪前先將觸控熱區外擴至 40×40。
    return TouchHitPad(
      enabled: touch && small,
      minWidth: 40,
      minHeight: 40,
      child: FocusTap(
        onTap: widget.onPressed,
        focusNode: widget.focusNode,
        radius: widget.pill
            ? TapSizes.radiusPill
            : small
            ? TapSizes.radiusSm * 7 / 8 * k
            : TapSizes.radiusSm * k,
        unit: k,
        onPress: (down) => setState(() => _down = down),
        child: Semantics(
          button: true,
          enabled: enabled,
          selected: widget.on ? true : null,
          label: widget.label,
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.onPressed,
            // 正在執行的淡一點；按不下的一般按鈕淡到 0.45（主要按鈕改成灰底，不再淡）。
            child: Opacity(
              opacity: widget.busy
                  ? 0.8
                  : !enabled && !widget.primary
                  ? 0.45
                  : 1,
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

/// 只有字的按鈕（`.text-button`）：主色的字，按著時有淡底。
class TapTextButton extends StatefulWidget {
  const TapTextButton({
    super.key,
    required this.label,
    this.icon,
    required this.onPressed,
    this.size = 12.0714,
    this.lineHeight = 1.5,
    this.fill = false,
    this.height,
    this.stretch = false,
    this.iconSize,
    this.busy = false,
    this.weight = FontWeight.w500,
    this.gap,
    this.color,
    this.downFill,
    this.downColor,
    this.padding,
  });

  final String label;
  final TapIcon? icon;

  /// 左右的內距（多半 8；「详情」的「全部 N 个文件」`.details-more`、改动的「交叉审查」「撤销这段」是 6）。沒給時是 8，
  /// 電腦上乘 desktopPx；給了的照原數（呼叫的地方自己乘）。
  final double? padding;

  /// 字與圖示的顏色（多半是主色；「全部删除」是紅的，比较方案的「删除…」、「中止…」是說明灰）。
  final Color? color;

  /// 按著時的底色（`:active`）：沒給時是共用 `.text-button:active` 的品牌色薄染，字換了顏色也一樣（比较方案的「删除…」）；
  /// 「全部删除」是 7% 的紅，「中止…」是 --muted。
  final Color? downFill;

  /// 按著時字與圖示的顏色：沒給時照 [color]（「中止…」換成 --fg-2）。
  final Color? downColor;

  /// 字的粗細（多半 500；輸入卡上方提示裡的是 600，`.dock-note-actions .text-button`）。
  final FontWeight weight;

  /// 圖示與字的間距（多半 6；目標面板的「添加条件」是 4，`.goal-form-add`）。沒給時是 6，電腦上乘 desktopPx；給了的
  /// 照原數（呼叫的地方自己乘）。
  final double? gap;

  /// 是 null 時按不下（`:disabled`）：網頁端的 `.text-button` 停用時只換游標，字照樣是主色。
  final VoidCallback? onPressed;

  /// 高（`min-height: var(--hit)`；額度小框「重新查询」在觸控時是 36）。沒給時照 --hit：觸控 34u、滑鼠 32u。
  final double? height;

  /// 圖示的大小（多半是 15，「添加项目目录」是 16）；沒給時同 [gap] 的規則。
  final double? iconSize;

  /// 撐滿一列、字靠左（在直排的區塊裡被拉寬的文字按鈕：「浏览目录」「收起浏览」）。
  final bool stretch;

  /// 正在讀：圖示換成轉圈。
  final bool busy;

  /// 字級（登入頁 13×縮放；卡片裡的「在终端里选」是 12.5×縮放）。
  final double size;

  /// 行高照外層繼承的（審批卡片裡是 1.55）。
  final double lineHeight;

  /// 撐滿一列、字靠右（手機上審批卡片的「在终端里选」獨佔最後一列）。
  final bool fill;

  @override
  State<TapTextButton> createState() => _TapTextButtonState();
}

class _TapTextButtonState extends State<TapTextButton> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = widget.onPressed != null && !widget.busy;
    final color = (_down ? widget.downColor : null) ?? widget.color ?? c.brand;
    // 網頁端的固定 CSS 像素在滑鼠操作時乘 desktopPx（整個畫面放大 14/13 之後剛好）；--hit 是 32u（觸控 34u）。
    final touch = UiScale.touchOf(context);
    final k = touch ? 1.0 : desktopPx;
    final iconSize = widget.iconSize ?? 15 * k;
    final gap = widget.gap ?? 6 * k;
    // 鍵盤焦點（ui/key_focus.dart）：`.text-button` 也是 button，外框照圓角；外層包 TouchHitPad 擴展觸控命中熱區。
    return TouchHitPad(
      enabled: touch,
      minWidth: 38,
      minHeight: 38,
      child: FocusTap(
        onTap: enabled ? widget.onPressed : null,
        radius: TapSizes.radiusSm * 7 / 8 * k,
        unit: k,
        onPress: (down) => setState(() => _down = down),
        child: Semantics(
          button: true,
          enabled: enabled,
          label: widget.label,
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: enabled ? widget.onPressed : null,
            child: Container(
              height: widget.height ?? (touch ? 31.6 : 32 * desktopPx),
              width: widget.fill || widget.stretch ? double.infinity : null,
              padding: EdgeInsets.symmetric(horizontal: widget.padding ?? 8 * k),
              decoration: BoxDecoration(
                color: _down ? widget.downFill ?? c.brandSoft : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: widget.fill ? MainAxisAlignment.end : MainAxisAlignment.start,
                children: [
                  if (widget.busy)
                    Spinner(size: iconSize, color: color)
                  else if (widget.icon != null)
                    TapIconView(widget.icon!, size: iconSize, color: color),
                  // 沒有字時只留圖示（網頁端把字藏起來，flex 的 gap 也跟著不算：改动的「交叉审查」欄窄時）。
                  if (widget.label.isNotEmpty) ...[
                    if (widget.busy || widget.icon != null) SizedBox(width: gap),
                    Text(
                      widget.label,
                      // `.text-button` 是 button：不繼承主題的字距。
                      style: TapText.sans(
                        widget.size,
                        height: widget.size * widget.lineHeight,
                        weight: widget.weight,
                        color: color,
                        letterSpacing: noSpacing,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 有名稱的輸入框（`.input-label` 加 `input`）：名稱在上，下面是 [FieldBox]（聚焦時邊框變主色、外面一圈淡的光暈）。
class LabeledField extends StatefulWidget {
  const LabeledField({
    super.key,
    required this.label,
    required this.controller,
    this.placeholder = '',
    this.mono = false,
    this.upper = false,
    this.letterSpacing,
    this.keyboard = TextInputType.text,
    this.maxLength,
    this.onSubmitted,
    this.onChanged,
    this.autofocus = false,
    this.lines = 1,
    this.gap = 6,
    this.height,
    this.radius,
  });

  final String label;
  final TextEditingController controller;
  final String placeholder;

  /// 輸入的字用等寬字（`.mono`）；提示照樣用內文字。
  final bool mono;

  /// 打的字轉成大寫（配對碼）。
  final bool upper;
  final double? letterSpacing;
  final TextInputType keyboard;
  final int? maxLength;
  final ValueChanged<String>? onSubmitted;

  /// 你打字改了內容（程式改 controller 不算）。
  final ValueChanged<String>? onChanged;
  final bool autofocus;

  /// 幾行高（`textarea` 的 rows）；1 是一般的輸入框。多行的可以換行，放不下時在框裡捲動。
  final int lines;

  /// 名稱與框之間隔多少（CSS 像素，電腦上乘 desktopPx：`.input-label` 的 gap 6；新會話首頁「启动参数」的框另外有
  /// margin-top 6，是 12）。
  final double gap;

  /// 一行的框至少多高、圓角多少（給了的照給的用，呼叫的地方自己乘 cssPx）：沒給時是一般的 `input`，38、8（CSS 像素，
  /// 電腦上乘 desktopPx）；定時任務的「每隔几小时」（`.auto-editor input[type='number']`）是 40、10。
  final double? height;
  final double? radius;

  @override
  State<LabeledField> createState() => _LabeledFieldState();
}

class _LabeledFieldState extends State<LabeledField> {
  final _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 網頁端的固定 CSS 像素（間距）在滑鼠操作時乘 desktopPx。
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Semantics(
      label: widget.label,
      textField: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 名稱已經寫在 Semantics 上：畫出來的字不再念一次（不然無障礙的名稱變成「网址\n网址」）。
          ExcludeSemantics(
            child: Text(
              widget.label,
              style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
            ),
          ),
          SizedBox(height: widget.gap * k),
          FieldBox(
            controller: widget.controller,
            focus: _focus,
            placeholder: widget.placeholder,
            mono: widget.mono,
            upper: widget.upper,
            letterSpacing: widget.letterSpacing,
            keyboard: widget.keyboard,
            maxLength: widget.maxLength,
            onSubmitted: widget.onSubmitted,
            onChanged: widget.onChanged,
            autofocus: widget.autofocus,
            lines: widget.lines,
            height: widget.height,
            radius: widget.radius,
          ),
        ],
      ),
    );
  }
}

/// 一般的文字欄位（`.input-label input` 的框，不含上面的名稱）：bg 的底、1 寬的框、圓角 8、左右留白 12，聚焦時邊框變主色、
/// 外面一圈淡的光暈。點框的任何地方（包括上下的留白）都能打字，跟網頁端的 input 一樣。[LabeledField] 是名稱加上它；標注的
/// 「这里要怎么改」（`.fb-pick input`，網頁端照 `.input-label input` 寫）直接用它，名稱由外面的 Semantics 給。
class FieldBox extends StatelessWidget {
  const FieldBox({
    super.key,
    required this.controller,
    required this.focus,
    this.placeholder = '',
    this.mono = false,
    this.upper = false,
    this.letterSpacing,
    this.keyboard = TextInputType.text,
    this.maxLength,
    this.onSubmitted,
    this.onChanged,
    this.autofocus = false,
    this.lines = 1,
    this.height,
    this.radius,
  });

  final TextEditingController controller;

  /// 輸入框的焦點（呼叫的地方擁有、負責 dispose）：聚焦時畫主色的框與光暈。
  final FocusNode focus;
  final String placeholder;

  /// 輸入的字用等寬字（`.mono`）；提示照樣用內文字。
  final bool mono;

  /// 打的字轉成大寫（配對碼）。
  final bool upper;
  final double? letterSpacing;
  final TextInputType keyboard;
  final int? maxLength;
  final ValueChanged<String>? onSubmitted;

  /// 你打字改了內容（程式改 controller 不算）。
  final ValueChanged<String>? onChanged;
  final bool autofocus;

  /// 幾行高（`textarea` 的 rows）；1 是一般的輸入框。多行的可以換行，放不下時在框裡捲動。
  final int lines;

  /// 一行的框至少多高、圓角多少（見 [LabeledField.height]、[LabeledField.radius]）。
  final double? height;
  final double? radius;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: focus,
    builder: (context, _) {
      final c = TapTheme.colorsOf(context);
      final focused = focus.hasFocus;
      // 網頁端的固定 CSS 像素（內距、框、圓角）在滑鼠操作時乘 desktopPx。
      final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
      const size = 13.0;
      const line = 19.5;
      final style = mono
          ? TapText.mono(size, height: line, color: c.fg).copyWith(letterSpacing: letterSpacing)
          // input：不繼承主題的字距（照欄位自己給的）。
          : TapText.sans(size, height: line, color: c.fg, letterSpacing: letterSpacing ?? noSpacing);
      // 點輸入框的任何地方（包括上下的留白）都能打字，跟網頁端的 input 一樣；裡面的字只有一行高。
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: focus.requestFocus,
        child: AnimatedContainer(
          duration: TapMotion.fast,
          // 一行的照 [height]（`min-height`），字比它高時照上下留白 8、框 1 加一行字撐開：電腦上的字是 14、行高 21，框是 39
          // （觸控是 38）。多行的照行數撐開（上下留白 8、行高 1.5）。
          height: lines > 1 ? null : math.max(height ?? 38 * k, 18 * k + line),
          decoration: BoxDecoration(
            color: c.bg,
            borderRadius: BorderRadius.circular(radius ?? TapSizes.radiusSm * k),
            border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
            boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3 * k)],
          ),
          padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: lines > 1 ? 8 * k : 0),
          alignment: Alignment.centerLeft,
          // 用 Cupertino 的輸入框：長按選字、「粘贴」這些照 iOS 原生的行為（「一比一」允許的差異）。
          child: CupertinoTextField(
            cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
            controller: controller,
            focusNode: focus,
            autofocus: autofocus,
            decoration: null,
            padding: EdgeInsets.zero,
            style: style,
            placeholder: placeholder,
            // 提示照網頁端用內文字（`.mono::placeholder` 改回 --sans）。
            placeholderStyle: TapText.sans(size, height: 19.5, color: c.mutedFg, letterSpacing: noSpacing),
            cursorColor: c.brand,
            keyboardType: lines > 1 ? TextInputType.multiline : keyboard,
            textInputAction: lines > 1 ? TextInputAction.newline : null,
            minLines: lines > 1 ? lines : null,
            maxLines: lines,
            autocorrect: false,
            enableSuggestions: platformEnableSuggestions(
              keyboard: lines > 1 ? TextInputType.multiline : keyboard,
              asciiOnly: upper || controller is MaskedController,
            ),
            textCapitalization: upper ? TextCapitalization.characters : TextCapitalization.none,
            inputFormatters: [
              if (maxLength != null) LengthLimitingTextInputFormatter(maxLength),
              if (upper) const _UpperCase(),
            ],
            onSubmitted: onSubmitted,
            onChanged: onChanged,
          ),
        ),
      );
    },
  );
}

/// 把字畫成圓點、實際的內容照舊：網頁端的 token 欄位不是密碼欄位（`-webkit-text-security: disc`），
/// 免得 iOS 把它當成密碼（鍵盤上出現「密码」列、問要不要存進鑰匙圈）。
class MaskedController extends TextEditingController {
  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) =>
      TextSpan(style: style, text: '•' * text.length);
}

class _UpperCase extends TextInputFormatter {
  const _UpperCase();

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) =>
      newValue.copyWith(text: newValue.text.toUpperCase());
}

/// 核取（`.check-row`）：16 見方的方框，勾了是主色加白勾；右邊是名稱與一行說明。
class CheckRow extends StatelessWidget {
  const CheckRow({super.key, required this.value, required this.onChanged, required this.title, this.note});

  final bool value;
  final ValueChanged<bool> onChanged;
  final String title;
  final String? note;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 方框與間距是網頁端的固定 CSS 像素：滑鼠操作時乘 desktopPx。
    final touch = UiScale.touchOf(context);
    final k = touch ? 1.0 : desktopPx;
    // 鍵盤：焦點在核取框上（`.check-row input[type=checkbox]`），Tab 移得到、空白鍵切換，外框只畫在核取框上。
    return FocusTap.builder(
      onTap: () => onChanged(!value),
      builder: (context, focused) => Semantics(
        checked: value,
        label: title,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => onChanged(!value),
          child: Container(
            constraints: BoxConstraints(minHeight: touch ? 36 : 0),
            alignment: Alignment.centerLeft,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: 2 * k),
                  child: FocusRing(
                    on: focused,
                    radius: TapSizes.radiusXs * 4 / 5 * k,
                    unit: k,
                    child: AnimatedContainer(
                      duration: TapMotion.fast,
                      width: 16 * k,
                      height: 16 * k,
                      decoration: BoxDecoration(
                        color: value ? c.brandFill : c.bg,
                        border: Border.all(color: value ? c.brandFill : c.borderStrong, width: (value ? 1 : 1.5) * k),
                        borderRadius: BorderRadius.circular(TapSizes.radiusXs * 4 / 5 * k),
                      ),
                      child: value ? CustomPaint(painter: _Tick(c.brandFg, scale: k)) : null,
                    ),
                  ),
                ),
                SizedBox(width: 10 * k),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                      ),
                      if (note != null) Text(note!, style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 單獨的核取框：預設是 `.check-row input` 的 16 見方（圓角 4、框 1.5），勾了是主色加白勾；日誌頁的「只看警告与错误」
/// 網頁端是瀏覽器原生的核取框，給 [size] 13。大小、框、圓角、勾都是 CSS 像素（電腦上乘 desktopPx），照 [size] 等比縮。
class TapCheckBox extends StatelessWidget {
  const TapCheckBox({super.key, required this.checked, this.size = 16});

  final bool checked;

  /// 邊長（CSS 像素）。
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    // 框、圓角、勾照 16 見方的那一個等比縮。
    final scale = k * size / 16;
    return AnimatedContainer(
      duration: TapMotion.fast,
      width: size * k,
      height: size * k,
      decoration: BoxDecoration(
        color: checked ? c.brandFill : c.bg,
        border: Border.all(color: checked ? c.brandFill : c.borderStrong, width: (checked ? 1 : 1.5) * scale),
        borderRadius: BorderRadius.circular(TapSizes.radiusXs * 4 / 5 * scale),
      ),
      child: checked ? CustomPaint(painter: _Tick(c.brandFg, scale: scale)) : null,
    );
  }
}

/// 核取框裡的勾：寬 4、高 8 的直角，線寬 2，轉 45 度（網頁端用邊框畫的）。
class _Tick extends CustomPainter {
  _Tick(this.color, {this.scale = 1});

  final Color color;

  /// 電腦上整個勾照 desktopPx 縮（方框是 16 個 CSS 像素）。
  final double scale;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    canvas
      ..translate(size.width / 2, size.height / 2 - scale)
      ..scale(scale)
      ..rotate(math.pi / 4)
      ..drawPath(
        Path()
          ..moveTo(1, -4)
          ..lineTo(1, 4)
          ..lineTo(-3, 4),
        paint,
      );
  }

  @override
  bool shouldRepaint(_Tick old) => old.color != color || old.scale != scale;
}

/// 錯誤（`.form-error`）：淡紅的底、紅字。
class FormError extends StatelessWidget {
  const FormError(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Semantics(
      liveRegion: true,
      child: Container(
        width: double.infinity,
        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
        decoration: BoxDecoration(
          color: c.destructive.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        ),
        child: Text(message, style: TapText.sans(11.6071, height: 18.5714, color: c.destructive)),
      ),
    );
  }
}

/// 登入頁上面那個圖示（`.brand-mark`）：44 見方、圓角 13，主色的淡底與邊框。
class BrandMark extends StatelessWidget {
  const BrandMark(this.icon, {super.key});

  final TapIcon icon;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 44 見方、圖示 22 都是網頁端的固定 CSS 像素：滑鼠操作時乘 desktopPx（電腦上 44，不是 47.4）。
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Container(
      width: 44 * k,
      height: 44 * k,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: c.brandSoft,
        border: Border.all(color: c.brand.withValues(alpha: 0.22), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * 13 / 12 * k),
      ),
      child: TapIconView(icon, size: 22 * k, color: c.brand),
    );
  }
}

/// 轉圈（`LoaderCircle` 加 `.spin`：0.9 秒轉一圈）。
class Spinner extends StatefulWidget {
  const Spinner({super.key, required this.size, required this.color, this.stroke = 2});

  final double size;
  final Color color;

  /// 線寬（多半 2；額度小框「重置次数」裡的是 1.75）。
  final double stroke;

  @override
  State<Spinner> createState() => _SpinnerState();
}

class _SpinnerState extends State<Spinner> with SingleTickerProviderStateMixin {
  late final _turn = AnimationController(vsync: this, duration: const Duration(milliseconds: 900))..repeat();

  @override
  void dispose() {
    _turn.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RotationTransition(
    turns: _turn,
    child: TapIconView(TapIcon.loaderCircle, size: widget.size, color: widget.color, stroke: widget.stroke),
  );
}
