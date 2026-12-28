// 手機上的「一頁」（web/src/Sheet.tsx 的 side="page" 與 styles.css 的 `dialog.sheet.is-page`）：佔滿畫面，從右側推入
// （--dur-panel 280 毫秒、--ease），往右滑收起（橫著拖超過 10 才算，放手時拖過三分之一寬或近期速度超過 0.4 px/ms 就
// 收起，不然彈回；判定為橫向之後頁面裡的捲動區不再上下捲，見 ui/swipe_lock.dart 的 PanelSwipeBack）；背後的遮罩跟著
// 淡出。上面一列（`.sheet-head`）左邊返回、標題置中，底下一條接縫。Esc 收起。
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../platform/window_chrome.dart';
import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import 'icon.dart';
import 'key_focus.dart';
import 'panel_motion.dart';
import 'swipe_lock.dart';
import 'theme_part.dart';
import 'theme_surface.dart';
import 'ui_scale.dart' show UiScale, desktopPx;

/// 打開一頁：[title] 寫在上面一列的正中間，[builder] 畫內容（自己決定怎麼捲）。
/// 頁面照打開它的那一處的配色（測試把主題包在首頁裡，推進來的頁面在它外面）。
/// 一頁裡的第二層（設定的分類，`Sheet` 的 back）：[back] 是上一層的名稱，寫在返回鍵的箭頭後面；[onClose] 給了時
/// 右上角多一顆「关闭」（收起整疊）；[footer] 固定在頁面底部、不跟著內容捲（設定的「保存」）。頁面裡用 PopScope
/// 擋住返回時（還有沒保存的更改），往右滑放手也照它：彈回原位，交給 PopScope 處理。
/// [path] 是更上面幾層的名稱（「Claude Code · 多组配置」），寫在標題下面一行小字：深處的一頁只看返回鍵分不出在哪裡。
/// [action] 是右上角那一格的操作（表格整頁的「复制」），跟 [onClose] 二選一。
/// [removeUntil] 給了時，推入完成後收掉它以上的頁（設定裡換到另一類：返回回到設定首頁，與返回鍵寫的一致）。
Future<T?> showPageSheet<T>(
  BuildContext context, {
  required String title,
  required WidgetBuilder builder,
  String? back,
  String? path,
  VoidCallback? onClose,
  WidgetBuilder? action,
  WidgetBuilder? footer,
  ValueListenable<String>? liveTitle,
  RoutePredicate? removeUntil,
}) {
  final route = _PageSheetRoute<T>(
    title: title,
    liveTitle: liveTitle,
    builder: builder,
    theme: TapTheme.of(context),
    back: back,
    path: path,
    onClose: onClose,
    action: action,
    footer: footer,
  );
  final navigator = Navigator.of(context);
  return removeUntil == null ? navigator.push(route) : navigator.pushAndRemoveUntil(route, removeUntil);
}

class _PageSheetRoute<T> extends PageRoute<T> with PanelGestureRoute<T> {
  _PageSheetRoute({
    required this.title,
    this.liveTitle,
    required this.builder,
    required this.theme,
    this.back,
    this.path,
    this.onClose,
    this.action,
    this.footer,
  });

  final String title;
  final ValueListenable<String>? liveTitle;
  final WidgetBuilder builder;
  final TapTheme theme;
  final String? back;
  final String? path;
  final VoidCallback? onClose;
  final WidgetBuilder? action;
  final WidgetBuilder? footer;

  Widget _themed(BuildContext context, Widget child) => _themedWith(TapTheme.liveOf(context, theme), child);

  Widget _themedWith(TapTheme theme, Widget child) => TapTheme(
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
      child: child,
    ),
  );

  @override
  bool get opaque => false;

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  @override
  bool get maintainState => true;

  // 推入照 `panel-in var(--dur-panel) var(--ease)`（官方 280ms，主題可以改）；收起是寫死的 200ms ease-in。
  @override
  Duration get transitionDuration => TapMotion.panel;

  @override
  Duration get reverseTransitionDuration => TapMotion.normal;

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) => _themed(
    context,
    _PageSheet(
      title: title,
      liveTitle: liveTitle,
      onBack: () => Navigator.of(context).maybePop(),
      back: back,
      path: path,
      onClose: onClose,
      action: action,
      footer: footer,
      child: Builder(builder: builder),
    ),
  );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    // 遮罩：淺色暖黑 0.3、深色黑色 0.55（`.sheet-backdrop`），跟著頁面推出去淡掉。
    final scrim = TapTheme.liveOf(context, theme).dark ? const Color(0x8c000000) : const Color(0x4d141413);
    final curved = panelLinearMotion
        ? animation
        : CurvedAnimation(parent: animation, curve: tapEase, reverseCurve: Curves.easeIn);
    return Stack(
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: FadeTransition(
              opacity: animation,
              child: ColoredBox(color: scrim),
            ),
          ),
        ),
        SlideTransition(
          position: Tween(begin: const Offset(1, 0), end: Offset.zero).animate(curved),
          child: PanelSwipeBack(route: this, child: child),
        ),
      ],
    );
  }
}

/// 一頁的樣子：上面一列（52 高：左邊返回、標題置中、底下一條接縫），下面是內容。第二層的返回鍵寫著上一層的名稱
/// （`.sheet-back`：20 的箭頭接 13×縮放的字），右上角是「关闭」（`.icon-button`：18 的叉）。
class _PageSheet extends StatelessWidget {
  const _PageSheet({
    required this.title,
    this.liveTitle,
    required this.onBack,
    required this.child,
    this.back,
    this.path,
    this.onClose,
    this.action,
    this.footer,
  });

  final String title;

  /// 給了時標題照它換（[showPageSheet] 的 liveTitle）。
  final ValueListenable<String>? liveTitle;
  final VoidCallback onBack;
  final Widget child;
  final String? back;
  final String? path;
  final VoidCallback? onClose;
  final WidgetBuilder? action;
  final WidgetBuilder? footer;

  Widget _titleText(TextStyle style) {
    Widget text(String value) => Text(value, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    final live = liveTitle;
    if (live == null) return text(title);
    return ValueListenableBuilder<String>(valueListenable: live, builder: (context, value, _) => text(value));
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final media = MediaQuery.of(context);
    final top = media.padding.top;
    final keyboard = media.viewInsets.bottom;
    final touch = UiScale.touchOf(context);
    final chromeLeading = WindowChrome.leadingOf(context);
    // 僅於 Mac 原生 App 窄視窗（< 768，有紅黃綠）收齊頂列高度為 46 * desktopPx，使內容中心與紅黃綠對齊；網頁、iOS、iPad 不變。
    final alignChrome = chromeLeading > 0 && UiScale.mobileOf(context);
    final leftPad = chromeLeading > 0 ? math.max(6.0, chromeLeading) : 6.0;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): onBack},
      // 自己不在 Tab 的順序裡（只是讓 Esc 收得起）。
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        // 整頁是面板的底（`dialog.sheet` 的 --panel-bg），上面那一列是頁面的底（`.sheet-head` 的 --bg）：官方的兩個一樣，
        // 主題包可以分開（claude 的浅色是白的面板配暖白的標題列）。面板的底可以是漸層、圖檔或半透明，主題寫了
        // --panel-backdrop 時後面是毛玻璃（見 ui/theme_surface.dart）。
        child: SurfaceBox(
          paint: ThemePaints.of(context).panel,
          backdrop: true,
          color: c.bg,
          child: Padding(
            padding: EdgeInsets.only(top: top, bottom: keyboard),
            child: MediaQuery(
              // 已由外層 Padding 消費軟鍵盤高度，向下移除 bottom viewInsets（鍵盤開著時亦移除底部安全區）避免雙重抬起。
              data: media.copyWith(
                viewInsets: media.viewInsets.copyWith(bottom: 0),
                padding: keyboard > 0 ? media.padding.copyWith(bottom: 0) : media.padding,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    constraints: BoxConstraints(minHeight: alignChrome ? 46 * desktopPx : 52),
                    decoration: BoxDecoration(
                      color: c.bg,
                      border: Border(bottom: BorderSide(color: c.border)),
                    ),
                    child: WindowDragStack(
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(leftPad, 0, 8, 0),
                        child: LayoutBuilder(
                          builder: (context, box) {
                            final minSide = back != null ? 88.0 : 44.0;
                            final maxTitle = box.maxWidth.isFinite
                                ? math.max(0.0, box.maxWidth - minSide * 2)
                                : double.infinity;
                            return Row(
                              children: [
                                // 返回（`.sheet-back`）：品牌色的左箭頭；觸控熱區透明外擴至 ≥40×40。
                                Expanded(
                                  child: Align(
                                    alignment: Alignment.centerLeft,
                                    child: FocusTap(
                                      onTap: onBack,
                                      radius: TapSizes.radiusSm,
                                      child: Semantics(
                                        container: true,
                                        button: true,
                                        label: back == null ? '返回' : '返回$back',
                                        onTap: onBack,
                                        excludeSemantics: true,
                                        child: GestureDetector(
                                          behavior: HitTestBehavior.opaque,
                                          onTap: onBack,
                                          child: Container(
                                            constraints: BoxConstraints(
                                              minWidth: touch ? 40 : 0,
                                              minHeight: touch ? 40 : 34 * 13 / 14,
                                            ),
                                            height: touch ? 40 : 34 * 13 / 14,
                                            alignment: Alignment.centerLeft,
                                            padding: const EdgeInsets.fromLTRB(2, 0, 10, 0),
                                            child: back == null
                                                ? Center(
                                                    widthFactor: 1,
                                                    child: TapIconView(TapIcon.chevronLeft, size: 24, color: c.brand),
                                                  )
                                                : Row(
                                                    mainAxisSize: MainAxisSize.min,
                                                    spacing: 1,
                                                    children: [
                                                      TapIconView(TapIcon.chevronLeft, size: 20, color: c.brand),
                                                      Flexible(
                                                        child: Text(
                                                          back!,
                                                          maxLines: 1,
                                                          overflow: TextOverflow.ellipsis,
                                                          style: TapText.sans(
                                                            13,
                                                            height: 19.5,
                                                            color: c.brand,
                                                            letterSpacing: noSpacing,
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                // 限制標題最大寬度並居中，長標題不擠扁左右返回與關閉按鈕。
                                Flexible(
                                  flex: 0,
                                  child: ConstrainedBox(
                                    constraints: BoxConstraints(maxWidth: maxTitle),
                                    child: IgnorePointer(
                                      ignoring: WindowChrome.isMacOS,
                                      child: Semantics(
                                        header: true,
                                        child: path == null
                                            ? _titleText(
                                                TapText.sans(
                                                  13.9286,
                                                  height: 20.8929,
                                                  weight: FontWeight.w600,
                                                  color: c.fg,
                                                ),
                                              )
                                            : Column(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  _titleText(
                                                    TapText.sans(
                                                      13.9286,
                                                      height: 18,
                                                      weight: FontWeight.w600,
                                                      color: c.fg,
                                                    ),
                                                  ),
                                                  Text(
                                                    path!,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TapText.sans(11, height: 15, color: c.mutedFg),
                                                  ),
                                                ],
                                              ),
                                      ),
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: onClose == null && action == null
                                      ? const SizedBox()
                                      : Align(
                                          alignment: Alignment.centerRight,
                                          child: onClose == null ? Builder(builder: action!) : _Close(onTap: onClose!),
                                        ),
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                  // 點頁面的空白處收起鍵盤（網頁端點了輸入框以外的地方，輸入框就失去焦點）；按鈕、輸入框自己的點按優先。
                  Expanded(
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      excludeFromSemantics: true,
                      onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
                      child: child,
                    ),
                  ),
                  if (footer != null) Builder(builder: footer!),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 右上角的「关闭」（`.icon-button`）：觸控 34×縮放見方、18 的叉（--muted-fg），按著時底色 --muted、叉變 --fg。
class _Close extends StatefulWidget {
  const _Close({required this.onTap});

  final VoidCallback onTap;

  @override
  State<_Close> createState() => _CloseState();
}

class _CloseState extends State<_Close> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    // 主題的掛勾樣式（`[data-part="icon-button"]`）：按著的底與叉的顏色；觸控熱區透明外擴至 40×40。
    final iconBox = PartIconBox(
      width: 34 * 13 / 14,
      height: 34 * 13 / 14,
      radius: BorderRadius.circular(TapSizes.radiusSm),
      color: _down ? c.muted : null,
      ink: _down ? c.fg : c.mutedFg,
      active: _down,
      builder: (ink) => TapIconView(TapIcon.x, size: 18, color: ink),
    );
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        label: '关闭',
        onTap: widget.onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _down = true),
          onTapUp: (_) => setState(() => _down = false),
          onTapCancel: () => setState(() => _down = false),
          onTap: widget.onTap,
          child: touch ? SizedBox(width: 40, height: 40, child: Center(child: iconBox)) : iconBox,
        ),
      ),
    );
  }
}
