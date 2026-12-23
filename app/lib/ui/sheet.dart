// 面板（web/src/Sheet.tsx 的預設 side="page"）：手機上是佔滿畫面、從右側推入的一頁（page_sheet.dart）；電腦上是置中的
// 對話框（styles.css 的 dialog.sheet）：寬 min(480, 視窗寬 − 32)，`wide` 時 min(760, 視窗寬 − 32)；高照內容、最高
// 視窗高 − 48，給了 [height] 時固定 min(height, 視窗高 − 48)（例如子代理的過程是 760）；圓角 14、1px 的框、
// --panel-bg 底、--shadow-overlay 的陰影。上面一列（`.sheet-head`）54 高：左邊標題（15、600），右邊關閉鍵（32 見方、
// 18 的叉，滑過時底色 --muted、叉變 --fg），底下一條接縫。打開時從 0.96 倍淡入（modal-in 250 毫秒、--ease），收起時
// 淡出縮回（modal-out 150 毫秒、ease-in）；背後的遮罩跟手機的一樣，淡入 200 毫秒（ease-out）、收起 180 毫秒（ease-in）。
// 點遮罩（打開 350 毫秒之後，免得打開它的那一下順帶關掉）、按 Esc、按關閉鍵收起。
// 電腦上的數字照網頁端的 CSS 像素乘 desktopPx（整個畫面放大 14/13 之後剛好，見 ui_scale.dart）；觸控而夠寬、不算手機版的
// （平板）照原數。
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import 'icon.dart';
import 'key_focus.dart';
import 'page_sheet.dart';
import 'theme_part.dart';
import 'theme_surface.dart';
import 'ui_scale.dart';

/// 打開一個面板：手機上是一頁（[showPageSheet]），電腦上是置中的對話框。[title] 是標題，[builder] 畫標題列底下的內容
/// （自己決定內距與怎麼捲）；[wide] 是寬的對話框（`is-wide`），[height] 是電腦上固定的高（CSS 像素），[width] 是
/// 電腦上另外指定的寬（CSS 像素，設定是 780）。[liveTitle] 給了時標題照它換（網頁端同一個 Sheet 換 title：通知渠道
/// 添加好之後同一個面板換成那個渠道的一頁）。
Future<T?> showSheet<T>(
  BuildContext context, {
  required String title,
  bool wide = false,
  double? height,
  double? width,
  ValueListenable<String>? liveTitle,
  required WidgetBuilder builder,
}) {
  if (UiScale.mobileOf(context)) {
    return showPageSheet<T>(context, title: title, liveTitle: liveTitle, builder: builder);
  }
  return Navigator.of(context).push(
    _DialogSheetRoute<T>(
      title: title,
      liveTitle: liveTitle,
      wide: wide,
      height: height,
      width: width,
      builder: builder,
      theme: TapTheme.of(context),
    ),
  );
}

/// 遮罩淡入 200 毫秒（整段 250 的前八成）、收起 180 毫秒；對話框淡出要在 150 毫秒內做完（收起那 180 毫秒的後段）。
const _openMs = 250;
const _closeMs = 180;

class _DialogSheetRoute<T> extends PopupRoute<T> {
  _DialogSheetRoute({
    required this.title,
    this.liveTitle,
    required this.wide,
    required this.height,
    this.width,
    required this.builder,
    required this.theme,
  });

  final String title;
  final ValueListenable<String>? liveTitle;
  final bool wide;
  final double? height;
  final double? width;
  final WidgetBuilder builder;

  /// 照打開它的那一處的配色（測試把主題包在首頁裡，推進來的對話框在它外面）。
  final TapTheme theme;

  /// 打開的時刻：剛打開的 350 毫秒內點遮罩不收起。
  final _opened = clock.now();

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => false;

  @override
  String? get barrierLabel => null;

  @override
  Duration get transitionDuration => const Duration(milliseconds: _openMs);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: _closeMs);

  void _backdrop() {
    if (clock.now().difference(_opened).inMilliseconds > 350) navigator?.maybePop();
  }

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) =>
      _page(context, TapTheme.liveOf(context, theme), _modal(animation));

  /// 對話框淡入、放大（modal-in：250ms、--ease；收起 150ms ease-in）。
  static Animation<double> _modal(Animation<double> animation) => CurvedAnimation(
    parent: animation,
    curve: tapEase,
    reverseCurve: const Interval((_closeMs - 150) / _closeMs, 1, curve: Curves.easeIn),
  );

  Widget _page(BuildContext context, TapTheme theme, Animation<double> modal) => TapTheme(
    colors: theme.colors,
    shadows: theme.shadows,
    dark: theme.dark,
    tones: theme.tones,
    look: theme.look,
    child: DefaultTextStyle(
      style: TextStyle(
        color: theme.colors.fg,
        fontSize: 13,
        fontFamily: TapText.sansFamily,
        fontFamilyFallback: TapText.sansFallback,
        decoration: TextDecoration.none,
      ),
      child: _DialogSheet(
        fade: modal,
        title: title,
        liveTitle: liveTitle,
        wide: wide,
        height: height,
        width: width,
        onClose: () => Navigator.of(context).maybePop(),
        child: Builder(builder: builder),
      ),
    ),
  );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    // 遮罩：淺色暖黑 0.3、深色黑色 0.55（`.sheet-backdrop`，跟手機的一頁同一個）。
    final scrim = TapTheme.liveOf(context, theme).dark ? const Color(0x8c000000) : const Color(0x4d141413);
    final fade = CurvedAnimation(
      parent: animation,
      curve: const Interval(0, 200 / _openMs, curve: Curves.easeOut),
      reverseCurve: Curves.easeIn,
    );
    final modal = _modal(animation);
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onTap: _backdrop,
            child: FadeTransition(
              opacity: fade,
              child: ColoredBox(color: scrim),
            ),
          ),
        ),
        // 主題寫了 --panel-backdrop 時，淡入改在對話框的毛玻璃裡面（見 ui/theme_surface.dart 的 PanelBackdrop）。
        FadeTransition(
          opacity: glassOf(TapTheme.liveOf(context, theme)) ? kAlwaysCompleteAnimation : modal,
          child: ScaleTransition(scale: Tween(begin: 0.96, end: 1.0).animate(modal), child: child),
        ),
      ],
    );
  }
}

/// 置中的對話框：上面一列標題與關閉鍵，下面是內容。
class _DialogSheet extends StatelessWidget {
  const _DialogSheet({
    required this.fade,
    required this.title,
    this.liveTitle,
    required this.wide,
    required this.height,
    this.width,
    required this.onClose,
    required this.child,
  });

  /// 淡入淡出（modal-in、modal-out）：有毛玻璃時在這裡淡入。
  final Animation<double> fade;
  final String title;
  final ValueListenable<String>? liveTitle;
  final bool wide;
  final double? height;
  final double? width;
  final VoidCallback onClose;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final size = MediaQuery.sizeOf(context);
    // 網頁端的固定 CSS 像素：滑鼠操作時整個畫面放大 14/13，這裡乘 desktopPx；觸控（寬的平板）照原數。
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final width = math.min((this.width ?? (wide ? 760 : 480)) * px, size.width - 32 * px);
    final most = size.height - 48 * px;
    final fixed = height == null ? null : math.min(height! * px, most);
    // `dialog.sheet`：calc(var(--radius-lg) * 14 / 12)（官方 14，主題可以改）。
    final radius = TapSizes.radiusLg * 14 / 12 * px;
    final head = Container(
      constraints: BoxConstraints(minHeight: 54 * px),
      padding: EdgeInsets.fromLTRB(20 * px, 0, 10 * px, 0),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border(
          bottom: BorderSide(color: c.border, width: px),
        ),
      ),
      child: Row(
        spacing: 12 * px,
        children: [
          Expanded(
            child: Semantics(
              header: true,
              child: _LiveTitle(
                title: title,
                live: liveTitle,
                style: TapText.sans(13.9286, height: 20.8929, weight: FontWeight.w600, color: c.fg),
              ),
            ),
          ),
          _CloseButton(onTap: onClose),
        ],
      ),
    );
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): onClose},
      // 拿著焦點好讓 Esc 收得起；自己不在 Tab 的順序裡（不然 Tab 多停一次、看不到停在哪）。滑鼠操作時打開後焦點移到第一顆
      // （網頁端 overlay.ts 的 focus: 'first'：關閉鍵；觸控不搬）。
      child: _FirstFocus(
        first: !UiScale.touchOf(context),
        child: Center(
          child: Semantics(
            scopesRoute: true,
            namesRoute: true,
            explicitChildNodes: true,
            label: title,
            // `dialog.sheet`：底照 --panel-bg，主題寫了 --panel-backdrop 時後面是毛玻璃（見 ui/theme_surface.dart）；主題的掛勾
            // 樣式（`[data-part="sheet"]`）照它換底、框、圓角、陰影。
            child: ThemePart(
              part: 'sheet',
              effects: false,
              builder: (context, part) {
                final surface = PartSurface(
                  part,
                  paint: ThemePaints.of(context).panel,
                  color: c.bg,
                  border: Border.all(color: c.border, width: px),
                  radius: BorderRadius.circular(radius),
                  shadows: TapTheme.of(context).shadows.shadowOverlay,
                  inset: TapTheme.of(context).shadows.overlayInset,
                  current: c.fg,
                  scale: px,
                );
                final outer = surface.radius?.topLeft.x ?? radius;
                return GlassContainer(
                  fade: fade,
                  width: width,
                  height: fixed,
                  constraints: BoxConstraints(maxHeight: most),
                  decoration: surface.decoration(context),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(innerRadius(outer, px)),
                    child: Column(
                      mainAxisSize: fixed == null ? MainAxisSize.min : MainAxisSize.max,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        head,
                        fixed == null ? Flexible(child: child) : Expanded(child: child),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// 對話框外層的焦點：拿著焦點讓 Esc 收得起，自己不在 Tab 的順序裡。[first] 時打開後（下一格）焦點移到對話框裡的第一個
/// （網頁端 overlay.ts 的 `focus: 'first'`）；裡面已經有元件拿了焦點（自動聚焦的輸入框）時不搬。
class _FirstFocus extends StatefulWidget {
  const _FirstFocus({required this.first, required this.child});

  final bool first;
  final Widget child;

  @override
  State<_FirstFocus> createState() => _FirstFocusState();
}

class _FirstFocusState extends State<_FirstFocus> {
  final _node = FocusNode(debugLabel: '对话框', skipTraversal: true);
  var _moved = false;

  @override
  void dispose() {
    _node.dispose();
    super.dispose();
  }

  /// 自動聚焦落到外層之後（排好版、知道每一個的位置）才移到第一個；只做一次。
  void _focused(bool focused) {
    if (!focused || _moved || !widget.first) return;
    _moved = true;
    Future.microtask(() {
      if (mounted && _node.hasPrimaryFocus) _node.nextFocus();
    });
  }

  @override
  Widget build(BuildContext context) =>
      Focus(focusNode: _node, autofocus: true, onFocusChange: _focused, child: widget.child);
}

/// 關閉鍵（`.icon-button`）：電腦上 32 見方、圓角 8，18 的叉是 --muted-fg；按著（寬的觸控螢幕也是這個對話框）與滑過時底色
/// --muted、叉變 --fg（150 毫秒，`.icon-button:active`）。
class _CloseButton extends StatefulWidget {
  const _CloseButton({required this.onTap});

  final VoidCallback onTap;

  @override
  State<_CloseButton> createState() => _CloseButtonState();
}

class _CloseButtonState extends State<_CloseButton> {
  var _hover = false;
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // `--hit`：滑鼠 32、觸控 34，都乘介面縮放 13/14（電腦上放大後是 32）；圓角 8、叉 18 是固定的 CSS 像素。
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final hit = (touch ? 34 : 32) * 13 / 14;
    final lit = _hover || _down;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * px,
      unit: px,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        button: true,
        label: '关闭',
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
            // 主題的掛勾樣式（`[data-part="icon-button"]`）：滑過、按著的底與叉的顏色。
            child: PartIconBox(
              width: hit,
              height: hit,
              radius: BorderRadius.circular(TapSizes.radiusSm * px),
              color: lit ? c.muted : null,
              ink: lit ? c.fg : c.mutedFg,
              hover: _hover,
              active: _down,
              scale: px,
              duration: TapMotion.fast,
              builder: (ink) => TapIconView(TapIcon.x, size: 18 * px, color: ink),
            ),
          ),
        ),
      ),
    );
  }
}

/// 面板的標題：給了 [live] 時照它換（[showSheet] 的 liveTitle），一行放不下時省略。
class _LiveTitle extends StatelessWidget {
  const _LiveTitle({required this.title, required this.live, required this.style});

  final String title;
  final ValueListenable<String>? live;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    Widget text(String value) => Text(value, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    final live = this.live;
    if (live == null) return text(title);
    return ValueListenableBuilder<String>(valueListenable: live, builder: (context, value, _) => text(value));
  }
}
