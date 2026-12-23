// 右側欄的分頁列。對應 web/src/IconTabs.tsx 與 inspector.css 的 .itabs、.insp-tabs、.insp-tab、.insp-badge：淺灰軌道裡一排
// 圖示，選中的那一個浮起來、在圖示後面寫出名稱；數字（改了幾個檔案、開著幾個終端）是每一格右上角的角標。全部排在一列，
// 不收進「更多」；放不下名稱時選中的也只留圖示（.is-compact），再窄就把每一格壓窄一點。
// 數字照網頁端量的（app/tool/spec/measure.mjs 的 inspector 情境）：
// - 手機的面板（`.is-sheet`）：軌道 40 高（內距 2、間隔 2、圓角 9），每一格至少 36 見方、左右 9（選中的右邊 12），圖示 17，
//   名稱 13、500；角標貼著右上角。放不下名稱時每一格最窄 30。
// - 電腦的右側欄：軌道 30 高，每一格至少 26 見方、左右 5（選中的 7 與 10），圖示 15，名稱 13（CSS 像素）；角標往外 2、3。
//   放不下名稱時每一格最窄 20。
// 方向鍵在幾格之間換（logic/inspector.dart 的 tabStep）。電腦上滑過沒寫名稱的分頁（放不下名稱時也包括選中的那一個），下面浮出
// 它是什麼（深色的小標籤，馬上出現、不擋住按鈕）；觸控沒有滑過，名稱在無障礙的名稱裡。
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../logic/inspector.dart' show tabStep;
import '../../theme/theme.dart';
import '../../ui/float_portal.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/ui_scale.dart';

/// 一個分頁：名稱、圖示、角標上的數字（空的不寫）。
typedef IconTab<T> = ({T id, String label, TapIcon icon, String count});

class IconTabs<T> extends StatefulWidget {
  const IconTabs({
    super.key,
    required this.items,
    required this.selected,
    required this.onSelect,
    required this.label,
    required this.sheet,
  });

  final List<IconTab<T>> items;
  final T selected;
  final ValueChanged<T> onSelect;

  /// 整列的名稱（「详情、交付、改动…」）。
  final String label;

  /// 手機的面板（大一號）；不然是電腦的右側欄。
  final bool sheet;

  @override
  State<IconTabs<T>> createState() => _IconTabsState<T>();
}

class _IconTabsState<T> extends State<IconTabs<T>> {
  final _scroll = ScrollController();
  final _tabKeys = <T, GlobalKey>{};
  var _canScrollLeft = false;
  var _canScrollRight = false;
  var _scrollable = false;
  var _maskScheduled = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_syncMasks);
    _scheduleReveal(animate: false);
  }

  @override
  void didUpdateWidget(IconTabs<T> old) {
    super.didUpdateWidget(old);
    if (old.selected != widget.selected || old.items.length != widget.items.length) {
      final ids = {for (final item in widget.items) item.id};
      _tabKeys.removeWhere((id, _) => !ids.contains(id));
      _scheduleReveal(animate: old.selected != widget.selected);
    }
  }

  @override
  void dispose() {
    _scroll.removeListener(_syncMasks);
    _scroll.dispose();
    super.dispose();
  }

  GlobalKey _keyFor(T id) => _tabKeys.putIfAbsent(id, () => GlobalKey(debugLabel: 'icon-tab-$id'));

  void _scheduleMaskSync() {
    if (_maskScheduled) return;
    _maskScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _maskScheduled = false;
      _syncMasks();
    });
  }

  void _syncMasks() {
    if (!mounted) return;
    if (!_scrollable || !_scroll.hasClients) {
      if (_canScrollLeft || _canScrollRight) {
        setState(() {
          _canScrollLeft = false;
          _canScrollRight = false;
        });
      }
      return;
    }
    final pos = _scroll.position;
    if (!pos.hasContentDimensions) return;
    final left = pos.pixels > 1.0;
    final right = pos.pixels < pos.maxScrollExtent - 1.0;
    if (left != _canScrollLeft || right != _canScrollRight) {
      setState(() {
        _canScrollLeft = left;
        _canScrollRight = right;
      });
    }
  }

  void _scheduleReveal({required bool animate}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollable || !_scroll.hasClients) return;
      final ctx = _tabKeys[widget.selected]?.currentContext;
      if (ctx == null) return;
      final duration = animate && !MediaQuery.disableAnimationsOf(context) ? TapMotion.normal : Duration.zero;
      Scrollable.ensureVisible(ctx, alignment: 0.5, duration: duration, curve: tapEase);
      _syncMasks();
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final dark = TapTheme.of(context).dark;
    final items = widget.items;
    final sheet = widget.sheet;
    // 網頁端寫死的 CSS 像素：電腦上乘 desktopPx（整個畫面放大 14/13 之後剛好）。
    final k = sheet ? 1.0 : desktopPx;
    final tab = (sheet ? 36.0 : 26.0) * k;
    final icon = (sheet ? 17.0 : 15.0) * k;
    final pad = (sheet ? 9.0 : 5.0) * k;
    final onLeft = (sheet ? 9.0 : 7.0) * k;
    final onRight = (sheet ? 12.0 : 10.0) * k;
    final gap = 5.0 * k;
    // 名稱：手機 14×縮放（13），電腦 13（CSS 像素，放大前是 13×13/14）。
    final font = sheet ? 13.0 : 13 * 13 / 14;
    final style = TapText.sans(font, height: font * 1.5, weight: FontWeight.w500, color: c.fg);
    final at = math.max(0, items.indexWhere((item) => item.id == widget.selected));
    return LayoutBuilder(
      builder: (context, box) {
        // 放不放得下名稱：照寫著名稱的那一列算（網頁端量一份看不見的同一列）。
        final painter = TextPainter(
          text: TextSpan(text: items.isEmpty ? '' : items[at].label, style: style),
          textDirection: TextDirection.ltr,
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1,
        )..layout();
        final named = onLeft + icon + gap + painter.width.ceilToDouble() + onRight;
        painter.dispose();
        final plain = math.max(tab, pad * 2 + icon);
        final edge = 2 * k;
        final full = edge * 2 + named + math.max(0, items.length - 1) * (plain + edge);
        // 分頁數達 7 個以上且超出寬度時改為橫向可滑，始終保留選中項文字標籤與舒適點按寬度，不再強壓成無字小圖示。
        final scrollable = items.length >= 7 && full > box.maxWidth;
        final compact = !scrollable && full > box.maxWidth;
        if (_scrollable != scrollable) {
          _scrollable = scrollable;
          _scheduleMaskSync();
          if (scrollable) _scheduleReveal(animate: false);
        }
        // 放不下名稱時每一格一樣寬，再窄就一起壓窄（最窄手機 30、電腦 20）。
        final squeezed = compact
            ? ((box.maxWidth - edge * 2 - math.max(0, items.length - 1) * edge) / math.max(1, items.length)).clamp(
                (sheet ? 30.0 : 20.0) * k,
                plain,
              )
            : plain;
        final row = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (index, item) in items.indexed) ...[
              if (index > 0) SizedBox(width: edge),
              _Tab(
                key: scrollable ? _keyFor(item.id) : null,
                item: item,
                on: index == at,
                named: index == at && !compact,
                width: index == at && !compact ? null : squeezed,
                height: tab,
                icon: icon,
                padding: index == at && !compact ? EdgeInsets.only(left: onLeft, right: onRight) : EdgeInsets.zero,
                gap: gap,
                style: style,
                sheet: sheet,
                dark: dark,
                onTap: () => widget.onSelect(item.id),
              ),
            ],
          ],
        );
        final radius = TapSizes.radiusSm * 9 / 8 * k;
        final showLeft = scrollable && _scroll.hasClients && _canScrollLeft;
        final showRight = scrollable && (!_scroll.hasClients || _canScrollRight);
        return Align(
          alignment: Alignment.centerLeft,
          child: Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: (node, event) {
              if (event is! KeyDownEvent) return KeyEventResult.ignored;
              final key = switch (event.logicalKey) {
                LogicalKeyboardKey.arrowLeft => 'ArrowLeft',
                LogicalKeyboardKey.arrowRight => 'ArrowRight',
                LogicalKeyboardKey.home => 'Home',
                LogicalKeyboardKey.end => 'End',
                _ => '',
              };
              final index = tabStep(key, at, items.length);
              if (index == null) return KeyEventResult.ignored;
              // 焦點在某一格上（用 Tab 移進來的）：換上的那一格接過焦點。
              _arrowMoved = index != at && FocusManager.instance.primaryFocus is TapFocusNode;
              widget.onSelect(items[index].id);
              return KeyEventResult.handled;
            },
            child: Semantics(
              label: widget.label,
              explicitChildNodes: true,
              child: DecoratedBox(
                decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(radius)),
                child: scrollable
                    ? ClipRRect(
                        borderRadius: BorderRadius.circular(radius),
                        child: Stack(
                          children: [
                            NotificationListener<ScrollMetricsNotification>(
                              onNotification: (_) {
                                _scheduleMaskSync();
                                return false;
                              },
                              child: SingleChildScrollView(
                                controller: _scroll,
                                scrollDirection: Axis.horizontal,
                                padding: EdgeInsets.all(edge),
                                child: row,
                              ),
                            ),
                            if (showLeft)
                              Positioned(
                                left: 0,
                                top: 0,
                                bottom: 0,
                                width: 22 * k,
                                child: IgnorePointer(
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      gradient: LinearGradient(
                                        begin: Alignment.centerLeft,
                                        end: Alignment.centerRight,
                                        colors: [c.muted, c.muted.withValues(alpha: 0)],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            if (showRight)
                              Positioned(
                                right: 0,
                                top: 0,
                                bottom: 0,
                                width: 22 * k,
                                child: IgnorePointer(
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      gradient: LinearGradient(
                                        begin: Alignment.centerRight,
                                        end: Alignment.centerLeft,
                                        colors: [c.muted, c.muted.withValues(alpha: 0)],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      )
                    : Padding(padding: EdgeInsets.all(edge), child: row),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _Tab<T> extends StatefulWidget {
  const _Tab({
    super.key,
    required this.item,
    required this.on,
    required this.named,
    required this.width,
    required this.height,
    required this.icon,
    required this.padding,
    required this.gap,
    required this.style,
    required this.sheet,
    required this.dark,
    required this.onTap,
  });

  final IconTab<T> item;
  final bool on;

  /// 寫出名稱（選中的那一格，放得下時）。
  final bool named;

  /// 沒寫名稱的一格的寬；寫名稱的照內容。
  final double? width;
  final double height;
  final double icon;
  final EdgeInsets padding;
  final double gap;
  final TextStyle style;
  final bool sheet;
  final bool dark;
  final VoidCallback onTap;

  @override
  State<_Tab<T>> createState() => _TabState<T>();
}

/// 剛用方向鍵換了分頁：換上的那一格接過焦點（網頁端的 roving tabindex：只有選中的那一格在 Tab 的順序裡，方向鍵換分頁時
/// 焦點跟著過去）。
var _arrowMoved = false;

class _TabState<T> extends State<_Tab<T>> {
  var _hover = false;
  final _tip = FloatPortalController();
  final _focus = TapFocusNode(debugLabel: 'tab');

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _hovering(bool on) {
    setState(() => _hover = on);
    // 滑過沒寫名稱的分頁才浮出名稱（`.insp-tab:not(.is-on):hover::after`、`.is-compact .is-on:hover::after`）。
    if (on && !widget.named && !UiScale.touchOf(context)) {
      _tip.show();
    } else {
      _tip.hide();
    }
  }

  /// 浮出的名稱（`::after`）：在這一格下面 8、置中；panelBg 底、1px border、fg 字（與 TitleTip 一致），120 毫秒淡入。
  Widget _tipLayer(BuildContext context, OverlayChildLayoutInfo info) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = widget.sheet ? 1.0 : desktopPx;
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final name = widget.item.count.isEmpty ? widget.item.label : '${widget.item.label} ${widget.item.count}';
    return Positioned(
      left: anchor.center.dx,
      top: anchor.bottom + 8 * k,
      child: FractionalTranslation(
        translation: const Offset(-0.5, 0),
        child: IgnorePointer(
          child: ExcludeSemantics(
            child: TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: 1),
              duration: TapMotion.fast,
              curve: tapEase,
              builder: (context, value, child) => Opacity(opacity: value, child: child),
              child: Container(
                padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 5 * k),
                decoration: BoxDecoration(
                  color: c.panelBg,
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
                  boxShadow: scaledShadows(theme.shadows.shadowFloat, k),
                ),
                child: Text(
                  name,
                  maxLines: 1,
                  softWrap: false,
                  style: TapText.sans(11.1429, height: 11.1429 * 1.3, color: c.fg),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  void didUpdateWidget(_Tab<T> old) {
    super.didUpdateWidget(old);
    if (widget.on && !old.on && _arrowMoved) {
      _arrowMoved = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
    // 換成寫出名稱的那一格（點了它）：收起浮出的名稱。
    if (widget.named && _tip.isShowing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.named) _tip.hide();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final item = widget.item;
    final on = widget.on;
    final k = widget.sheet ? 1.0 : desktopPx;
    // 選中的浮起來（`.insp-tab.is-on`）：白底、一道淡陰影與 1px 的框；深色是 --border-strong 的底、沒有陰影。
    final color = on || _hover ? c.fg : c.mutedFg;
    final name = item.count.isEmpty ? item.label : '${item.label} ${item.count}';
    final face = Container(
      width: widget.width,
      height: widget.height,
      constraints: BoxConstraints(minWidth: widget.height),
      padding: widget.padding,
      decoration: BoxDecoration(
        color: on ? (widget.dark ? c.borderStrong : c.panelBg) : null,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
        boxShadow: on && !widget.dark
            ? [
                BoxShadow(color: const Color(0x1a141413), offset: Offset(0, 1 * k), blurRadius: 2 * k),
                BoxShadow(color: c.border, spreadRadius: 1 * k),
              ]
            : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          TapIconView(item.icon, size: widget.icon, color: color),
          if (widget.named) ...[
            SizedBox(width: widget.gap),
            Text(item.label, maxLines: 1, softWrap: false, style: widget.style.copyWith(color: color)),
          ],
        ],
      ),
    );
    return FocusTap(
      onTap: widget.onTap,
      focusNode: _focus,
      traverse: on,
      radius: TapSizes.radiusSm * 7 / 8 * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        selected: on,
        label: name,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: (_) => _hovering(true),
          onExit: (_) => _hovering(false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: FloatPortal.layoutBuilder(
              controller: _tip,
              overlayChildBuilder: _tipLayer,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  face,
                  if (item.count.isNotEmpty)
                    Positioned(
                      top: widget.sheet ? 1 * k : -1 * k,
                      right: widget.sheet ? 1 * k : -2 * k,
                      child: _Badge(item.count, k: k),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 角標（`.insp-badge`）：13 高的膠囊，說明灰底、外圈一道 1.5 的軌道色，9px、600 的字。
class _Badge extends StatelessWidget {
  const _Badge(this.count, {required this.k});

  final String count;
  final double k;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return IgnorePointer(
      child: Container(
        height: 13 * k,
        constraints: BoxConstraints(minWidth: 13 * k),
        padding: EdgeInsets.symmetric(horizontal: 3 * k),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: c.mutedFg,
          borderRadius: BorderRadius.circular(999),
          boxShadow: [BoxShadow(color: c.muted, spreadRadius: 1.5 * k)],
        ),
        child: Text(
          count,
          style: TapText.sans(9 * k, height: 13 * k, weight: FontWeight.w600, color: c.bg),
        ),
      ),
    );
  }
}
