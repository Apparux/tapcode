// 狀態列上的小框（上下文、整体状况、本机、更多）：點了在按鈕上方冒出來，不加遮罩、不搶輸入框的焦點，頁面照樣能看
// 能點；點外面、按 Esc、視窗大小變了就收起。右緣對齊按鈕，太寬時往右收、左邊至少留 12。對應 web/src/StatusPopover.tsx
// 與 statusPopover.css 的 .status-pop、.status-pop-head、.status-pop-body、.status-pop-foot。
// 字級、寬度跟著介面大小（`--u`）照觸控的數寫；網頁端寫死的 CSS 像素（內距、框線、圓角、動作那一列的高）乘 [cssPx]，
// 電腦上才不會跟著放大 14/13（電腦版「整体状况」一列才是網頁端的 282×32）。各小框裡的內容也照這個規則。
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import 'float_portal.dart';
import 'form.dart' show cssPx;
import 'icon.dart';
import 'theme_part.dart';
import 'theme_surface.dart';
import 'ui_scale.dart';

/// 小框內容的內距（觸控更緊湊精緻，電腦維持充裕留白）。
EdgeInsets popBodyPadding(BuildContext context) {
  final k = cssPx(context);
  return UiScale.touchOf(context)
      ? EdgeInsets.fromLTRB(6 * k, 2 * k, 6 * k, 6 * k)
      : EdgeInsets.fromLTRB(8 * k, 2 * k, 8 * k, 8 * k);
}

class StatusPopover extends StatefulWidget {
  const StatusPopover({
    super.key,
    required this.name,
    required this.open,
    required this.onClose,
    required this.builder,
    required this.child,
    this.width = 272,
    this.menu = false,
    this.flush = false,
  });

  /// 選單樣子的小框（BranchMenu.tsx 的 GitPopover：電腦版狀態列的「▷ 动作」）：左緣對齊按鈕，內容自己留內距，圓角
  /// --radius-lg × 14/12、浮層的陰影。
  final bool menu;

  /// 一體式貼邊卡片（頂部標題列、1px 分隔線與底部動作列直達外框邊緣，無額外內距造成框中框）。
  final bool flush;

  /// 小框的名稱（無障礙）。
  final String name;
  final bool open;
  final VoidCallback onClose;

  /// 小框裡的內容；`close` 給裡面的動作用（例如點了先收起再做）。
  final Widget Function(BuildContext context, VoidCallback close) builder;

  /// 按鈕。
  final Widget child;

  /// 寬（網頁端 calc(272 * --u) 的 272；「设备」是 340），不超過畫面寬減 24。
  final double width;

  @override
  State<StatusPopover> createState() => _StatusPopoverState();
}

class _StatusPopoverState extends State<StatusPopover> with SingleTickerProviderStateMixin {
  final _portal = FloatPortalController();

  /// 狀態小框照主題的 `[data-part="popover"]` 畫（選單樣子的不是掛勾，照核心的）。
  Widget _themed(Widget Function(PartStyle part) builder) => widget.menu
      ? builder(PartStyle.none)
      : ThemePart(part: 'popover', effects: false, builder: (context, part) => builder(part));

  // 冒出來（rise-in，TapMotion.fast）。
  late final _enter = AnimationController(vsync: this, duration: TapMotion.fast);
  final _group = Object();
  Size? _screen;
  var _listening = false;

  @override
  void initState() {
    super.initState();
    if (widget.open) WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didUpdateWidget(StatusPopover old) {
    super.didUpdateWidget(old);
    if (old.open != widget.open) WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  void _sync() {
    if (!mounted) return;
    if (widget.open && !_portal.isShowing) {
      _portal.show();
      _enter.forward(from: 0);
      _listen(true);
    } else if (!widget.open && _portal.isShowing) {
      _portal.hide();
      _listen(false);
    }
  }

  void _listen(bool on) {
    if (on == _listening) return;
    _listening = on;
    on
        ? FocusManager.instance.addEarlyKeyEventHandler(_escape)
        : FocusManager.instance.removeEarlyKeyEventHandler(_escape);
  }

  /// Esc 收起；輸入框握著焦點時也一樣，而且不讓 Esc 傳到輸入卡去中斷 CLI。
  KeyEventResult _escape(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) return KeyEventResult.ignored;
    widget.onClose();
    return KeyEventResult.handled;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 視窗大小變了就收起（網頁端的 resize）；會話切走了（保持掛載、不在眼前）也收起。
    final size = MediaQuery.sizeOf(context);
    final changed = _screen != null && _screen != size;
    _screen = size;
    if ((changed || !TickerMode.valuesOf(context).enabled) && widget.open) {
      WidgetsBinding.instance.addPostFrameCallback((_) => widget.onClose());
    }
  }

  @override
  void dispose() {
    _listen(false);
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FloatPortal.layoutBuilder(
    controller: _portal,
    overlayChildBuilder: _layer,
    onPop: widget.onClose,
    // 按鈕與小框同一組：點按鈕不算點外面（按鈕自己切換開關）。
    child: TapRegion(groupId: _group, child: widget.child),
  );

  Widget _layer(BuildContext context, OverlayChildLayoutInfo info) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final overlay = info.overlaySize;
    final top = MediaQuery.paddingOf(context).top;
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    // 手機端依螢幕比例收斂小框寬度，避免過寬壓迫畫面；超寬專用面板（如帳號池 >= 400）保留必要空間。
    final rawWidth = widget.width * 13 / 14;
    final desired = touch
        ? (widget.width >= 400
              ? math.min(rawWidth * 0.88, 316.0)
              : (rawWidth * 0.88).clamp(math.min(rawWidth, 212.0), 268.0).toDouble())
        : rawWidth;
    final width = math.min(desired, overlay.width - 24 * k);
    // 右緣對齊按鈕，放不下時往右收（左邊至少留 12、右邊至少 8）；底邊在按鈕上面 6，最高到按鈕上方看得到的那一段。
    final left = widget.menu
        ? anchor.left.clamp(8 * k, math.max(8 * k, overlay.width - 8 * k - width)).toDouble()
        : (anchor.right - width).clamp(12 * k, math.max(12 * k, overlay.width - 8 * k - width)).toDouble();
    final bottom = overlay.height - anchor.top + 6 * k;
    final maxHeight = math.max(120.0, anchor.top - 6 * k - top - 8 * k);
    final curve = CurvedAnimation(parent: _enter, curve: tapEase);
    return Positioned(
      left: left,
      bottom: bottom,
      width: width,
      child: TapRegion(
        groupId: _group,
        onTapOutside: (_) => widget.onClose(),
        child: TextFieldTapRegion(
          // 主題寫了 --panel-backdrop 時，淡入改在小框的毛玻璃裡面（見 ui/theme_surface.dart 的 PanelBackdrop）。
          child: FadeTransition(
            opacity: !widget.menu && panelGlass(context) ? kAlwaysCompleteAnimation : curve,
            child: SlideTransition(
              position: Tween(begin: const Offset(0, 0.03), end: Offset.zero).animate(curve),
              child: Semantics(
                container: true,
                explicitChildNodes: true,
                scopesRoute: true,
                namesRoute: true,
                label: widget.name,
                // `.status-pop`：底照 --panel-bg，後面是毛玻璃；選單樣子的（`.git-popover`）是 --bg，沒有毛玻璃。
                // 主題的掛勾樣式：狀態小框是 `[data-part="popover"]`（`.status-pop`）；選單樣子的（`.git-popover`）不是掛勾。
                child: _themed(
                  (part) => GlassContainer(
                    fade: curve,
                    enabled: !widget.menu,
                    constraints: BoxConstraints(maxHeight: maxHeight),
                    padding: widget.menu || widget.flush ? EdgeInsets.zero : EdgeInsets.all((touch ? 5 : 6) * k),
                    clipBehavior: widget.menu || widget.flush ? Clip.antiAlias : Clip.none,
                    decoration: PartSurface(
                      part,
                      paint: widget.menu ? null : ThemePaints.of(context).panel,
                      color: c.panelBg,
                      border: Border.all(color: c.border, width: k),
                      // 一體式狀態浮層採用較圓潤的卡片圓角（約 12px），一般小框維持原有圓角。
                      radius: BorderRadius.circular(
                        (widget.flush ? TapSizes.radiusLg : TapSizes.radiusMd * (widget.menu ? 1.05 : 1.1)) * k,
                      ),
                      shadows: widget.menu ? theme.shadows.shadowOverlay : theme.shadows.shadowFloat,
                      inset: widget.menu ? theme.shadows.overlayInset : theme.shadows.floatInset,
                      current: c.fg,
                      scale: k,
                    ).decoration(context),
                    child: SingleChildScrollView(child: widget.builder(context, widget.onClose)),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 小框的標題（`.status-pop-head`）：小一號的淡字。
class PopHead extends StatelessWidget {
  const PopHead(this.text, {super.key, this.trailing});

  final String text;

  /// 標題右邊的「i」（額度的說明，18 個 CSS 像素高，跟字隔 4×縮放）。比字的行高（16）高：多出來的上下各少留一半，
  /// 標題列一樣是 6 + 行高 + 4（網頁端的「i」用 -3 的外距，不撐高那一行）。
  final Widget? trailing;

  /// 標題字的行高（10.6786 的 1.5 倍，排成整數）。
  static const _line = 16.0;

  @override
  Widget build(BuildContext context) {
    final touch = UiScale.touchOf(context);
    final label = Text(
      text,
      style: TapText.sans(
        touch ? 10.2 : 10.6786,
        height: touch ? 15.0 : _line,
        weight: FontWeight.w500,
        color: TapTheme.colorsOf(context).mutedFg,
      ),
    );
    final trailing = this.trailing;
    final k = cssPx(context);
    final hPad = (touch ? 7 : 8) * k;
    final topPad = (touch ? 4 : 5) * k;
    final botPad = (touch ? 3 : 4) * k;
    if (trailing == null) return Padding(padding: EdgeInsets.fromLTRB(hPad, topPad, hPad, botPad), child: label);
    // 「i」（18 個 CSS 像素）比字的行高高出的那一點，上下的內距各讓一半。
    final line = touch ? 15.0 : _line;
    final over = math.max(0.0, (18 * k - line) / 2);
    return Padding(
      padding: EdgeInsets.fromLTRB(hPad, math.max(0.0, topPad - over), hPad, math.max(0.0, botPad - over)),
      child: Row(
        spacing: 3.7143,
        children: [
          Flexible(child: label),
          trailing,
        ],
      ),
    );
  }
}

/// 一體式浮層的跨幅細分隔線（1px）。
class PopDivider extends StatelessWidget {
  const PopDivider({super.key});

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(height: k, color: c.border.withValues(alpha: 0.72));
  }
}

/// 一體式狀態浮層的頂部標題列：左側可選狀態圓點、標題與說明圖示，右側放摘要膠囊或等寬總量，下方帶一條跨幅細線。
class PopUnifiedHeader extends StatelessWidget {
  const PopUnifiedHeader({
    super.key,
    required this.title,
    this.dotColor,
    this.info,
    this.trailing,
    this.divider = true,
  });

  final String title;
  final Color? dotColor;
  final Widget? info;
  final Widget? trailing;
  final bool divider;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final hPad = (touch ? 12 : 14) * k;
    return Container(
      padding: EdgeInsets.fromLTRB(hPad, (touch ? 9.5 : 11) * k, hPad, (touch ? 9 : 10) * k),
      decoration: divider
          ? BoxDecoration(
              border: Border(
                bottom: BorderSide(color: c.border.withValues(alpha: 0.72), width: k),
              ),
            )
          : null,
      child: Row(
        spacing: 6 * k,
        children: [
          if (dotColor != null)
            Container(
              width: 7 * k,
              height: 7 * k,
              decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
            ),
          Expanded(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4 * k,
              children: [
                Flexible(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(touch ? 12.0 : 12.5, height: 17.5, weight: FontWeight.w600, color: c.fg),
                  ),
                ),
                ?info,
              ],
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

/// 小框底下的動作（`.status-pop-foot .text-button`）：一列一個，品牌色的字（500，`.text-button` 的粗細），上面一條
/// 接縫（第一個才畫），並提供輕柔按壓與滑過回饋。
class PopAction extends StatefulWidget {
  const PopAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.first = false,
    this.trailing,
    this.trailingMono = false,
    this.more = false,
    this.iconSize = 14,
    this.flush = false,
    this.semanticsLabel,
  });

  /// 圖示大小：統一精緻 13.5–14px。
  final double iconSize;

  final TapIcon icon;
  final String label;
  final String? semanticsLabel;
  final VoidCallback? onTap;

  /// 第一個動作：上面畫一條接縫（`.status-pop-foot` 的 border-top）。
  final bool first;

  /// 右邊的淡色小字（「用量统计」後面的今天花費，或 `/compact` 指令提示）。
  final String? trailing;

  /// 右側輔助字是否使用等寬字體（如 `/compact`）。
  final bool trailingMono;

  /// 點了進下一層：最右邊一個淡色的箭頭（「查询重置次数」的 `.limit-resets-more`）。
  final bool more;

  /// 一體式浮層的貼邊扁平動作列（與 [StatusPopover.flush] 搭配）。
  final bool flush;

  @override
  State<PopAction> createState() => _PopActionState();
}

class _PopActionState extends State<PopAction> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final enabled = widget.onTap != null;
    final color = enabled ? (widget.flush ? c.fg : c.brand) : c.mutedFg;
    final iconColor = enabled ? (widget.flush ? c.mutedFg : c.brand) : c.mutedFg;
    final k = cssPx(context);
    final iconSize = math.min(widget.iconSize, touch ? 13.5 : 14.0);
    final bg = !enabled
        ? null
        : _down
        ? (widget.flush ? c.muted : c.brand.withValues(alpha: 0.10))
        : (!touch && _over ? (widget.flush ? c.muted.withValues(alpha: 0.72) : c.brandSoft) : null);
    final trailingStyle = (widget.trailingMono ? TapText.mono : TapText.sans)(
      touch ? 10.6 : 10.8,
      height: 15.6,
      weight: widget.trailingMono ? FontWeight.w400 : FontWeight.w500,
      color: c.mutedFg,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    final row = Semantics(
      container: true,
      button: true,
      enabled: enabled,
      label: widget.semanticsLabel ?? widget.label,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
        onEnter: (_) => setState(() => _over = true),
        onExit: (_) => setState(() => _over = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: widget.onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: (widget.flush ? (touch ? 36 : 34) : (touch ? 32 : 30)) * k),
            padding: EdgeInsets.symmetric(horizontal: (widget.flush ? (touch ? 12 : 14) : (touch ? 7 : 8)) * k),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: widget.flush ? null : BorderRadius.circular(TapSizes.radiusSm * 0.82 * k),
            ),
            child: Row(
              spacing: (widget.flush ? 8 : 7) * k,
              children: [
                TapIconView(widget.icon, size: iconSize * k, color: iconColor),
                // 名稱占滿剩下的寬：右邊的花費、箭頭貼著右緣（margin-left: auto）。
                Expanded(
                  child: Text(
                    widget.label,
                    style: TapText.sans(touch ? 11.4 : 11.6, height: 16.8, weight: FontWeight.w500, color: color),
                  ),
                ),
                if (widget.trailing case final trailing?) Text(trailing, style: trailingStyle),
                if (widget.more) TapIconView(TapIcon.chevronRight, size: 13.5 * k, color: c.mutedFg),
              ],
            ),
          ),
        ),
      ),
    );
    if (!widget.first) return row;
    if (widget.flush) {
      return Container(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: c.border.withValues(alpha: 0.72), width: k),
          ),
        ),
        child: row,
      );
    }
    // `.status-pop-foot`：上面隔 2、一條柔和接縫、再留 3。
    return Container(
      margin: EdgeInsets.only(top: 2 * k),
      padding: EdgeInsets.only(top: 3 * k),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: c.border.withValues(alpha: 0.78), width: k),
        ),
      ),
      child: row,
    );
  }
}
