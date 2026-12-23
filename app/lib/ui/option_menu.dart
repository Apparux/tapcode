// 輸入卡底部與新会话頁的設定膠囊，點了在膠囊旁邊浮出選項選單。對應 web/src/OptionMenu.tsx（OptionMenu、Popover、
// SliderBody）、web/src/optionMenu.css、styles.css 的 .option-chip（含 .is-inline、.option-pair、手機的覆寫），
// web/src/menuLevel.tsx 的 useExit（收起時淡出）與 web/src/ArmedButton.tsx（確認鍵出現 0.6 秒後才按得下）。
// 定位照 logic/anchor_place.dart，滑桿的規則照 logic/option_slider.dart。
// 數字照網頁端手機版量的（402×874、觸控、介面縮放 13/14）：選單最窄 215.43、最寬 297.14、內距 4、圓角 14；
// 一項一行 38 高、兩行的至少 48；滑桿的選單固定 297.14 寬、內距 12 14 10。電腦（滑鼠操作）照網頁端 1280×860 量的：
// 寫死的 CSS 像素（內距、框線、圓角、圖示、開關、滑桿的方塊）乘 desktopPx；列高照滑鼠的 `--hit`（一項一行、開關、
// 動作 32，兩行的 32 + 6），確認鍵 30、「确认切换」28；跟著字級的（寬、字、滑桿的高）照觸控的數寫。
// 手機上沒有從底部彈出的面板：選單浮在膠囊上方（上方放不下才往下），點了別處或選了就收起。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show Tooltip;

import '../logic/anchor_place.dart';
import '../logic/option_slider.dart';
import '../theme/color_mix.dart' show MixSpace;
import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import 'controls.dart';
import 'css_lines.dart';
import 'float_portal.dart';
import 'form.dart' show cssPx, hitOf;
import 'icon.dart';
import 'key_focus.dart';
import 'menu_focus.dart';
import 'theme_part.dart';
import 'theme_surface.dart';
import 'ui_scale.dart';

export '../logic/option_slider.dart' show OptionItem;

/// `--u`：手機上的介面縮放（預設的介面字號 13 ÷ 14）。
const _u = 13 / 14;

/// 選單最窄、最寬與滑桿固定寬：手機收斂至更協調精緻的比例，避免覆蓋大半螢幕。
const _menuMinTouch = 176 * _u;
const _menuMaxTouch = 264 * _u;
const _sliderWidthTouch = 252 * _u;
const _menuMinDesktop = 196 * _u;
const _menuMaxDesktop = 292 * _u;
const _sliderWidthDesktop = 272 * _u;

/// 選單的外框（測試與量測用：量它在畫面上的位置與大小，跟網頁端的 `.option-menu` 比）。
const optionMenuKey = ValueKey<String>('option-menu');

const _clear = Color(0x00000000);
const _white = Color(0xffffffff);
const _black = Color(0xff000000);

/// 網頁端的 `font-size: calc(<css> * var(--u)); line-height: <lineHeight>`。
TextStyle _font(
  double css,
  double lineHeight,
  Color color, {
  FontWeight weight = FontWeight.w400,
  bool spacing = true,
}) => TapText.sans(
  css * _u,
  height: css * _u * lineHeight,
  weight: weight,
  color: color,
  letterSpacing: spacing ? null : noSpacing,
);

/// 同一個字級、行高在網頁端一行的高（可以有小數）：選單照內容的高定位、定高，Flutter 把行高取整數會讓兩行的選項、滑桿的
/// 標題與小字各多或少一點，整個選單差 1（網頁端照 scrollHeight 四捨五入），這幾處用 [CssLines] 照它佔高。
double _line(double css, double lineHeight) => css * _u * lineHeight;

/// 觸控的裝置（網頁端的 `(pointer: coarse)`）。
bool get _touchDevice => switch (defaultTargetPlatform) {
  TargetPlatform.iOS || TargetPlatform.android || TargetPlatform.fuchsia => true,
  _ => false,
};

/// 網頁端的 useMobile（web/src/useViewport.ts 的 MOBILE）：寬度 767 以下，或觸控而且高度 500 以下（手機橫放）。
bool _mobile(BuildContext context) {
  final size = MediaQuery.sizeOf(context);
  return size.width <= 767 || (_touchDevice && size.height <= 500);
}

/// 減少動態效果時不播出現、收起的動畫（網頁端 `prefers-reduced-motion: reduce` 拿掉所有動畫與過場）。
bool _reduced(BuildContext context) => MediaQuery.maybeDisableAnimationsOf(context) ?? false;

// ---------------------------------------------------------------------------------------------------------------
// 膠囊

/// 膠囊的樣子（網頁端 `.option-chip` 加上的 class）。
enum ChipLook {
  /// `.option-chip`：帶外框的白底膠囊（新会话頁的项目目录、CLI）。
  plain,

  /// `.option-chip.is-inline`：輸入卡底部、不帶外框，打開時才有淡底色（新会话頁的「配置」）。
  inline,

  /// `.option-chip.is-inline.is-mode`：審批模式；手機僅顯示盾牌圖示，保留模型名稱的空間。
  mode,

  /// `.option-pair > .option-chip.is-inline.is-model`：模型，跟思考強度排成一對（[OptionPair]）：上下各留 5、
  /// 右邊只留 3、沒有箭頭。
  model,

  /// `.option-pair > .option-chip.is-inline.is-effort`：思考強度，小一號、淡一點（打開時也是），左邊只留 3。
  effort,
}

/// 設定膠囊（`.option-chip`）：圖示、目前的值、右邊的小箭頭（打開時轉過來朝上）。選項選單的觸發鍵；
/// 讀不到選項時（例如模型清單還在問）也單獨用它，點了打開 CLI 自己的選單。滑鼠移上去（`@media (hover: hover)`）跟打開時
/// 一樣：帶框的換深一點的框、字變深；不帶框的有淡底色、字變深（思考強度也是：滑過的樣式比它的淡色優先）。圖示與小箭頭照舊淡。
class OptionChip extends StatefulWidget {
  const OptionChip({
    super.key,
    required this.text,
    required this.label,
    this.look = ChipLook.plain,
    this.tight = false,
    this.compactLabel,
    this.danger = false,
    this.leading,
    this.after,
    this.open = false,
    this.expanded,
    this.focused = false,
    this.onTap,
  });

  /// 膠囊上的字：目前的值。
  final String text;

  /// 無障礙的名稱（「审批模式：Manual」）。
  final String label;
  final ChipLook look;

  /// 手機窄列（如新會話頁底行）收緊帶框膠囊的左右內距與圖示間距，讓項目與 CLI 名稱完整顯示。
  final bool tight;

  /// 手機端 `ChipLook.mode` 顯示的緊湊短標籤（例如「手动」「自动」「计划」「跳过」）；
  /// 未提供時維持僅顯示圖示的 32×32 行為，與既有介面與測試完全相容。
  final String? compactLabel;

  /// 高危權限模式（如跳過權限檢查）時以主題危險色高亮膠囊。
  final bool danger;

  /// 字前面的圖示（14 見方：lucide 圖示或 CLI 自己的圖示）。
  final Widget? leading;

  /// 字後面的東西（快速模式的閃電、「· 1M」這類補充）。
  final Widget? after;

  /// 選單打開著（`aria-expanded='true'`）：帶框的換深一點的框、字變深；不帶框的有淡底色；箭頭朝上。
  final bool open;

  /// 無障礙的「已展开／已收起」：選單的觸發鍵才有。
  final bool? expanded;

  /// 用鍵盤移到這裡（`:focus-visible`）：外面一圈焦點框。
  final bool focused;

  /// 是 null 時按不下（`:disabled`：淡到 0.55）。
  final VoidCallback? onTap;

  @override
  State<OptionChip> createState() => _OptionChipState();
}

class _OptionChipState extends State<OptionChip> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final look = widget.look;
    final open = widget.open;
    final onTap = widget.onTap;
    final enabled = onTap != null;
    // 滑過只給滑鼠（`@media (hover: hover)`），停用的不變（`:hover:not(:disabled)`）。
    final hover = _hover && enabled && !UiScale.touchOf(context);
    // 手機（480 以下）：不帶框的左右只留 6（`@media (max-width: 480px)`）。
    final narrow = MediaQuery.sizeOf(context).width <= 480;
    final plain = look == ChipLook.plain;
    // 內距、間隔、框線是寫死的 CSS 像素（電腦上乘 desktopPx）；高度跟著字級。
    final k = cssPx(context);
    final side = (narrow ? 6.0 : 8.0) * k;
    // 思考強度平常與打開時都是淡的（`.option-pair > .option-chip.is-effort` 排在打開的樣式後面，蓋過它）；滑過時
    // `.option-chip.is-inline:hover:not(:disabled)` 比它具體，字照樣變深。高危模式使用主題危險色醒目標示。
    final danger = widget.danger;
    final color = danger
        ? c.destructive
        : (hover ? c.fg : (look == ChipLook.effort ? c.mutedFg : (open ? c.fg : c.fg2)));
    final lit = open || hover;
    final gap = (plain ? (widget.tight ? 3.0 : 5.0) : 4.0) * k;
    final iconMode = look == ChipLook.mode && UiScale.mobileOf(context);
    final compact = iconMode && (widget.compactLabel?.isNotEmpty ?? false);
    final iconOnly = iconMode && !compact;
    final icon = widget.leading;
    final after = widget.after;
    // 主題的掛勾樣式（`[data-part="chip"]`，打開的是 open）：底、框、圓角、字（字色、字體、字距、大小寫）。
    final part = PartScope.resolve(context, [
      PartNode('chip', states: {if (open) 'open'}, hover: hover, disabled: !enabled),
    ]);
    final bgColor = danger
        ? mix(c.destructive, lit ? (theme.dark ? 0.24 : 0.16) : (theme.dark ? 0.16 : 0.10), c.panelBg)
        : (plain ? (theme.dark ? mix(c.fg, 0.06, c.panelBg) : c.panelBg) : (lit ? c.muted : _clear));
    final borderColor = danger
        ? mix(c.destructive, 0.35, _clear)
        : (plain ? (lit ? c.borderStrong : c.border) : _clear);
    final core = BoxDecoration(
      color: bgColor,
      borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      border: Border.all(color: borderColor, width: k),
    );
    final chip = Container(
      // 手機未指定緊湊短標籤時維持單圖示 32×32；指定後顯示緊湊圖示＋短字膠囊。
      width: iconOnly ? 32 * k : null,
      height: iconOnly
          ? 32 * k
          : compact
          ? 30 * k
          : switch (look) {
              ChipLook.plain => 26 * _u,
              ChipLook.model || ChipLook.effort => null,
              _ => 28 * _u,
            },
      padding: iconOnly
          ? EdgeInsets.zero
          : compact
          ? EdgeInsets.symmetric(horizontal: 7 * k)
          : switch (look) {
              ChipLook.plain => EdgeInsets.symmetric(horizontal: (widget.tight ? 6.0 : 9.0) * k),
              ChipLook.model => EdgeInsets.fromLTRB(side, 5 * k, 3 * k, 5 * k),
              ChipLook.effort => EdgeInsets.fromLTRB(3 * k, 5 * k, side, 5 * k),
              _ => EdgeInsets.symmetric(horizontal: side),
            },
      decoration: part.isEmpty
          ? core
          : PartSurface(
              part,
              color: core.color!,
              radius: core.borderRadius as BorderRadius,
              border: core.border as Border,
              current: color,
              scale: k,
            ).decoration(context),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: iconOnly ? MainAxisAlignment.center : MainAxisAlignment.start,
        crossAxisAlignment: look == ChipLook.model ? CrossAxisAlignment.baseline : CrossAxisAlignment.center,
        textBaseline: TextBaseline.alphabetic,
        children: [
          if (iconOnly)
            icon ?? TapIconView(TapIcon.shieldCheck, size: 16 * k, color: color)
          else if (compact) ...[
            icon ?? TapIconView(TapIcon.shieldCheck, size: 14 * k, color: color),
            SizedBox(width: 3 * k),
            Flexible(
              child: Text(
                PartText.text(part, widget.compactLabel!),
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: PartText.style(
                  part,
                  _font(11.5, 1.4, color, weight: danger ? FontWeight.w600 : FontWeight.w500, spacing: false),
                ),
              ),
            ),
          ] else ...[
            if (icon != null) ...[icon, SizedBox(width: gap)],
            Flexible(
              child: Text(
                PartText.text(part, widget.text),
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                // 膠囊是 button：不繼承主題的字距。
                style: PartText.style(part, switch (look) {
                  ChipLook.plain => _font(12, 1.5, color, spacing: false),
                  ChipLook.effort => _font(11, 1.5, color, spacing: false),
                  _ => _font(12.5, 1.5, color, spacing: false),
                }),
              ),
            ),
            if (after != null) ...[SizedBox(width: gap), after],
            // 模型跟思考強度排成一對時不帶箭頭（`.option-pair > .option-chip.is-model .option-caret`）。
            if (look != ChipLook.model) ...[SizedBox(width: gap), _Caret(open: open)],
          ],
        ],
      ),
    );
    final visibleChip = widget.focused
        ? CustomPaint(
            foregroundPainter: FocusRingPainter(c.focusRing, radius: TapSizes.radiusPill, unit: k),
            child: chip,
          )
        : chip;
    return Semantics(
      button: true,
      enabled: enabled,
      expanded: widget.expanded,
      label: widget.label,
      onTap: onTap,
      excludeSemantics: true,
      child: MouseRegion(
        // `cursor: pointer`；停用的是 `not-allowed`。
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.forbidden,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Opacity(
            opacity: enabled ? 1 : 0.55,
            child: iconMode
                ? Tooltip(
                    message: widget.label,
                    excludeFromSemantics: true,
                    waitDuration: const Duration(milliseconds: 600),
                    textStyle: _font(12, 1.5, c.fg),
                    decoration: BoxDecoration(
                      color: c.bg,
                      border: Border.all(color: c.border, width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                    ),
                    child: visibleChip,
                  )
                : visibleChip,
          ),
        ),
      ),
    );
  }
}

/// 模型名稱旁的快速模式標記；以文字基線定位，避免字型行高改變時圖示偏低。
class FastModeIndicator extends StatelessWidget {
  const FastModeIndicator({super.key});

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Semantics(
      label: '快速模式',
      child: _IconBaseline(
        baseline: 10 * k,
        child: TapIconView(TapIcon.zap, size: 12 * k, stroke: 2, color: TapTheme.colorsOf(context).brand),
      ),
    );
  }
}

// SVG 沒有文字基線。直接提供基線，不讓文字佔位的字型度量影響圖示位置。
class _IconBaseline extends SingleChildRenderObjectWidget {
  const _IconBaseline({required this.baseline, required super.child});

  final double baseline;

  @override
  _RenderIconBaseline createRenderObject(BuildContext context) => _RenderIconBaseline(baseline);

  @override
  void updateRenderObject(BuildContext context, _RenderIconBaseline renderObject) {
    if (renderObject.baseline == baseline) return;
    renderObject.baseline = baseline;
    renderObject.markNeedsLayout();
  }
}

class _RenderIconBaseline extends RenderProxyBox {
  _RenderIconBaseline(this.baseline);

  double baseline;

  @override
  double computeDistanceToActualBaseline(TextBaseline baseline) => this.baseline;

  @override
  double computeDryBaseline(BoxConstraints constraints, TextBaseline baseline) => this.baseline;
}

/// 右邊的小箭頭（`.option-caret`）：12 見方、線寬 2；右邊 -3（吃掉一點膠囊的內距）；打開時 180ms 轉過來朝上。
/// 大小與 -3 都是 CSS 像素（電腦上乘 desktopPx）。
class _Caret extends StatelessWidget {
  const _Caret({required this.open});

  final bool open;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return SizedBox(
      width: (12 - 3) * k,
      height: 12 * k,
      child: OverflowBox(
        alignment: Alignment.centerLeft,
        minWidth: 12 * k,
        maxWidth: 12 * k,
        child: AnimatedRotation(
          turns: open ? 0.5 : 0,
          duration: _reduced(context) ? Duration.zero : TapMotion.normal,
          curve: tapEase,
          child: TapIconView(TapIcon.chevronDown, size: 12 * k, stroke: 2, color: c.mutedFg),
        ),
      ),
    );
  }
}

/// 鍵盤移到膠囊上時的焦點框（styles.css 的 `:focus-visible`：外面 2px、離開 2px）；[unit] 是 CSS 像素換成這裡的數。
/// 模型與思考強度排在一起像一個（`.option-pair`）：各自是一個選單，文字底部對齊同一條基線；
/// 放不下時依序截短模型、只保留並截短思考強度，空間不足以安全繪製時整體收起，絕不畫出分配寬度蓋到右側按鈕。
class OptionPair extends StatelessWidget {
  const OptionPair({super.key, required this.model, this.effort});

  final Widget model;
  final Widget? effort;

  @override
  Widget build(BuildContext context) {
    final hasAfter = switch (model) {
      OptionChip(:final after) => after != null,
      OptionMenu(:final after) => after != null,
      _ => false,
    };
    return _OptionPairLayout(unit: cssPx(context), modelHasAfter: hasAfter, children: [model, ?effort]);
  }
}

class _OptionPairLayout extends MultiChildRenderObjectWidget {
  const _OptionPairLayout({required this.unit, required this.modelHasAfter, required super.children});

  final double unit;
  final bool modelHasAfter;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderOptionPair(unit, modelHasAfter);

  @override
  void updateRenderObject(BuildContext context, _RenderOptionPair renderObject) => renderObject
    ..unit = unit
    ..modelHasAfter = modelHasAfter;
}

class _OptionPairParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderOptionPair extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _OptionPairParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _OptionPairParentData> {
  _RenderOptionPair(this._unit, this._modelHasAfter);

  double _unit;
  set unit(double value) {
    if (value == _unit) return;
    _unit = value;
    markNeedsLayout();
  }

  bool _modelHasAfter;
  set modelHasAfter(bool value) {
    if (value == _modelHasAfter) return;
    _modelHasAfter = value;
    markNeedsLayout();
  }

  bool _showModel = true;
  bool _showEffort = true;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _OptionPairParentData) child.parentData = _OptionPairParentData();
  }

  ({bool showModel, bool showEffort, bool modelNaturalFit, bool effortNaturalFit}) _plan(double maxWidth) {
    final model = firstChild!;
    final effort = childAfter(model);
    final modelNatural = model.getMaxIntrinsicWidth(double.infinity);
    final modelMin = math.min(modelNatural, (_modelHasAfter ? 32.0 : 16.0) * _unit);
    if (effort == null) {
      if (maxWidth >= modelNatural) {
        return (showModel: true, showEffort: false, modelNaturalFit: true, effortNaturalFit: false);
      }
      if (maxWidth >= modelMin) {
        return (showModel: true, showEffort: false, modelNaturalFit: false, effortNaturalFit: false);
      }
      return (showModel: false, showEffort: false, modelNaturalFit: true, effortNaturalFit: false);
    }
    final effortNatural = effort.getMaxIntrinsicWidth(double.infinity);
    // 思考強度內距＋邊框＋箭頭約 24–26 * unit，至少保留字與省略號寬度避免內部溢位或只剩孤立箭頭。
    final effortMin = math.min(effortNatural, 38.0 * _unit);
    if (maxWidth >= modelNatural + effortNatural) {
      return (showModel: true, showEffort: true, modelNaturalFit: true, effortNaturalFit: true);
    }
    if (maxWidth >= effortNatural + modelMin) {
      return (showModel: true, showEffort: true, modelNaturalFit: false, effortNaturalFit: true);
    }
    if (maxWidth >= effortMin) {
      return (showModel: false, showEffort: true, modelNaturalFit: true, effortNaturalFit: maxWidth >= effortNatural);
    }
    return (showModel: false, showEffort: false, modelNaturalFit: true, effortNaturalFit: true);
  }

  @override
  double computeMinIntrinsicWidth(double height) => 0;

  @override
  double computeMaxIntrinsicWidth(double height) {
    final model = firstChild;
    if (model == null) return 0;
    final effort = childAfter(model);
    return model.getMaxIntrinsicWidth(height) + (effort?.getMaxIntrinsicWidth(height) ?? 0);
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    final model = firstChild;
    if (model == null) return 0;
    final effort = childAfter(model);
    return math.max(model.getMinIntrinsicHeight(double.infinity), effort?.getMinIntrinsicHeight(double.infinity) ?? 0);
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    final model = firstChild;
    if (model == null) return 0;
    final effort = childAfter(model);
    return math.max(model.getMaxIntrinsicHeight(double.infinity), effort?.getMaxIntrinsicHeight(double.infinity) ?? 0);
  }

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) {
    final model = firstChild;
    if (model == null) return null;
    final effort = childAfter(model);
    if (_showModel) {
      final b = model.getDistanceToActualBaseline(baseline);
      if (b != null) return b + (model.parentData! as _OptionPairParentData).offset.dy;
    }
    if (_showEffort && effort != null) {
      final b = effort.getDistanceToActualBaseline(baseline);
      if (b != null) return b + (effort.parentData! as _OptionPairParentData).offset.dy;
    }
    return null;
  }

  @override
  double? computeDryBaseline(BoxConstraints constraints, TextBaseline baseline) {
    final model = firstChild;
    if (model == null) return null;
    final effort = childAfter(model);
    final plan = _plan(constraints.maxWidth);
    if (plan.showModel && plan.showEffort && effort != null) {
      final ec = BoxConstraints(maxHeight: constraints.maxHeight);
      final es = effort.getDryLayout(ec);
      final mc = BoxConstraints(
        maxWidth: plan.modelNaturalFit ? double.infinity : math.max(0.0, constraints.maxWidth - es.width),
        maxHeight: constraints.maxHeight,
      );
      final mb = model.getDryBaseline(mc, baseline);
      final eb = effort.getDryBaseline(ec, baseline);
      if (mb != null && eb != null) return math.max(mb, eb);
      return mb ?? eb;
    }
    if (plan.showModel) {
      final mc = BoxConstraints(
        maxWidth: plan.modelNaturalFit ? double.infinity : constraints.maxWidth,
        maxHeight: constraints.maxHeight,
      );
      return model.getDryBaseline(mc, baseline);
    }
    if (plan.showEffort && effort != null) {
      final ec = BoxConstraints(
        maxWidth: plan.effortNaturalFit ? double.infinity : constraints.maxWidth,
        maxHeight: constraints.maxHeight,
      );
      return effort.getDryBaseline(ec, baseline);
    }
    return null;
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final model = firstChild;
    if (model == null) return constraints.constrain(Size.zero);
    final effort = childAfter(model);
    final plan = _plan(constraints.maxWidth);
    if (plan.showModel && plan.showEffort && effort != null) {
      final ec = BoxConstraints(maxHeight: constraints.maxHeight);
      final es = effort.getDryLayout(ec);
      final mc = BoxConstraints(
        maxWidth: plan.modelNaturalFit ? double.infinity : math.max(0.0, constraints.maxWidth - es.width),
        maxHeight: constraints.maxHeight,
      );
      final ms = model.getDryLayout(mc);
      final mb = model.getDryBaseline(mc, TextBaseline.alphabetic) ?? ms.height;
      final eb = effort.getDryBaseline(ec, TextBaseline.alphabetic) ?? es.height;
      final base = math.max(mb, eb);
      final h = math.max(base - mb + ms.height, base - eb + es.height);
      return constraints.constrain(Size(ms.width + es.width, h));
    }
    if (plan.showModel) {
      final mc = BoxConstraints(
        maxWidth: plan.modelNaturalFit ? double.infinity : constraints.maxWidth,
        maxHeight: constraints.maxHeight,
      );
      return constraints.constrain(model.getDryLayout(mc));
    }
    if (plan.showEffort && effort != null) {
      final ec = BoxConstraints(
        maxWidth: plan.effortNaturalFit ? double.infinity : constraints.maxWidth,
        maxHeight: constraints.maxHeight,
      );
      return constraints.constrain(effort.getDryLayout(ec));
    }
    return constraints.constrain(Size.zero);
  }

  @override
  void performLayout() {
    final model = firstChild;
    if (model == null) {
      size = constraints.constrain(Size.zero);
      return;
    }
    final effort = childAfter(model);
    final plan = _plan(constraints.maxWidth);
    final prevShowModel = _showModel;
    final prevShowEffort = _showEffort;
    _showModel = plan.showModel;
    _showEffort = plan.showEffort;

    final modelData = model.parentData! as _OptionPairParentData;
    final effortData = effort?.parentData as _OptionPairParentData?;

    if (_showModel && _showEffort && effort != null) {
      effort.layout(BoxConstraints(maxHeight: constraints.maxHeight), parentUsesSize: true);
      model.layout(
        BoxConstraints(
          maxWidth: plan.modelNaturalFit ? double.infinity : math.max(0.0, constraints.maxWidth - effort.size.width),
          maxHeight: constraints.maxHeight,
        ),
        parentUsesSize: true,
      );
      final mb = model.getDistanceToBaseline(TextBaseline.alphabetic) ?? model.size.height;
      final eb = effort.getDistanceToBaseline(TextBaseline.alphabetic) ?? effort.size.height;
      final base = math.max(mb, eb);
      final my = base - mb;
      final ey = base - eb;
      modelData.offset = Offset(0, my);
      effortData!.offset = Offset(model.size.width, ey);
      final h = math.max(my + model.size.height, ey + effort.size.height);
      size = constraints.constrain(Size(model.size.width + effort.size.width, h));
    } else if (_showModel) {
      model.layout(
        BoxConstraints(
          maxWidth: plan.modelNaturalFit ? double.infinity : constraints.maxWidth,
          maxHeight: constraints.maxHeight,
        ),
        parentUsesSize: true,
      );
      effort?.layout(BoxConstraints(maxHeight: constraints.maxHeight), parentUsesSize: true);
      modelData.offset = Offset.zero;
      effortData?.offset = Offset.zero;
      size = constraints.constrain(model.size);
    } else if (_showEffort && effort != null) {
      model.layout(BoxConstraints(maxHeight: constraints.maxHeight), parentUsesSize: true);
      effort.layout(
        BoxConstraints(
          maxWidth: plan.effortNaturalFit ? double.infinity : constraints.maxWidth,
          maxHeight: constraints.maxHeight,
        ),
        parentUsesSize: true,
      );
      modelData.offset = Offset.zero;
      effortData!.offset = Offset.zero;
      size = constraints.constrain(effort.size);
    } else {
      model.layout(BoxConstraints(maxHeight: constraints.maxHeight), parentUsesSize: true);
      effort?.layout(BoxConstraints(maxHeight: constraints.maxHeight), parentUsesSize: true);
      modelData.offset = Offset.zero;
      effortData?.offset = Offset.zero;
      size = constraints.constrain(Size.zero);
    }

    if (prevShowModel != _showModel || prevShowEffort != _showEffort) {
      markNeedsSemanticsUpdate();
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final model = firstChild;
    if (model == null) return;
    final effort = childAfter(model);
    if (_showModel) {
      context.paintChild(model, offset + (model.parentData! as _OptionPairParentData).offset);
    }
    if (_showEffort && effort != null) {
      context.paintChild(effort, offset + (effort.parentData! as _OptionPairParentData).offset);
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final model = firstChild;
    if (model == null) return false;
    final effort = childAfter(model);
    if (_showEffort && effort != null) {
      final effortData = effort.parentData! as _OptionPairParentData;
      if (result.addWithPaintOffset(
        offset: effortData.offset,
        position: position,
        hitTest: (result, transformed) => effort.hitTest(result, position: transformed),
      )) {
        return true;
      }
    }
    if (_showModel) {
      final modelData = model.parentData! as _OptionPairParentData;
      if (result.addWithPaintOffset(
        offset: modelData.offset,
        position: position,
        hitTest: (result, transformed) => model.hitTest(result, position: transformed),
      )) {
        return true;
      }
    }
    return false;
  }

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    final model = firstChild;
    if (model == null) return;
    final effort = childAfter(model);
    if (_showModel) visitor(model);
    if (_showEffort && effort != null) visitor(effort);
  }
}

// ---------------------------------------------------------------------------------------------------------------
// 選單的內容

/// 分成幾段的選單裡的一段（例如模型、思考強度、速度），各自有目前的值與選了要做的事。
class OptionSection {
  const OptionSection({required this.label, this.value, required this.options, required this.onSelect, this.note});

  final String label;
  final String? value;
  final List<OptionItem> options;
  final ValueChanged<String> onSelect;

  /// 這一段底下的小字。
  final String? note;
}

/// 列在選項下面的開關（例如快速模式）：點了切換，選單關掉。
class OptionToggle {
  const OptionToggle({
    required this.label,
    required this.checked,
    required this.onChange,
    this.title,
    this.stay = false,
    this.disabled = false,
  });

  final String label;
  final bool checked;

  /// 說明（網頁端是滑過時的提示；這裡給讀螢幕：例如停用的原因）。
  final String? title;

  /// 切換後選單留著（例如「只用于这个会话」：先切開關，再選項目）。
  final bool stay;

  /// 現在不能切換（例如選的模型不支援快速模式），原因寫在 title。
  final bool disabled;
  final ValueChanged<bool> onChange;
}

/// 列在選項下面、用分隔線隔開的動作，例如打開 CLI 自己的模型選單。
class OptionAction {
  const OptionAction({required this.label, required this.icon, required this.run});

  final String label;
  final TapIcon icon;
  final VoidCallback run;
}

/// 滑桿照 CLI 上的顏色（styles.css 的 `--pixel-accent`、`--pixel-accent-strong`，照 data-harness，不隨主題變）：
/// 方塊亮起來的顏色與把手、確認鍵的底色（白字要夠清楚，所以另外一個深一點的）。
class SliderAccent {
  const SliderAccent({required this.color, required this.strong});

  final Color color;
  final Color strong;
}

/// 照強弱排好的選項畫成像素方塊的滑桿（思考、推理強度）：兩端寫 low、high；`reset` 是放在滑桿外面的那一項
/// （例如「默认」）。拖動、點、左右鍵都只是挑，選單留著；點了別處（或 Enter）才換。`confirm`（會話裡的強度）：
/// 最下面一直有確認鍵，挑的跟現在用的不一樣才按得下去，按了才換；點了別處就是不換。
class OptionSlider {
  const OptionSlider({required this.low, required this.high, required this.accent, this.reset, this.confirm = false});

  final String low;
  final String high;
  final String? reset;
  final bool confirm;
  final SliderAccent accent;
}

// ---------------------------------------------------------------------------------------------------------------
// 選單

/// 輸入卡下方的設定膠囊（參考 codeg）：點開才在膠囊上方列出選項，目前的值打勾，要再點一次才生效，不會一碰就切換。
/// 手機上一項一行（名稱後面接淡色的說明）；危險的選項先在選單裡確認；滑桿照 [OptionSlider]。方向鍵移動、Enter 選、
/// Esc 關閉，關掉後焦點回到原處；用手指打開時不搶輸入框的焦點，鍵盤不收起。
class OptionMenu extends StatefulWidget {
  const OptionMenu({
    super.key,
    required this.label,
    required this.text,
    this.icon,
    this.glyph,
    this.after,
    this.look = ChipLook.plain,
    this.tight = false,
    this.compactLabel,
    this.danger = false,
    this.value,
    this.options = const [],
    this.sections,
    this.compact = false,
    this.toggles = const [],
    this.footer,
    this.actions = const [],
    this.note,
    this.disabled = false,
    this.onSelect,
    this.onOpen,
    this.slider,
    this.controller,
    this.heading,
    this.waiting,
    this.busy,
    this.error,
    this.onDismiss,
    this.holdOpen = false,
    this.protect = false,
  });

  /// 選單名稱，也是膠囊的無障礙名稱，例如「审批模式」。
  final String label;

  /// 膠囊上的字：目前的值。
  final String text;

  /// 膠囊上的圖示；不給就不放（網頁端的 `glyph={null}`）。
  final TapIcon? icon;

  /// 換掉圖示（例如 CLI 自己的圖示，14 見方）。
  final Widget? glyph;

  /// 膠囊上目前的值後面的東西（例如快速模式的閃電）。
  final Widget? after;

  /// 膠囊的樣子（網頁端的 className）。
  final ChipLook look;

  /// 收緊帶框膠囊的內距與間距（透傳至 [OptionChip.tight]）。
  final bool tight;

  /// 手機端 `ChipLook.mode` 顯示的緊湊短標籤（透傳至 [OptionChip.compactLabel]）。
  final String? compactLabel;

  /// 高危權限模式高亮（透傳至 [OptionChip.danger]）。
  final bool danger;
  final String? value;
  final List<OptionItem> options;

  /// 分成幾段的選單：給了就照段列出（不用 options、onSelect）。
  final List<OptionSection>? sections;

  /// 精簡：一項一行只寫名稱（說明放到提示），不寫選單的標題（參考 Claude Code、Cursor 的模型選單）。
  /// 手機上不分選單都一項一行（說明接在名稱後面）。
  final bool compact;
  final List<OptionToggle> toggles;

  /// 開關下方、動作列上方的自訂區塊（例如新會話模型選單內的上下文上限分段選擇器）。
  final Widget? footer;
  final List<OptionAction> actions;

  /// 選單底部的小字，例如計費說明。
  final String? note;
  final bool disabled;

  /// 選了某一項；選的是目前的值也會呼叫，由呼叫端決定要不要送命令。
  final ValueChanged<String>? onSelect;
  final VoidCallback? onOpen;
  final OptionSlider? slider;

  /// 由外面打開、收起（CLI 自己的選單從這顆膠囊彈出，見 web/src/MenuSheet.tsx 的 MenuPopover）。
  final OptionMenuController? controller;

  /// 選了一項、點了外面都不自己收起，由外面決定（CLI 的選單：換到下一層、選好了才收；點外面是替你按 Esc）。
  final bool holdOpen;

  /// 受保護的畫面（CLI 的選單：網頁端 MenuSheet.tsx 的 MenuPopover 寫 data-protected，docs/extensions/security.md 的 S-09）：
  /// 選單這一塊照核心的樣子，主題的 theme.css 碰不到（掛勾 menu 與裡面的掛勾）；設計變數照樣生效。
  final bool protect;

  /// 選單的標題：精簡的選單也寫（CLI 選單的標題，例如「切换模型？」）。
  final String? heading;

  /// 還在等內容（「等待 Claude Code 显示菜单…」，`.option-menu-wait`）：只寫這一行，轉圈。
  final String? waiting;

  /// 正在選的那一項（轉圈，其他項先按不了）。
  final String? busy;

  /// 沒選成的原因（`.option-menu-error`）。
  final String? error;

  /// 使用者自己收起（點外面、按 Esc），不是選了一項：CLI 的選單要替你按 Esc 退出。
  final VoidCallback? onDismiss;

  @override
  State<OptionMenu> createState() => _OptionMenuState();
}

/// 從外面打開、收起選項選單。
class OptionMenuController extends ChangeNotifier {
  bool _open = false;
  bool get isOpen => _open;

  void open() {
    if (_open) return;
    _open = true;
    notifyListeners();
  }

  void close() {
    if (!_open) return;
    _open = false;
    notifyListeners();
  }
}

/// 滑桿登記的「要離開時怎麼辦」（網頁端的 leaveRef）：傳回 true 表示滑桿照挑的換了，先別關。
class SliderLeaveRef {
  bool Function()? current;
}

class _OptionMenuState extends State<OptionMenu> with TickerProviderStateMixin {
  final _portal = FloatPortalController();
  final _chipFocus = FocusNode(debugLabel: 'OptionMenu');
  // 出現（menu-up／menu-in，TapMotion.normal）與收起（menu-out，TapMotion.fast ease-in）。
  late final _enter = AnimationController(vsync: this, duration: TapMotion.normal);
  late final _exit = AnimationController(vsync: this, duration: TapMotion.fast);
  final _leave = SliderLeaveRef();
  var _open = false;

  /// 用鍵盤打開的：焦點放進選單，關掉後回到膠囊。
  var _keyboard = false;

  /// 用手指打開的：不搶輸入框的焦點，鍵盤不收起（網頁端的 coarsePointer）。
  var _coarse = true;
  PointerDeviceKind? _pointer;

  /// 打開前焦點在哪（通常是輸入框），關掉時放回去。
  FocusNode? _previous;

  /// 危險的選項：先在選單裡確認。
  OptionItem? _confirming;
  AppLifecycleListener? _life;
  var _listening = false;

  @override
  void initState() {
    super.initState();
    widget.controller?.addListener(_follow);
    if (widget.controller?.isOpen ?? false) WidgetsBinding.instance.addPostFrameCallback((_) => _follow());
    KeyModality.instance.keyboard.addListener(_modality);
  }

  /// 鍵盤操作與否變了：膠囊拿著焦點時重畫焦點框。
  void _modality() {
    if (mounted && _chipFocus.hasFocus) setState(() {});
  }

  /// 外面打開、收起。
  void _follow() {
    if (!mounted) return;
    final want = widget.controller?.isOpen ?? false;
    if (want && !_open) _show(keyboard: false, force: true);
    if (!want && _open) _close();
  }

  @override
  void didUpdateWidget(OptionMenu old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller?.removeListener(_follow);
      widget.controller?.addListener(_follow);
      // 同一顆膠囊換成由外面控制（CLI 的選單）時，控制器可能已經是打開的：照它開。
      if (widget.controller?.isOpen ?? false) WidgetsBinding.instance.addPostFrameCallback((_) => _follow());
    }
    if (widget.disabled && _open && widget.controller == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.disabled) _close(restore: false);
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 會話切走了（保持掛載、不在眼前）：選單直接拿掉，不留在別的會話上（網頁端換頁的 hashchange 也會關掉）。
    if (!TickerMode.valuesOf(context).enabled && _portal.isShowing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_portal.isShowing) return;
        setState(() => _open = false);
        _hide();
      });
    }
  }

  @override
  void dispose() {
    widget.controller?.removeListener(_follow);
    KeyModality.instance.keyboard.removeListener(_modality);
    _listen(false);
    _enter.dispose();
    _exit.dispose();
    _chipFocus.dispose();
    super.dispose();
  }

  void _show({required bool keyboard, bool force = false}) {
    if (widget.disabled && !force) return;
    widget.onOpen?.call();
    _keyboard = keyboard;
    // 用鍵盤打開時不看這個（焦點一定放進選單）。滑鼠打開的焦點放進選單，輸入卡失焦（網頁端 OptionMenu 在不是觸控的
    // 裝置上 focus 選單）；手指打開的不搶輸入框的焦點。沒有按下的指標時（無障礙的點按、網頁版語意層的點擊、程式打開）
    // 照介面分：電腦當成滑鼠，觸控的裝置不搶，避免網頁版在電腦上打開模型或強度選單時輸入卡仍維持聚焦外框。
    // 記下的指標用過就清掉，下一次沒有指標時不沿用。
    final pointer = _pointer;
    _pointer = null;
    _coarse = pointer == null ? UiScale.touchOf(context) : pointer == PointerDeviceKind.touch;
    _previous = FocusManager.instance.primaryFocus;
    _exit
      ..stop()
      ..value = 0;
    setState(() => _open = true);
    if (!_portal.isShowing) {
      _confirming = null;
      _leave.current = null;
      _portal.show();
      _listen(true);
    }
    if (_reduced(context)) {
      _enter.value = 1;
    } else {
      _enter.forward(from: 0);
    }
  }

  void _close({bool restore = true}) {
    if (!_open) return;
    setState(() => _open = false);
    final target = _keyboard ? _chipFocus : _previous;
    if (restore && target != null && target.context != null) target.requestFocus();
    if (_reduced(context)) {
      _hide();
      return;
    }
    // 收起時再留 120ms 淡出（menuLevel.tsx 的 useExit）；這段時間點不到，下面的頁面馬上能點。
    _exit.forward(from: 0).whenComplete(() {
      if (mounted && !_open) _hide();
    });
  }

  void _hide() {
    if (_portal.isShowing) _portal.hide();
    _listen(false);
    _confirming = null;
    _leave.current = null;
  }

  /// 打開期間：輸入框還握著焦點時（手機）也要能用 Esc 關閉，而且 Esc 不能傳到輸入卡去中斷 CLI；切到別的 App
  /// （網頁端的 window blur）時關掉。
  void _listen(bool on) {
    if (on == _listening) return;
    _listening = on;
    if (on) {
      FocusManager.instance.addEarlyKeyEventHandler(_escape);
      _life = AppLifecycleListener(onInactive: () => _close(restore: false));
    } else {
      FocusManager.instance.removeEarlyKeyEventHandler(_escape);
      _life?.dispose();
      _life = null;
    }
  }

  KeyEventResult _escape(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) return KeyEventResult.ignored;
    // 確認畫面先退回清單，再按一次才關。
    if (_confirming != null) {
      setState(() => _confirming = null);
    } else {
      _dismiss();
    }
    return KeyEventResult.handled;
  }

  KeyEventResult _chipKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowUp || key == LogicalKeyboardKey.arrowDown) {
      if (!_open) _show(keyboard: true);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter || key == LogicalKeyboardKey.space) {
      _open ? _close(restore: false) : _show(keyboard: true);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 使用者自己收起（點外面、Esc、再點一次膠囊）：外面控制的選單由外面決定怎麼收（CLI 的選單要按 Esc）。
  void _dismiss({bool restore = true}) {
    final dismiss = widget.onDismiss;
    if (dismiss != null) {
      dismiss();
      if (widget.holdOpen) return;
    }
    _close(restore: restore);
  }

  void _pick(VoidCallback action) {
    // CLI 的選單：選了不自己收起（換到下一層、選好了才由外面收）。
    if (!widget.holdOpen) _close();
    action();
  }

  void _choose(OptionItem option) {
    if (option.danger != null && option.value != widget.value) {
      setState(() => _confirming = option);
    } else {
      _pick(() => widget.onSelect?.call(option.value));
    }
  }

  /// 點了選單外面：滑桿挑了別的一級時，新会话頁照挑的換；會話裡的強度要按確認鍵，點了別處就是不換。
  void _away() {
    if (widget.slider != null && (_leave.current?.call() ?? false)) return;
    _dismiss();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final glyph =
        widget.glyph ??
        (widget.icon == null
            ? null
            : TapIconView(widget.icon!, size: 14 * cssPx(context), color: widget.danger ? c.destructive : c.mutedFg));
    // 焦點框只在用鍵盤操作時畫（`:focus-visible`，ui/key_focus.dart 的 KeyModality）。
    final focused = _chipFocus.hasFocus && KeyModality.instance.keyboard.value;
    return FloatPortal.layoutBuilder(
      controller: _portal,
      overlayChildBuilder: _layer,
      onPop: () => _confirming != null ? setState(() => _confirming = null) : _dismiss(),
      // 點膠囊、點選單都不讓輸入框失去焦點（網頁端在 pointerdown 擋掉預設動作）。
      child: TextFieldTapRegion(
        child: Focus(
          focusNode: _chipFocus,
          canRequestFocus: !widget.disabled,
          onFocusChange: (_) => setState(() {}),
          onKeyEvent: _chipKey,
          child: Listener(
            onPointerDown: (event) => _pointer = event.kind,
            child: OptionChip(
              text: widget.text,
              label: '${widget.label}：${widget.text}',
              look: widget.look,
              tight: widget.tight,
              compactLabel: widget.compactLabel,
              danger: widget.danger,
              leading: glyph,
              after: widget.after,
              open: _open,
              expanded: _open,
              focused: focused,
              onTap: widget.disabled && !_open ? null : () => _open ? _dismiss(restore: false) : _show(keyboard: false),
            ),
          ),
        ),
      ),
    );
  }

  /// 浮在 Overlay 上的那一層：蓋滿畫面的透明遮罩（點了收起）與貼著膠囊的選單。
  Widget _layer(BuildContext context, OverlayChildLayoutInfo info) {
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final overlay = info.overlaySize;
    // 選單在整個 Overlay 上，避開狀態列、底部安全區與鍵盤（含上方的完成列）。
    final insets = FloatHost.verticalInsetsOf(context);
    final top = math.min(overlay.height, insets.top);
    final bottom = (MediaQuery.sizeOf(context).height - insets.bottom).clamp(top, overlay.height);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final minWidth = touch ? _menuMinTouch : _menuMinDesktop;
    final maxWidth = touch ? _menuMaxTouch : _menuMaxDesktop;
    final sliderWidth = touch ? _sliderWidthTouch : _sliderWidthDesktop;
    final widest = math.min(maxWidth, overlay.width - 16 * k);
    final sliderFixed = math.min(sliderWidth, overlay.width - 16 * k);
    final slider = widget.slider;
    return Positioned.fill(
      child: IgnorePointer(
        ignoring: !_open,
        child: TextFieldTapRegion(
          // 選單開著時擋掉後面的語意（網頁版的語意層、iOS 的無障礙樹只剩選單）。原生平台要選單接在宿主底下才擋
          // （FloatPortal）：接在膠囊底下時，擋掉之前畫的東西也擋掉膠囊，選單跟著從樹裡拿掉，iOS 的 VoiceOver 讀不到
          // （否則 iOS 上選單打開時無障礙樹會變成空的）。
          child: BlockSemantics(
            blocking: kIsWeb || FloatPortal.dockedOf(context),
            child: Stack(
              children: [
                // 點外面關閉：等手指放開（tap）才關，避免同一下又點到底下的東西。
                Positioned.fill(
                  child: ExcludeSemantics(
                    child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: _away),
                  ),
                ),
                Positioned.fill(
                  child: _Anchored(
                    anchor: anchor,
                    visible: (top: top, bottom: bottom),
                    unit: k,
                    minWidth: slider == null ? minWidth : 0,
                    maxWidth: widest,
                    fixedWidth: slider == null ? null : sliderFixed,
                    // 換成確認畫面時大小會變，重新定位（網頁端 useAnchorPlace 的 deps）。
                    generation: _confirming?.value,
                    enter: _enter,
                    exit: _exit,
                    // 主題寫了 --panel-backdrop 時選單後面是毛玻璃（`.option-menu` 的 backdrop-filter）。
                    backdrop: ThemePaints.of(context).backdrop,
                    backdropRadius: BorderRadius.circular(TapSizes.radiusMd * 1.1 * k),
                    // CLI 的選單受保護（[OptionMenu.protect]）：選單照核心的樣子。一直包著（不保護時什麼都不做），樹的形狀不跟著換。
                    child: ThemeProtected(
                      enabled: widget.protect,
                      child: _MenuPanel(
                        menu: widget,
                        phone: _mobile(context),
                        widest: slider == null ? widest : sliderFixed,
                        confirming: _confirming,
                        keyboard: _keyboard,
                        coarse: _coarse,
                        leave: _leave,
                        onChoose: _choose,
                        onPick: _pick,
                        onClose: ({bool restore = true}) => _close(restore: restore),
                        onBack: () => setState(() => _confirming = null),
                      ),
                    ),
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

/// 選單擺在哪：先照內容量出寬高，再照 anchorPlace 貼在膠囊上方（或下方）；出現、收起的動畫也在這裡畫
/// （往上展開的從左下角長出來，往下的從左上角）。
class _Anchored extends SingleChildRenderObjectWidget {
  const _Anchored({
    required this.anchor,
    required this.visible,
    required this.unit,
    required this.minWidth,
    required this.maxWidth,
    required this.fixedWidth,
    required this.generation,
    required this.enter,
    required this.exit,
    this.backdrop,
    this.backdropRadius = BorderRadius.zero,
    required super.child,
  });

  /// 膠囊在 Overlay 裡的位置。
  final Rect anchor;
  final ({double top, double bottom}) visible;

  /// 一個 CSS 像素是這裡的多少（電腦上 desktopPx）：離膠囊 6、離畫面邊 8 都照 CSS 像素算。
  final double unit;
  final double minWidth;
  final double maxWidth;

  /// 固定的寬（滑桿的選單）；null 是照內容（`width: max-content`）。
  final double? fixedWidth;

  /// 換了就重新定位；沒換時內容變高、變矮，位置照舊（網頁端只在 deps 變了才重新定位）。
  final Object? generation;
  final Animation<double> enter;
  final Animation<double> exit;

  /// 選單後面的毛玻璃（主題的 --panel-backdrop；沒有是 null）與選單的圓角。
  final ThemeBackdrop? backdrop;
  final BorderRadius backdropRadius;

  @override
  _RenderAnchored createRenderObject(BuildContext context) => _RenderAnchored(
    anchor: anchor,
    visible: visible,
    unit: unit,
    minWidth: minWidth,
    maxWidth: maxWidth,
    fixedWidth: fixedWidth,
    generation: generation,
    enter: enter,
    exit: exit,
    backdrop: backdrop,
    backdropRadius: backdropRadius,
  );

  @override
  void updateRenderObject(BuildContext context, _RenderAnchored renderObject) {
    renderObject
      ..anchor = anchor
      ..visible = visible
      ..unit = unit
      ..minWidth = minWidth
      ..maxWidth = maxWidth
      ..fixedWidth = fixedWidth
      ..generation = generation
      ..enter = enter
      ..exit = exit
      ..backdrop = backdrop
      ..backdropRadius = backdropRadius;
  }
}

class _RenderAnchored extends RenderBox with RenderObjectWithChildMixin<RenderBox> {
  _RenderAnchored({
    required Rect anchor,
    required ({double top, double bottom}) visible,
    required double unit,
    required double minWidth,
    required double maxWidth,
    required double? fixedWidth,
    required Object? generation,
    required Animation<double> enter,
    required Animation<double> exit,
    this._backdrop,
    this._backdropRadius = BorderRadius.zero,
  }) {
    _anchor = anchor;
    _visible = visible;
    _unit = unit;
    _minWidth = minWidth;
    _maxWidth = maxWidth;
    _fixedWidth = fixedWidth;
    _generation = generation;
    _enter = enter;
    _exit = exit;
  }

  late Rect _anchor;
  set anchor(Rect value) {
    if (value == _anchor) return;
    _anchor = value;
    markNeedsLayout();
  }

  late ({double top, double bottom}) _visible;
  set visible(({double top, double bottom}) value) {
    if (value == _visible) return;
    _visible = value;
    markNeedsLayout();
  }

  late double _unit;
  set unit(double value) {
    if (value == _unit) return;
    _unit = value;
    markNeedsLayout();
  }

  late double _minWidth;
  set minWidth(double value) {
    if (value == _minWidth) return;
    _minWidth = value;
    markNeedsLayout();
  }

  late double _maxWidth;
  set maxWidth(double value) {
    if (value == _maxWidth) return;
    _maxWidth = value;
    markNeedsLayout();
  }

  late double? _fixedWidth;
  set fixedWidth(double? value) {
    if (value == _fixedWidth) return;
    _fixedWidth = value;
    markNeedsLayout();
  }

  late Object? _generation;
  set generation(Object? value) {
    if (value == _generation) return;
    _generation = value;
    markNeedsLayout();
  }

  late Animation<double> _enter;
  set enter(Animation<double> value) {
    if (value == _enter) return;
    if (attached) _enter.removeListener(markNeedsPaint);
    _enter = value;
    if (attached) _enter.addListener(markNeedsPaint);
    markNeedsPaint();
  }

  late Animation<double> _exit;
  set exit(Animation<double> value) {
    if (value == _exit) return;
    if (attached) _exit.removeListener(markNeedsPaint);
    _exit = value;
    if (attached) _exit.addListener(markNeedsPaint);
    markNeedsPaint();
  }

  ThemeBackdrop? _backdrop;
  set backdrop(ThemeBackdrop? value) {
    if (value == _backdrop) return;
    final had = _backdrop != null;
    _backdrop = value;
    if (had != (value != null)) markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  BorderRadius _backdropRadius;
  set backdropRadius(BorderRadius value) {
    if (value == _backdropRadius) return;
    _backdropRadius = value;
    markNeedsPaint();
  }

  AnchorPlace? _place;
  Object? _placedFor;
  final _opacityLayer = LayerHandle<OpacityLayer>();
  final _transformLayer = LayerHandle<TransformLayer>();
  final _backdropTransform = LayerHandle<TransformLayer>();
  final _backdropLayers = BackdropLayers();

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _enter.addListener(markNeedsPaint);
    _exit.addListener(markNeedsPaint);
  }

  @override
  void detach() {
    _enter.removeListener(markNeedsPaint);
    _exit.removeListener(markNeedsPaint);
    super.detach();
  }

  @override
  void dispose() {
    _opacityLayer.layer = null;
    _transformLayer.layer = null;
    _backdropTransform.layer = null;
    _backdropLayers.clear();
    super.dispose();
  }

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! BoxParentData) child.parentData = BoxParentData();
  }

  @override
  bool get sizedByParent => true;

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;

  @override
  bool get alwaysNeedsCompositing => child != null;

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) return;
    // 寬：照內容（max-content），夾在最窄與最寬之間（兩者衝突時最窄的優先，跟 CSS 一樣）。
    final width = _fixedWidth ?? math.max(_minWidth, math.min(child.getMaxIntrinsicWidth(double.infinity), _maxWidth));
    // 先不限高排一次，量內容有多高。網頁端拿 scrollHeight（內距加內容、不含上下 1px 的框，四捨五入成整數）當
    // 內容的高度，max-height 卻連框一起算，所以每個選單都比內容矮 2px、可以捲 2px；這裡照做，畫出來才一樣。
    // 位置照 CSS 像素算（離膠囊 6、離安全區 8、往下展開的門檻 240），算完再換回這裡的數。
    final u = _unit;
    child.layout(BoxConstraints.tightFor(width: width), parentUsesSize: true);
    final natural = ((child.size.height - 2 * u) / u).roundToDouble();
    final key = (_anchor, _visible, size.width, width, _generation, u);
    var place = _place;
    if (place == null || key != _placedFor) {
      final css = anchorPlace(
        rect: (top: _anchor.top / u, bottom: _anchor.bottom / u, left: _anchor.left / u),
        natural: natural,
        width: width / u,
        visible: (top: _visible.top / u, bottom: _visible.bottom / u),
        shift: 0,
        clientWidth: size.width / u,
      );
      place = _place = AnchorPlace(left: css.left * u, top: css.top * u, height: css.height * u, down: css.down);
      _placedFor = key;
    }
    child.layout(
      BoxConstraints(minWidth: width, maxWidth: width, maxHeight: math.max(0.0, place.height)),
      parentUsesSize: true,
    );
    (child.parentData! as BoxParentData).offset = Offset(place.left, place.top);
  }

  /// 出現：淡入、從 0.97 放大、往上展開的從下面 4px 升上來（menu-up），往下的從上面 4px 落下來（menu-in）；
  /// 收起：淡出、縮到 0.98（menu-out）。
  ({double opacity, Matrix4 transform}) get _motion {
    final child = this.child!;
    final offset = (child.parentData! as BoxParentData).offset;
    final down = _place?.down ?? false;
    final origin = offset + Offset(0, down ? 0 : child.size.height);
    final double opacity;
    final double scale;
    final double shift;
    if (_exit.value > 0) {
      final t = Curves.easeIn.transform(_exit.value);
      opacity = 1 - t;
      scale = 1 - 0.02 * t;
      shift = 0;
    } else {
      final t = tapEase.transform(_enter.value);
      opacity = t;
      scale = 0.97 + 0.03 * t;
      shift = (down ? -4 : 4) * _unit * (1 - t);
    }
    final transform = Matrix4.identity()
      ..translateByDouble(origin.dx, origin.dy, 0, 1)
      ..scaleByDouble(scale, scale, 1, 1)
      ..translateByDouble(0, shift, 0, 1)
      ..translateByDouble(-origin.dx, -origin.dy, 0, 1);
    return (opacity: opacity.clamp(0.0, 1.0), transform: transform);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child == null || _place == null) return;
    final motion = _motion;
    final childOffset = (child.parentData! as BoxParentData).offset;
    // 毛玻璃畫在淡入那一層外面（放在裡面讀不到背後的畫面），模糊跟著淡入的進度（見 ui/theme_surface.dart 的 PanelBackdrop）。
    final backdrop = _backdrop;
    if (backdrop != null && motion.opacity > 0) {
      _backdropTransform.layer = context.pushTransform(
        true,
        offset,
        motion.transform,
        (context, offset) =>
            _backdropLayers.paint(context, offset + childOffset, child.size, _backdropRadius, backdrop, motion.opacity),
        oldLayer: _backdropTransform.layer,
      );
    } else {
      _backdropTransform.layer = null;
      _backdropLayers.clear();
    }
    _opacityLayer.layer = context.pushOpacity(offset, (motion.opacity * 255).round(), (context, offset) {
      _transformLayer.layer = context.pushTransform(
        needsCompositing,
        offset,
        motion.transform,
        (context, offset) => context.paintChild(child, offset + childOffset),
        oldLayer: _transformLayer.layer,
      );
    }, oldLayer: _opacityLayer.layer);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final child = this.child;
    if (child == null || _place == null) return false;
    final childOffset = (child.parentData! as BoxParentData).offset;
    return result.addWithPaintTransform(
      transform: _motion.transform,
      position: position,
      hitTest: (result, position) => result.addWithPaintOffset(
        offset: childOffset,
        position: position,
        hitTest: (result, position) => child.hitTest(result, position: position),
      ),
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    final childOffset = (child.parentData! as BoxParentData).offset;
    transform
      ..multiply(_motion.transform)
      ..translateByDouble(childOffset.dx, childOffset.dy, 0, 1);
  }
}

/// 選單本身（網頁端的 Popover）：清單（或分段）、開關、動作、小字；危險的選項換成確認畫面；滑桿另見
/// [OptionSliderBody]。用鍵盤時方向鍵在各項之間移動、數字鍵直接選第幾項。
class _MenuPanel extends StatefulWidget {
  const _MenuPanel({
    required this.menu,
    required this.phone,
    required this.widest,
    required this.confirming,
    required this.keyboard,
    required this.coarse,
    required this.leave,
    required this.onChoose,
    required this.onPick,
    required this.onClose,
    required this.onBack,
  });

  final OptionMenu menu;

  /// 手機（網頁端的 useMobile）：一項一行，名稱後面接淡色的說明，不寫選單的標題。
  final bool phone;

  /// 選單最寬多少（名稱太長時截短，不把說明擠出去）。
  final double widest;
  final OptionItem? confirming;
  final bool keyboard;
  final bool coarse;
  final SliderLeaveRef leave;
  final ValueChanged<OptionItem> onChoose;
  final ValueChanged<VoidCallback> onPick;
  final void Function({bool restore}) onClose;
  final VoidCallback onBack;

  @override
  State<_MenuPanel> createState() => _MenuPanelState();
}

class _MenuPanelState extends State<_MenuPanel> {
  final _box = FocusNode(debugLabel: 'OptionMenu 选单');
  final _handle = FocusNode(debugLabel: 'OptionMenu 滑桿');

  /// 各項（選項、開關、動作）的焦點，照畫的順序；`_used` 是這一次畫了幾項。
  final _nodes = <FocusNode>[];
  var _used = 0;
  FocusNode? _checked;

  @override
  void initState() {
    super.initState();
    // 定好位置（看得見）才放焦點：用鍵盤打開時放在打勾的那一項（滑桿放在滑桿上）；電腦用滑鼠打開時放在選單上，
    // 方向鍵才有作用；手機不搶焦點，鍵盤不收起。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final slider = widget.menu.slider != null;
      if (widget.keyboard || (slider && !widget.coarse)) {
        if (slider) {
          _handle.requestFocus();
          return;
        }
        (_checked ?? (_used > 0 ? _nodes.first : null))?.requestFocus();
      } else if (!widget.coarse) {
        _box.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _box.dispose();
    _handle.dispose();
    for (final node in _nodes) {
      node.dispose();
    }
    super.dispose();
  }

  FocusNode _next() {
    if (_used == _nodes.length) _nodes.add(FocusNode(debugLabel: 'OptionMenu 第 ${_used + 1} 项'));
    return _nodes[_used++];
  }

  void _move({int step = 0, bool first = false, bool last = false}) {
    final list = [
      for (final node in _nodes.take(_used))
        if (node.canRequestFocus && node.context != null) node,
    ];
    if (list.isEmpty) return;
    final index = list.indexOf(FocusManager.instance.primaryFocus ?? _box);
    final next = first
        ? 0
        : last
        ? list.length - 1
        : index < 0
        ? (step > 0 ? 0 : list.length - 1)
        : (index + step + list.length) % list.length;
    list[next].requestFocus();
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final menu = widget.menu;
    if (key == LogicalKeyboardKey.arrowDown) {
      _move(step: 1);
    } else if (key == LogicalKeyboardKey.arrowUp) {
      _move(step: -1);
    } else if (key == LogicalKeyboardKey.home) {
      _move(first: true);
    } else if (key == LogicalKeyboardKey.end) {
      _move(last: true);
    } else if (_digit(key) case final digit?) {
      // 數字鍵直接選第幾項。
      if (widget.confirming != null || menu.sections != null || menu.slider != null) return KeyEventResult.ignored;
      if (digit > menu.options.length) return KeyEventResult.ignored;
      widget.onChoose(menu.options[digit - 1]);
    } else if (key == LogicalKeyboardKey.tab) {
      // 焦點照常移到下一個；選單收起，焦點不放回去。
      widget.onClose(restore: false);
      return KeyEventResult.ignored;
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  static int? _digit(LogicalKeyboardKey key) {
    const keys = [
      LogicalKeyboardKey.digit1,
      LogicalKeyboardKey.digit2,
      LogicalKeyboardKey.digit3,
      LogicalKeyboardKey.digit4,
      LogicalKeyboardKey.digit5,
      LogicalKeyboardKey.digit6,
      LogicalKeyboardKey.digit7,
      LogicalKeyboardKey.digit8,
      LogicalKeyboardKey.digit9,
    ];
    final index = keys.indexOf(key);
    return index < 0 ? null : index + 1;
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final menu = widget.menu;
    final slider = menu.slider;
    _used = 0;
    _checked = null;
    final Widget body;
    if (slider != null) {
      body = OptionSliderBody(
        label: menu.label,
        value: menu.value,
        options: menu.options,
        slider: slider,
        confirm: slider.confirm,
        focusNode: _handle,
        leave: widget.leave,
        onDecline: () => widget.onClose(),
        onPick: (next) => widget.onPick(() => menu.onSelect?.call(next)),
        // 開關（只用于这个会话）放在確認鍵上面：先設好，最後按確認。
        children: _toggles(c, slider: true),
      );
    } else if (widget.confirming case final confirming?) {
      body = _confirm(c, confirming);
    } else {
      body = _list(c);
    }
    final k = cssPx(context);
    return Focus(
      focusNode: _box,
      onKeyEvent: _key,
      // 主題的掛勾樣式（`[data-part="menu"]`，`.option-menu`）。
      child: ThemePart(
        part: 'menu',
        effects: false,
        builder: (context, part) {
          final surface = PartSurface(
            part,
            paint: ThemePaints.of(context).panel,
            color: c.panelBg,
            border: Border.all(color: c.border, width: k),
            radius: BorderRadius.circular(TapSizes.radiusMd * 1.1 * k),
            shadows: theme.shadows.shadowOverlay,
            inset: theme.shadows.overlayInset,
            current: c.fg,
            scale: k,
          );
          final outer = surface.radius?.topLeft.x ?? TapSizes.radiusMd * 1.1 * k;
          return Container(
            key: optionMenuKey,
            // 底照 --panel-bg（主題包可以是漸層、圖檔或半透明，見 ui/theme_surface.dart）。
            decoration: surface.decoration(context),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(innerRadius(outer, k)),
              child: SingleChildScrollView(
                padding: slider != null ? EdgeInsets.fromLTRB(0, 9 * k, 0, 8 * k) : EdgeInsets.all(3.5 * k),
                child: body,
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _list(TapColors c) {
    final menu = widget.menu;
    final phone = widget.phone;
    // 手機上一項一行：名稱後面接淡色的說明（放不下的截掉），不寫選單標題，避免鍵盤開著時選單過高佔滿可視區。
    // 分段的選單照舊。
    final oneLine = menu.compact || (phone && menu.sections == null);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    // 一行的那段淡色小字：CLI 給的補充（模型），手機上沒有時用說明。
    String? inline(OptionItem option) => option.detail ?? (phone ? option.description : null);
    Widget item(OptionItem option, bool checked, VoidCallback run) =>
        _item(c, option, checked: checked, oneLine: oneLine, detail: oneLine ? inline(option) : null, run: run);
    final hasAbove =
        menu.sections != null ||
        menu.heading != null ||
        !oneLine ||
        menu.waiting != null ||
        menu.options.isNotEmpty ||
        menu.error != null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (menu.sections case final sections?)
          for (final (index, section) in sections.indexed) ...[
            if (index > 0) const _Separator(),
            _Label(section.label),
            for (final option in section.options)
              item(option, option.value == section.value, () => widget.onPick(() => section.onSelect(option.value))),
            if (section.note != null) _Note(section.note!),
          ]
        else ...[
          if (menu.heading != null) _Label(menu.heading!) else if (!oneLine) _Label(menu.label),
          if (menu.waiting case final waiting?)
            // `.option-menu-wait`：還在等 CLI 畫出選單。
            Semantics(
              liveRegion: true,
              child: Container(
                constraints: BoxConstraints(minHeight: hitOf(context)),
                padding: EdgeInsets.symmetric(horizontal: 10 * k),
                child: Row(
                  children: [
                    Spinner(size: 14 * k, color: c.mutedFg),
                    SizedBox(width: 8 * k),
                    Flexible(child: Text(waiting, style: _font(13, 1.5, c.mutedFg))),
                  ],
                ),
              ),
            )
          else
            for (final option in menu.options) item(option, option.value == menu.value, () => widget.onChoose(option)),
          if (menu.error case final error?)
            Padding(
              padding: EdgeInsets.fromLTRB(10 * k, 4 * k, 10 * k, 2 * k),
              child: Semantics(liveRegion: true, child: Text(error, style: _font(12, 1.5, c.destructive))),
            ),
        ],
        ..._toggles(c, slider: false, separated: hasAbove),
        if (menu.footer case final footer?) ...[if (hasAbove || menu.toggles.isNotEmpty) const _Separator(), footer],
        if (menu.actions.isNotEmpty && (hasAbove || menu.toggles.isNotEmpty || menu.footer != null)) const _Separator(),
        for (final action in menu.actions)
          _MenuRow(
            focusNode: _next(),
            minHeight: touch ? 33 : 30 * _u,
            label: action.label,
            onTap: () => widget.onPick(action.run),
            builder: (highlighted) => Padding(
              padding: EdgeInsets.symmetric(horizontal: 9 * k),
              child: Row(
                children: [
                  TapIconView(action.icon, size: 14 * k, color: c.mutedFg),
                  SizedBox(width: 8 * k),
                  Flexible(
                    child: Text(action.label, style: _font(touch ? 12.2 : 12.5, 1.45, highlighted ? c.fg : c.fg2)),
                  ),
                ],
              ),
            ),
          ),
        if (menu.note != null) _Note(menu.note!),
      ],
    );
  }

  /// 一項（`.option-menu-item`）：名稱（危險的是紅字）加說明；一行的時候說明接在名稱後面、放不下的截掉。
  /// 目前的值右邊打勾。
  Widget _item(
    TapColors c,
    OptionItem option, {
    required bool checked,
    required bool oneLine,
    required String? detail,
    required VoidCallback run,
  }) {
    final node = _next();
    if (checked) _checked = node;
    final busy = widget.menu.busy;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    // 一項是 button（`.option-menu-item`）：名稱與說明不繼承主題的字距。
    final nameSize = touch ? 12.5 : 13.0;
    final descSize = touch ? 11.2 : 11.6;
    final name = _font(
      nameSize,
      1.35,
      option.disabled
          ? c.mutedFg
          : option.danger != null
          ? c.destructive
          : c.fg,
      weight: checked ? FontWeight.w600 : FontWeight.w500,
      spacing: false,
    );
    // 名稱後面的標記（`.option-menu-tag`：CLI 標了預設的寫「默认」）。
    final Widget title = option.tag == null
        ? Text(option.label, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: name)
        : Text.rich(
            TextSpan(
              children: [
                TextSpan(text: option.label),
                WidgetSpan(child: SizedBox(width: 6 * k)),
                WidgetSpan(
                  alignment: PlaceholderAlignment.middle,
                  child: Container(
                    padding: EdgeInsets.symmetric(horizontal: 5 * k),
                    decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(4.5 * k)),
                    child: Text(
                      option.tag!,
                      style: _font(10.5, 1.45, c.mutedFg, weight: FontWeight.w500, spacing: false),
                    ),
                  ),
                ),
              ],
            ),
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: name,
          );
    final Widget content;
    if (detail != null) {
      // `.has-detail`：名稱照自己的寬（太長才截短），說明拿剩下的。
      content = Row(
        children: [
          ConstrainedBox(
            // 選單最寬扣掉框 2、內距 7、這一項的左右內距 38 與間隔 7（都是 CSS 像素）。
            constraints: BoxConstraints(maxWidth: math.max(0.0, widget.widest - (2 + 7 + 38 + 7) * k)),
            child: title,
          ),
          SizedBox(width: 7 * k),
          Flexible(
            child: Text(
              detail,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: _font(descSize, 1.45, c.mutedFg, spacing: false),
            ),
          ),
        ],
      );
    } else {
      // 兩行的（電腦上的審批模式）：名稱與說明維持細緻行距。
      content = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CssLines(
            lineHeight: _line(nameSize, 1.35),
            child: option.tag != null ? title : Text(option.label, style: name),
          ),
          if (!oneLine && option.description != null) ...[
            SizedBox(height: 1.5 * k),
            CssLines(
              lineHeight: _line(descSize, 1.42),
              child: Text(option.description!, style: _font(descSize, 1.42, c.mutedFg, spacing: false)),
            ),
          ],
        ],
      );
    }
    // 正在選某一項（CLI 的選單）：那一項轉圈，其他項先按不了、淡一點（`.option-menu-item:disabled`）。
    final enabled = busy == null && !option.disabled;
    final row = _MenuRow(
      focusNode: node,
      minHeight: touch ? (oneLine ? 33 : 42) : (oneLine ? 30 * _u : 38 * _u),
      label: option.label,
      value: switch ((option.tag, option.description ?? option.detail)) {
        (final tag?, final desc?) => '$tag · $desc',
        (final tag?, null) => tag,
        (null, final desc) => desc,
      },
      checked: checked,
      selectedTint: checked,
      enabled: enabled,
      onTap: enabled ? run : () {},
      builder: (_) => SizedBox(
        width: double.infinity,
        child: Stack(
          children: [
            Padding(
              padding: oneLine
                  ? EdgeInsets.fromLTRB(9 * k, 0, 29 * k, 0)
                  : EdgeInsets.fromLTRB(9 * k, 5.5 * k, 29 * k, 5.5 * k),
              child: content,
            ),
            if (busy == option.value)
              Positioned(
                top: 0,
                bottom: 0,
                right: 9 * k,
                child: Center(
                  child: Spinner(size: 13.5 * k, color: c.brand),
                ),
              )
            else if (checked)
              Positioned(
                top: 0,
                bottom: 0,
                right: 9 * k,
                child: Center(
                  child: TapIconView(TapIcon.check, size: 13.5 * k, stroke: 2.25, color: c.brand),
                ),
              ),
          ],
        ),
      ),
    );
    return busy != null && busy != option.value ? Opacity(opacity: 0.55, child: row) : row;
  }

  /// 開關列：一般的切換後關掉選單（例如快速模式，切了就送命令）；`stay` 的留著，接著選項目。滑桿的選單裡
  /// 字跟滑桿對齊、按著的底色離邊 4px（`.option-menu.is-slider .option-menu-toggle`）。
  List<Widget> _toggles(TapColors c, {required bool slider, bool separated = true}) {
    final toggles = widget.menu.toggles;
    if (toggles.isEmpty) return const [];
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return [
      if (separated) _Separator(inset: slider ? 10 : 6),
      for (final toggle in toggles)
        Padding(
          padding: EdgeInsets.symmetric(horizontal: slider ? 4 * k : 0),
          child: _MenuRow(
            focusNode: _next(),
            minHeight: touch ? 33 : 30 * _u,
            enabled: !toggle.disabled,
            label: toggle.label,
            hint: toggle.title,
            toggled: toggle.checked,
            onTap: () =>
                toggle.stay ? toggle.onChange(!toggle.checked) : widget.onPick(() => toggle.onChange(!toggle.checked)),
            builder: (_) => Padding(
              padding: EdgeInsets.symmetric(horizontal: 9 * k),
              child: Row(
                children: [
                  Expanded(child: Text(toggle.label, style: _font(touch ? 12.2 : 12.5, 1.45, c.fg))),
                  SizedBox(width: 10 * k),
                  _Switch(on: toggle.checked),
                ],
              ),
            ),
          ),
        ),
    ];
  }

  /// 危險的選項（例如跳過權限確認）先在選單裡確認（`.option-menu-confirm`）：紅字的標題、說明，右下「取消」與
  /// 出現 0.6 秒後才按得下的「确认切换」。
  Widget _confirm(TapColors c, OptionItem item) {
    final k = cssPx(context);
    // 受保護的畫面（網頁端 `.option-menu-confirm` 寫 data-protected）：裡面的按鈕照核心的樣子。
    return ThemeProtected(child: _confirmBody(c, item, k));
  }

  Widget _confirmBody(TapColors c, OptionItem item, double k) {
    return SizedBox(
      width: math.min(248 * _u, widget.widest - 9 * k),
      child: Padding(
        padding: EdgeInsets.fromLTRB(9 * k, 9 * k, 9 * k, 7 * k),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              liveRegion: true,
              child: Text('切换到${item.label}？', style: _font(12.8, 1.45, c.destructive, weight: FontWeight.w600)),
            ),
            SizedBox(height: 5 * k),
            Text(item.danger!, style: _font(11.8, 1.55, c.fg2)),
            SizedBox(height: 10 * k),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TapButton(label: '取消', small: true, onPressed: widget.onBack),
                SizedBox(width: 8 * k),
                DangerButton(
                  label: '确认切换',
                  armKey: item.value,
                  onPressed: () => widget.onPick(() => widget.menu.onSelect?.call(item.value)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 選單的標題、分段的名稱（`.option-menu-label`）。
class _Label extends StatelessWidget {
  const _Label(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(9 * k, 5 * k, 9 * k, 3.5 * k),
      child: CssLines(
        lineHeight: _line(11.0, 1.45),
        child: Text(text, style: _font(11.0, 1.45, TapTheme.colorsOf(context).mutedFg)),
      ),
    );
  }
}

/// 選單底部、分段底下的小字（`.option-menu-note`）：上面一條線。
class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      margin: EdgeInsets.only(top: 4 * k),
      padding: EdgeInsets.fromLTRB(10 * k, 8 * k, 10 * k, 6 * k),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: c.border, width: k),
        ),
      ),
      child: Text(text, style: _font(11.5, 1.55, c.mutedFg)),
    );
  }
}

/// 分隔線（`.option-menu-sep`）：左右內縮 6（滑桿的選單裡從滑桿兩邊再往外 4）；[inset] 是 CSS 像素。
class _Separator extends StatelessWidget {
  const _Separator({this.inset = 6});

  final double inset;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Container(
      height: k,
      margin: EdgeInsets.fromLTRB(inset * k, 3.5 * k, inset * k, 3.5 * k),
      color: TapTheme.colorsOf(context).border.withValues(alpha: 0.78),
    );
  }
}

/// 選單裡可以點的一列（選項、開關、動作）：按著時淡底色（`:active`，fg 的 9%），用鍵盤移到時 `--muted` 的底色。
/// Enter、空白鍵也算點。
class _MenuRow extends StatefulWidget {
  const _MenuRow({
    required this.focusNode,
    required this.minHeight,
    required this.onTap,
    required this.builder,
    this.enabled = true,
    this.label,
    this.value,
    this.hint,
    this.checked,
    this.selectedTint = false,
    this.toggled,
  });

  final FocusNode focusNode;
  final double minHeight;
  final VoidCallback onTap;

  /// 畫這一列；`highlighted` 是用鍵盤移到這裡（動作列的字跟著變深）。
  final Widget Function(bool highlighted) builder;
  final bool enabled;
  final String? label;
  final String? value;
  final String? hint;

  /// 選項：是不是目前的值（單選）。
  final bool? checked;

  /// 已選中時顯示輕柔主題淡底，提升層次辨識度。
  final bool selectedTint;

  /// 開關：開著沒有。
  final bool? toggled;

  @override
  State<_MenuRow> createState() => _MenuRowState();
}

class _MenuRowState extends State<_MenuRow> {
  var _down = false;
  var _over = false;
  var _focused = false;

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter || key == LogicalKeyboardKey.space) {
      if (widget.enabled) widget.onTap();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _press(bool down) {
    if (mounted && _down != down) setState(() => _down = down);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final highlighted = _focused && FocusManager.instance.highlightMode == FocusHighlightMode.traditional;
    final enabled = widget.enabled;
    final bg = _down
        ? mix(c.fg, 0.09, _clear)
        : highlighted || (!touch && _over && enabled)
        ? c.muted
        : widget.selectedTint
        ? mix(c.brand, 0.08, _clear)
        : null;
    return Focus(
      focusNode: widget.focusNode,
      canRequestFocus: enabled,
      onFocusChange: (value) => setState(() => _focused = value),
      onKeyEvent: _key,
      child: Semantics(
        container: true,
        button: widget.toggled == null,
        enabled: enabled,
        checked: widget.checked,
        inMutuallyExclusiveGroup: widget.checked == null ? null : true,
        toggled: widget.toggled,
        label: widget.label,
        value: widget.value,
        hint: widget.hint,
        onTap: enabled ? widget.onTap : null,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => _press(true) : null,
            onTapUp: (_) => _press(false),
            onTapCancel: () => _press(false),
            onTap: enabled ? widget.onTap : null,
            child: Opacity(
              // 停用的開關淡到 0.45（`.option-menu-toggle:disabled`）。
              opacity: enabled ? 1 : 0.45,
              child: Container(
                constraints: BoxConstraints(minHeight: widget.minHeight),
                alignment: Alignment.centerLeft,
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.85 * cssPx(context)),
                ),
                child: widget.builder(highlighted),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 開關（`.option-switch`）：28×16 的膠囊，開著是品牌色、圓點滑到右邊（150ms）。大小都是 CSS 像素（電腦上乘
/// desktopPx）。
class _Switch extends StatelessWidget {
  const _Switch({required this.on});

  final bool on;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final duration = _reduced(context) ? Duration.zero : TapMotion.fast;
    return AnimatedContainer(
      duration: duration,
      curve: tapEase,
      width: 28 * k,
      height: 16 * k,
      decoration: BoxDecoration(
        color: on ? c.brandFill : c.borderStrong,
        // 網頁端寫死 999px（不跟著主題的 --radius-pill）。
        borderRadius: BorderRadius.circular(999),
      ),
      child: Stack(
        children: [
          AnimatedPositioned(
            duration: duration,
            curve: tapEase,
            left: (on ? 14 : 2) * k,
            top: 2 * k,
            width: 12 * k,
            height: 12 * k,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: c.brandFg,
                shape: BoxShape.circle,
                // 0 1px 2px rgb(0 0 0 / 0.2)
                boxShadow: [BoxShadow(color: const Color(0x33000000), offset: Offset(0, k), blurRadius: 0.87 * k)],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 確認危險操作的實心紅鍵（`.button.is-small.is-danger`）：出現後 0.6 秒內淡色、按不下去（ArmedButton），
/// 之後 180ms 淡入。連點兩下時第二下剛好落在剛出現的確認鍵上，不會直接確認。
/// 危險操作的確認鍵（`.button.is-danger` 加 ArmedButton）：剛出現的 0.6 秒按不下，免得連點兩下就確認了。
class DangerButton extends StatefulWidget {
  const DangerButton({super.key, required this.label, required this.armKey, required this.onPressed, this.height});

  final String label;

  /// 高：沒給時照 `.button.is-small`（觸控 34，滑鼠 28 個 CSS 像素）；給了的照原數（額度小框「使用这次」觸控是 36，
  /// 呼叫的地方自己換算）。
  final double? height;

  /// 換了（同一顆換成另一項的確認）重新計時。
  final Object armKey;
  final VoidCallback onPressed;

  @override
  State<DangerButton> createState() => _DangerButtonState();
}

class _DangerButtonState extends State<DangerButton> {
  Timer? _timer;
  Object? _armedFor;
  var _down = false;

  bool get _armed => _armedFor != null && _armedFor == widget.armKey;

  @override
  void initState() {
    super.initState();
    _arm();
  }

  @override
  void didUpdateWidget(DangerButton old) {
    super.didUpdateWidget(old);
    if (old.armKey != widget.armKey) _arm();
  }

  void _arm() {
    _timer?.cancel();
    final key = widget.armKey;
    _timer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _armedFor = key);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final armed = _armed;
    final touch = UiScale.touchOf(context);
    final k = touch ? 1.0 : desktopPx;
    final background = _down ? mix(c.destructiveFill, 0.86, c.bg) : c.destructiveFill;
    final button = Semantics(
      button: true,
      enabled: armed,
      label: widget.label,
      onTap: armed ? widget.onPressed : null,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: armed ? (_) => setState(() => _down = true) : null,
        onTapUp: (_) => setState(() => _down = false),
        onTapCancel: () => setState(() => _down = false),
        onTap: armed ? widget.onPressed : null,
        child: AnimatedOpacity(
          duration: TapMotion.normal,
          opacity: armed ? 1 : 0.4,
          // 主題的掛勾樣式（`.button.is-small.is-danger`）；受保護的確認（選單、右鍵選單的確認那一層）包著 ThemeProtected，照核心的。
          child: ThemePart(
            part: 'button',
            variants: const {'danger-fill', 'small'},
            disabled: !armed,
            active: _down,
            builder: (context, part) {
              final core = BoxDecoration(
                color: background,
                border: Border.all(color: _clear, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
              );
              return AnimatedContainer(
                duration: TapMotion.fast,
                height: widget.height ?? (touch ? 34 : 28 * desktopPx),
                padding: EdgeInsets.symmetric(horizontal: 10 * k),
                decoration: part.isEmpty
                    ? core.shadowed(theme.shadows.buttonShadow, theme.shadows.buttonInset, scale: k)
                    : PartSurface(
                        part,
                        color: background,
                        border: core.border as Border,
                        radius: core.borderRadius as BorderRadius,
                        shadows: scaledShadows(theme.shadows.buttonShadow, k).orNull,
                        inset: scaledShadows(theme.shadows.buttonInset, k),
                        current: _white,
                        scale: k,
                      ).decoration(context),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      PartText.text(part, TapType.buttonCase.apply(widget.label)),
                      style: PartText.style(
                        part,
                        _font(12.5, 1.5, _white, weight: TapType.button).copyWith(letterSpacing: noSpacing),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
    // 右鍵選單、從按鈕拉出的選單裡（ui/menu_focus.dart）：可以用鍵盤移到（Tab），能按了之後 Enter 才算按下。選單外面
    // （設定、對話框裡的確認）照一般的按鈕（ui/key_focus.dart）。
    if (MenuFocus.maybeOf(context) == null) {
      return FocusTap(
        onTap: widget.onPressed,
        enabled: armed,
        radius: TapSizes.radiusSm * 7 / 8 * k,
        unit: k,
        onPress: (down) => setState(() => _down = down),
        child: button,
      );
    }
    return MenuItemFocus(
      role: MenuRole.action,
      enabled: armed,
      onTap: widget.onPressed,
      builder: (focused) => FocusRing(on: focused, radius: TapSizes.radiusSm * 7 / 8, unit: k, child: button),
    );
  }
}

// ---------------------------------------------------------------------------------------------------------------
// 滑桿

/// 像素方塊的滑桿（參考 Codeg 的推理等級）：一格一格的方塊由左到右從淡灰漸到 CLI 的顏色，挑到哪裡亮到哪裡；
/// 上面寫名稱與挑到的那一級，兩端寫快慢，下面寫這一級的說明。拖動、點、方向鍵與「默认」都只是挑，不會馬上換：
/// 會話裡的強度（`confirm`）最下面一直有確認鍵，挑的跟現在用的不一樣才亮起來，按了才換，點了別處就是不換；
/// 新会话頁只是選開始時用哪一級，點了別處就照挑的。對應 web/src/OptionMenu.tsx 的 SliderBody
/// （之後 CLI 選單的面板裡 Codex 的推理強度也用它）。
class OptionSliderBody extends StatefulWidget {
  const OptionSliderBody({
    super.key,
    required this.label,
    required this.options,
    required this.slider,
    required this.onPick,
    this.value,
    this.confirm = false,
    this.inUse = true,
    this.onDecline,
    this.leave,
    this.focusNode,
    this.inset,
    this.children = const [],
  });

  final String label;

  /// 現在用的那一級（也是滑桿一開始停的位置）。
  final String? value;
  final List<OptionItem> options;
  final OptionSlider slider;

  /// 確定要換成這一級。
  final ValueChanged<String> onPick;

  /// 按了確認鍵才換（會話裡的強度）。
  final bool confirm;

  /// `value` 已經在用；為假時挑它也算換（CLI 選單裡換了模型，游標停的那一級還沒在用）。
  final bool inUse;

  /// 不換了：收起選單。
  final VoidCallback? onDecline;

  /// 外面要離開（點了別處）時問這裡。
  final SliderLeaveRef? leave;

  /// 滑桿本身的焦點（用鍵盤或滑鼠打開時放在這裡，左右鍵就能移）。
  final FocusNode? focusNode;

  /// 左右留多少：沒給時是選單的內距 14 個 CSS 像素（電腦上乘 desktopPx）；放在確認鍵上面的 `children` 自己決定。
  final double? inset;

  /// 放在確認鍵上面的東西（例如「只用于这个会话」開關）。
  final List<Widget> children;

  @override
  State<OptionSliderBody> createState() => _OptionSliderBodyState();
}

class _OptionSliderBodyState extends State<OptionSliderBody> {
  /// 挑了還沒換的那一級；沒挑過就是現在用的。
  String? _pending;
  var _dragging = false;
  var _focused = false;
  final _track = GlobalKey();

  void _choose(String? next) {
    if (next != null) setState(() => _pending = next);
  }

  void _commit(String? target) {
    if (target != null) widget.onPick(target);
  }

  /// 點在滑桿的哪裡對到第幾格（照整條滑桿的寬，跟網頁端一樣）。
  int _atPointer(double dx, int at, int count) {
    final width = _track.currentContext?.size?.width ?? 0;
    if (width <= 0) return math.max(0, at);
    return sliderStep(dx / width, count);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final accent = widget.slider.accent;
    // 跟挑到的那一級同一種顏色：CLI 的顏色往字色混一點，深淺兩套都看得清楚。
    final strong = mix(accent.color, 0.78, c.fg);
    final (:levels, :reset, index: _) = sliderLevels(widget.options, widget.value, widget.slider.reset);
    final target = _pending ?? widget.value;
    final at = levels.indexWhere((option) => option.value == target);
    final shown = at >= 0 ? levels[at] : widget.options.where((option) => option.value == target).firstOrNull;
    final current = widget.inUse ? widget.options.where((option) => option.value == widget.value).firstOrNull : null;
    final changed = sliderChanged(_pending, widget.value, widget.inUse);
    final last = math.max(1, levels.length - 1);
    final shownText = shown?.label ?? target ?? '';
    widget.leave?.current = () {
      final pick = sliderLeave(changed, widget.confirm) == SliderLeave.pick;
      if (pick) _commit(target);
      return pick;
    };
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final side = EdgeInsets.symmetric(horizontal: widget.inset ?? (touch ? 11 : 12) * k);
    String? levelAt(int index) => index >= 0 && index < levels.length ? levels[index].value : null;
    final step = at < 0 ? 0 : at;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 名稱與挑到的那一級。
        Padding(
          padding: side.copyWith(bottom: 3 * k),
          child: CssLines(
            lineHeight: _line(13, 1.45),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(widget.label, style: _font(13, 1.45, c.fg)),
                SizedBox(width: 7 * k),
                Flexible(
                  child: Text(shownText, style: _font(13, 1.45, strong, weight: FontWeight.w600)),
                ),
              ],
            ),
          ),
        ),
        // 兩端寫快慢。
        Padding(
          padding: side.copyWith(bottom: 5 * k),
          child: ExcludeSemantics(
            child: CssLines(
              lineHeight: _line(11.2, 1.45),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(widget.slider.low, style: _font(11.2, 1.45, c.mutedFg)),
                  Text(widget.slider.high, style: _font(11.2, 1.45, c.mutedFg)),
                ],
              ),
            ),
          ),
        ),
        Padding(
          padding: side.copyWith(bottom: 6 * k),
          child: Semantics(
            slider: true,
            label: widget.label,
            value: shownText,
            increasedValue: levelAt(step + 1) == null ? null : levels[step + 1].label,
            decreasedValue: at <= 0 ? null : levels[at - 1].label,
            onIncrease: levelAt(step + 1) == null ? null : () => _choose(levelAt(step + 1)),
            onDecrease: at <= 0 ? null : () => _choose(levelAt(at - 1)),
            excludeSemantics: true,
            child: Focus(
              focusNode: widget.focusNode,
              onFocusChange: (value) => setState(() => _focused = value),
              onKeyEvent: (node, event) => _key(event, levels),
              // 手指左右拖的是滑桿，不捲動選單（網頁端的 touch-action: none）：一按下就搶下這一下手勢。
              child: RawGestureDetector(
                behavior: HitTestBehavior.opaque,
                gestures: {
                  EagerGestureRecognizer: GestureRecognizerFactoryWithHandlers<EagerGestureRecognizer>(
                    EagerGestureRecognizer.new,
                    (_) {},
                  ),
                },
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (event) {
                    if (levels.isEmpty) return;
                    setState(() => _dragging = true);
                    _choose(levels[_atPointer(event.localPosition.dx, at, levels.length)].value);
                  },
                  onPointerMove: (event) {
                    if (_dragging && levels.isNotEmpty) {
                      _choose(levels[_atPointer(event.localPosition.dx, at, levels.length)].value);
                    }
                  },
                  onPointerUp: (event) {
                    if (!_dragging) return;
                    setState(() => _dragging = false);
                    if (levels.isNotEmpty) _choose(levels[_atPointer(event.localPosition.dx, at, levels.length)].value);
                  },
                  onPointerCancel: (_) => setState(() => _dragging = false),
                  child: SizedBox(
                    key: _track,
                    height: 28 * _u,
                    // 「默认」（不在滑桿上）換成某一格時把手直接出現在那一格（網頁端的把手原本是 display: none，不會滑過去）。
                    child: KeyedSubtree(
                      key: ValueKey(at >= 0),
                      child: TweenAnimationBuilder<double>(
                        tween: Tween(end: math.max(0, at) / last),
                        // 把手與填色跟著滑：`transition: left var(--dur-fast) var(--ease)`（官方 150ms）。
                        duration: _dragging || _reduced(context) ? Duration.zero : TapMotion.fast,
                        curve: tapEase,
                        builder: (context, fraction, _) => CustomPaint(
                          painter: _Squares(
                            base: mix(c.fg, 0.12, _clear),
                            fill: at >= 0 ? fraction : null,
                            gradient: _Squares.gradientOf(c.fg, accent.color),
                            unit: k,
                          ),
                          child: at < 0
                              ? const SizedBox.expand()
                              : Align(alignment: Alignment(2 * fraction - 1, 0), child: _thumb(accent.color, k)),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        // 挑到的那一格寫它的說明；保留兩行穩定高度，避免多出大片空白。
        Padding(
          padding: side,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: 2 * 11.2 * _u * 1.45),
            child: CssLines(
              lineHeight: _line(11.2, 1.45),
              child: Text(at >= 0 ? (levels[at].description ?? '') : '拖动或点一格选强度', style: _font(11.2, 1.45, c.mutedFg)),
            ),
          ),
        ),
        if (reset != null)
          Padding(
            padding: side,
            child: _ResetButton(
              option: reset,
              current: target == reset.value,
              color: strong,
              onTap: () => _choose(reset.value),
            ),
          ),
        ...widget.children,
        if (widget.confirm)
          Padding(
            padding: side,
            child: Semantics(
              container: true,
              explicitChildNodes: true,
              child: Container(
                margin: EdgeInsets.only(top: 6 * k),
                padding: EdgeInsets.only(top: 6 * k),
                decoration: BoxDecoration(
                  border: Border(
                    top: BorderSide(color: c.border.withValues(alpha: 0.78), width: k),
                  ),
                ),
                child: Row(
                  children: [
                    if (current != null)
                      Expanded(
                        child: Text(
                          '当前：${current.label}',
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: _font(11.8, 1.45, c.mutedFg),
                        ),
                      )
                    else
                      const Spacer(),
                    if (current != null) SizedBox(width: 8 * k),
                    _GoButton(
                      label: '确认切换',
                      color: widget.slider.accent.strong,
                      onTap: changed ? () => _commit(target) : null,
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  KeyEventResult _key(KeyEvent event, List<OptionItem> levels) {
    if (event is KeyUpEvent || levels.isEmpty) return KeyEventResult.ignored;
    // 照這一刻挑到的算（連按兩個鍵時中間還沒重畫）。
    final target = _pending ?? widget.value;
    final at = levels.indexWhere((option) => option.value == target);
    final changed = sliderChanged(_pending, widget.value, widget.inUse);
    final key = event.logicalKey;
    final moves = {
      LogicalKeyboardKey.arrowLeft: -1,
      LogicalKeyboardKey.arrowDown: -1,
      LogicalKeyboardKey.arrowRight: 1,
      LogicalKeyboardKey.arrowUp: 1,
    };
    if (moves.containsKey(key) || key == LogicalKeyboardKey.home || key == LogicalKeyboardKey.end) {
      final next = key == LogicalKeyboardKey.home
          ? 0
          : key == LogicalKeyboardKey.end
          ? levels.length - 1
          : math.min(levels.length - 1, math.max(0, (at < 0 ? 0 : at) + moves[key]!));
      _choose(levels[next].value);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      // Enter 跟按確認鍵一樣（沒有確認鍵的是照挑的換）；沒換就收起。
      if (changed) {
        _commit(target);
      } else {
        widget.onDecline?.call();
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 把手（`.option-slider-thumb`）：22 寬、圓角 7、CLI 顏色的框；深淺兩套都是淺色的把手；外面一圈淡的光暈，
  /// 用鍵盤移到滑桿上時深一點。寬、圓角、框、光暈是 CSS 像素（[k]），高跟著字級。
  Widget _thumb(Color accent, double k) {
    final keyboard = _focused && FocusManager.instance.highlightMode == FocusHighlightMode.traditional;
    return SizedBox(
      width: 18 * k,
      height: 28 * _u,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: mix(accent, 0.14, _white),
          borderRadius: BorderRadius.circular(6 * k),
          border: Border.all(color: accent, width: 1.5 * k),
          boxShadow: [BoxShadow(color: mix(accent, keyboard ? 0.4 : 0.24, _clear), spreadRadius: 2.5 * k)],
        ),
      ),
    );
  }
}

/// 滑桿的方塊（`.option-slider-squares`、`.option-slider-fill`）：上下內縮 5、左右內縮 2；每 6px 一格，一格的
/// 72% 有東西（4.32 見方，網頁端是兩組條紋的遮罩疊出來的，最下面那一排被裁掉一點）。底下是淡灰的方塊，上面是
/// 挑到哪裡亮到哪裡的漸層：fg 的 16% → CLI 顏色的 55%（45% 處）→ CLI 的顏色。內縮與格子是 CSS 像素（[unit]）。
class _Squares extends CustomPainter {
  _Squares({required this.base, required this.fill, required this.gradient, this.unit = 1});

  final Color base;

  /// 一個 CSS 像素是這裡的多少（電腦上 desktopPx）。
  final double unit;

  /// 亮到哪裡（0–1）；null 是「默认」（不在滑桿上，方塊都不亮）。
  final double? fill;
  final ({List<Color> colors, List<double> stops}) gradient;

  /// 網頁端的漸層在 OKLab 裡內插（顏色是 color-mix 算出來的新式寫法）；Flutter 的漸層在 sRGB 裡內插，
  /// 所以每一段多取幾個點，畫出來才一樣。
  static ({List<Color> colors, List<double> stops}) gradientOf(Color fg, Color accent) {
    final from = mix(fg, 0.16, _clear);
    final middle = mix(accent, 0.55, _clear);
    final colors = <Color>[];
    final stops = <double>[];
    void segment(Color a, Color b, double start, double end, {required bool first}) {
      const steps = 8;
      for (var i = first ? 0 : 1; i <= steps; i++) {
        final t = i / steps;
        colors.add(mix(b, t, a, space: MixSpace.oklab));
        stops.add(start + (end - start) * t);
      }
    }

    segment(from, middle, 0, 0.45, first: true);
    segment(middle, accent, 0.45, 1, first: false);
    return (colors: colors, stops: stops);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final u = unit;
    final box = Rect.fromLTRB(2 * u, 5 * u, size.width - 2 * u, size.height - 5 * u);
    final squares = Path();
    final cell = 6 * u;
    final square = cell * 0.72;
    for (var x = box.left; x < box.right; x += cell) {
      for (var y = box.top; y < box.bottom; y += cell) {
        squares.addRect(Rect.fromLTRB(x, y, math.min(x + square, box.right), math.min(y + square, box.bottom)));
      }
    }
    // 網頁端的遮罩是硬邊的漸層，照像素中心取樣、沒有反鋸齒：這裡也不反鋸齒，方塊才一樣清楚。
    canvas.drawPath(
      squares,
      Paint()
        ..color = base
        ..isAntiAlias = false,
    );
    final fill = this.fill;
    if (fill == null) return;
    canvas
      ..save()
      ..clipRect(Rect.fromLTRB(box.left, box.top, box.left + box.width * fill, box.bottom))
      ..drawPath(
        squares,
        Paint()
          ..shader = LinearGradient(colors: gradient.colors, stops: gradient.stops).createShader(box)
          ..isAntiAlias = false,
      )
      ..restore();
  }

  @override
  bool shouldRepaint(_Squares old) =>
      old.base != base || old.fill != fill || old.unit != unit || !listEquals(old.gradient.colors, gradient.colors);
}

/// 滑桿外面的那一項（例如「默认」，`.option-slider-reset`）：上面一條線，挑到時前面打勾；說明接在後面，
/// 放不下就換到下一行。跟挑到的那一級同一種顏色。
class _ResetButton extends StatelessWidget {
  const _ResetButton({required this.option, required this.current, required this.color, required this.onTap});

  final OptionItem option;
  final bool current;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      button: true,
      selected: current,
      label: option.label,
      value: option.description,
      onTap: onTap,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          margin: EdgeInsets.only(top: 5 * k),
          constraints: BoxConstraints(minHeight: 28 * _u),
          padding: EdgeInsets.only(top: 5 * k),
          alignment: Alignment.topLeft,
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: c.border.withValues(alpha: 0.78), width: k),
            ),
          ),
          child: _BaselineWrap(
            spacing: 5 * k,
            runSpacing: 2 * k,
            children: [
              if (current) TapIconView(TapIcon.check, size: 12.5 * k, stroke: 2.25, color: color),
              Text(option.label, softWrap: false, style: _font(11.8, 1.45, color, weight: FontWeight.w500)),
              if (option.description != null)
                Text(
                  option.description!,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: _font(11, 1.45, c.mutedFg, weight: FontWeight.w500),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 滑桿最下面的確認鍵（`.option-slider-go`）：CLI 顏色深一點的那一個、白字；挑的跟現在用的一樣時是灰的、
/// 按不下去。觸控時至少 36 高，滑鼠 30（內距、圓角都是 CSS 像素）。
class _GoButton extends StatefulWidget {
  const _GoButton({required this.label, required this.color, this.onTap});

  final String label;
  final Color color;
  final VoidCallback? onTap;

  @override
  State<_GoButton> createState() => _GoButtonState();
}

class _GoButtonState extends State<_GoButton> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = widget.onTap != null;
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.label,
      onTap: widget.onTap,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => setState(() => _down = true) : null,
        onTapUp: (_) => setState(() => _down = false),
        onTapCancel: () => setState(() => _down = false),
        onTap: widget.onTap,
        child: AnimatedContainer(
          // `.option-slider-go` 的底色：`transition: background-color var(--dur-fast) var(--ease)`。
          duration: _reduced(context) ? Duration.zero : TapMotion.fast,
          curve: tapEase,
          constraints: BoxConstraints(minHeight: touch ? 30 : 28 * k),
          padding: EdgeInsets.symmetric(horizontal: 11 * k),
          decoration: BoxDecoration(
            color: !enabled
                ? c.muted
                : _down
                ? mix(widget.color, 0.86, _black)
                : widget.color,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.85 * k),
          ),
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: Text(
              widget.label,
              softWrap: false,
              style: _font(11.8, 1.45, enabled ? _white : c.mutedFg, weight: FontWeight.w600),
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------------------------------------------
// 換行時照基線對齊的一排（CSS 的 flex-wrap 加 align-items: baseline）

/// 一個接一個排，放不下就換到下一行；同一行照文字的基線對齊，沒有基線的（圖示）把底邊放在基線上，跟 CSS 一樣。
/// 「默认」那一列用：勾、名稱、說明（說明放不下就整段換到下一行，不在中間折斷）。
class _BaselineWrap extends MultiChildRenderObjectWidget {
  const _BaselineWrap({required this.spacing, required this.runSpacing, required super.children});

  final double spacing;
  final double runSpacing;

  @override
  _RenderBaselineWrap createRenderObject(BuildContext context) => _RenderBaselineWrap(spacing, runSpacing);

  @override
  void updateRenderObject(BuildContext context, _RenderBaselineWrap renderObject) {
    renderObject
      ..spacing = spacing
      ..runSpacing = runSpacing;
  }
}

class _WrapData extends ContainerBoxParentData<RenderBox> {}

class _RenderBaselineWrap extends RenderBox
    with ContainerRenderObjectMixin<RenderBox, _WrapData>, RenderBoxContainerDefaultsMixin<RenderBox, _WrapData> {
  _RenderBaselineWrap(this._spacing, this._runSpacing);

  double _spacing;
  set spacing(double value) {
    if (value == _spacing) return;
    _spacing = value;
    markNeedsLayout();
  }

  double _runSpacing;
  set runSpacing(double value) {
    if (value == _runSpacing) return;
    _runSpacing = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _WrapData) child.parentData = _WrapData();
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    var widest = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      widest = math.max(widest, child.getMinIntrinsicWidth(double.infinity));
    }
    return widest;
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    var total = 0.0;
    var count = 0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      total += child.getMaxIntrinsicWidth(double.infinity);
      count++;
    }
    return total + _spacing * math.max(0, count - 1);
  }

  @override
  double computeMinIntrinsicHeight(double width) => _arrange(BoxConstraints(maxWidth: width), dry: true).size.height;

  @override
  double computeMaxIntrinsicHeight(double width) => computeMinIntrinsicHeight(width);

  @override
  Size computeDryLayout(BoxConstraints constraints) => _arrange(constraints, dry: true).size;

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) =>
      defaultComputeDistanceToFirstActualBaseline(baseline);

  @override
  void performLayout() {
    final arranged = _arrange(constraints, dry: false);
    size = arranged.size;
    var index = 0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      (child.parentData! as _WrapData).offset = arranged.offsets[index++];
    }
  }

  /// 排好每一個的位置。`dry` 時只量不排（intrinsic、dry layout 用）。
  ({Size size, List<Offset> offsets}) _arrange(BoxConstraints constraints, {required bool dry}) {
    final width = constraints.maxWidth;
    final loose = BoxConstraints(maxWidth: width);
    final sizes = <Size>[];
    final baselines = <double>[];
    for (var child = firstChild; child != null; child = childAfter(child)) {
      final Size size;
      final double? baseline;
      if (dry) {
        size = child.getDryLayout(loose);
        baseline = child.getDryBaseline(loose, TextBaseline.alphabetic);
      } else {
        child.layout(loose, parentUsesSize: true);
        size = child.size;
        baseline = child.getDistanceToBaseline(TextBaseline.alphabetic, onlyReal: true);
      }
      sizes.add(size);
      // 沒有基線的（圖示）把底邊當基線。
      baselines.add(baseline ?? size.height);
    }
    // 分行。
    final lines = <List<int>>[];
    var x = 0.0;
    for (var i = 0; i < sizes.length; i++) {
      if (lines.isEmpty || (lines.last.isNotEmpty && x + _spacing + sizes[i].width > width)) {
        lines.add([i]);
        x = sizes[i].width;
      } else {
        lines.last.add(i);
        x += _spacing + sizes[i].width;
      }
    }
    final offsets = List<Offset>.filled(sizes.length, Offset.zero);
    var y = 0.0;
    var right = 0.0;
    for (final (index, line) in lines.indexed) {
      final top = line.map((i) => baselines[i]).reduce(math.max);
      var height = 0.0;
      var left = 0.0;
      for (final i in line) {
        offsets[i] = Offset(left, y + top - baselines[i]);
        height = math.max(height, top - baselines[i] + sizes[i].height);
        left += sizes[i].width + _spacing;
      }
      right = math.max(right, left - _spacing);
      y += height + (index < lines.length - 1 ? _runSpacing : 0);
    }
    return (size: constraints.constrain(Size(width.isFinite ? width : right, y)), offsets: offsets);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);
}
