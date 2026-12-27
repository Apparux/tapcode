// 電腦版的外框：會話欄固定在左邊，可以收起成一排按鈕、拖動邊緣調整寬度。對應 web/src/App.tsx 的電腦版版面與
// styles.css 的 .app.has-sidebar、.sidebar、.sidebar-toggle、ResizeHandle：
// - 收起、展開鍵固定在視窗左上角（8, 6），側欄開著時在頂端那一列、收著時在那一排的最上面，位置不變；
//   收著時有在等你的會話，右上角寫幾個。⌘B（其他系統 Ctrl+B）也能切換。
// - 開著沒有、寬度記在這台裝置（Prefs 的 sidebar、sidebarWidth），下次打開照舊。
// - 收起、展開一次到位，不做動畫（網頁端 10-xx 改過：動畫的那段時間每一格都要重排整個會話區）。
// - 會話欄、標籤列與正文之間只有一條線：它圍出正在看的那一列、目前的標籤與正文頁（ui/notch_frame.dart）。主題自己畫會話欄或
//   標籤列時照各自的底與接縫畫。
// 還沒做的：會話的分頁列（網頁端電腦版在會話上方）、右側欄。
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../platform/window_chrome.dart';
import '../state/prefs.dart';
import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import '../ui/context_menu.dart' show BrowserContextMenuGuard;
import '../ui/icon.dart';
import '../ui/notch_frame.dart';
import '../ui/pixel_seam.dart';
import '../ui/resize_handle.dart';
import '../ui/theme_part.dart';
import '../ui/theme_surface.dart' show SurfaceBox;
import '../ui/ui_scale.dart';
import 'session/topbar.dart' show CountBadge;
import 'sidebar.dart' show DeskIconButton;
import 'sidebar_rail.dart' show railWidth;

class DesktopShell extends StatefulWidget {
  const DesktopShell({
    super.key,
    required this.prefs,
    required this.waiting,
    required this.sidebar,
    required this.rail,
    required this.child,
    this.active,
    this.lifted = false,
    this.hasMainTabBar = true,
  });

  final Prefs prefs;

  /// 除了正在看的，還有幾個會話在等你（收著時展開鍵上的角標）。
  final int waiting;
  final Widget sidebar;
  final Widget rail;
  final Widget child;

  /// 正在看的是哪一個（會話、團隊、新会话頁）：換了的時候輪廓線的兩處突出滑過去。
  final Object? active;

  /// 標籤頁總覽開著：頁面不在原位，輪廓線收起來（見 [NotchFrame.lifted]）。
  final bool lifted;

  /// 主區頂端是否有帶底線的 46 高頂列（[TabRow] 或電腦版會話頂欄）；離線頁或未帶 [TabRow] 的頁面為 false，窄側欄上方不畫底線。
  final bool hasMainTabBar;

  @override
  State<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends State<DesktopShell> {
  /// 拖動邊緣時的寬度（網頁端的 CSS 像素）；放開才存。
  double? _dragging;

  void _toggle() => widget.prefs.sidebar = !widget.prefs.sidebar;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_key);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_key);
    super.dispose();
  }

  /// ⌘B（其他系統 Ctrl+B）：不管焦點在哪（點過按鈕之後焦點不在任何元件上）都接；用掉了就不再往下傳。
  bool _key(KeyEvent event) {
    if (event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.keyB) return false;
    final keyboard = HardwareKeyboard.instance;
    final mac = defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;
    if ((mac ? !keyboard.isMetaPressed : !keyboard.isControlPressed) ||
        keyboard.isAltPressed ||
        keyboard.isShiftPressed) {
      return false;
    }
    if (mac ? keyboard.isControlPressed : keyboard.isMetaPressed) return false;
    _toggle();
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return ListenableBuilder(
      listenable: widget.prefs,
      builder: (context, _) {
        final tone = notchToneOf(context);
        final open = widget.prefs.sidebar;
        final width = (_dragging ?? widget.prefs.sidebarWidth) * desktopPx;
        final chromeLeading = WindowChrome.leadingOf(context);
        final hasTraffic = chromeLeading > 0;
        final toggleLeft = hasTraffic ? chromeLeading : 8 * desktopPx;
        final toggleTop = (hasTraffic ? 7 : 6) * desktopPx;
        final mainTopLeading = !open && hasTraffic ? math.max(0.0, chromeLeading + 32 * desktopPx - railWidth) : 0.0;
        // Tab 的順序照網頁端的 DOM：會話欄（或收起的那一排）、拖寬的把手、收起展開鍵、會話區，各是一塊走完再換下一塊
        // （照畫面上的位置排的話，左上角的收起鍵與頂欄、會話欄的列會交錯）。
        Widget block(double order, Widget child) => FocusTraversalOrder(
          order: NumericFocusOrder(order),
          child: FocusTraversalGroup(child: child),
        );
        const clear = Color(0x00000000);
        Widget grounded(Widget child) => TapTheme.of(context).copyWith(colors: notchColors(c, tone), child: child);
        return FocusTraversalGroup(
          policy: OrderedTraversalPolicy(),
          child: Stack(
            children: [
              NotchFrame(
                tone: tone,
                side: open ? width : railWidth,
                active: widget.active,
                lifted: widget.lifted,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (open)
                      block(
                        1,
                        SizedBox(
                          width: width,
                          // Container 會讓出邊線的寬度（右邊那條 1px 的線不壓在內容上，跟網頁端一樣）。
                          // 主題的掛勾樣式（`[data-part="sidebar"]`）：底、框、陰影。
                          child: ThemePart(
                            part: 'sidebar',
                            effects: false,
                            // `.sidebar` 的 --sidebar-bg（主題包可以是漸層或圖檔）；右緣的接縫對齊實體像素畫。
                            builder: (context, part) => pixelSeamed(
                              context,
                              PartSurface(
                                part,
                                paint: ThemePaints.of(context).sidebar,
                                color: tone == null ? c.sidebarBg : clear,
                                border: Border(right: BorderSide(color: tone == null ? c.sidebarBorder : clear)),
                                current: c.fg,
                                scale: desktopPx,
                              ),
                              (decoration) => Container(decoration: decoration, child: grounded(widget.sidebar)),
                            ),
                          ),
                        ),
                      )
                    else if (hasTraffic)
                      block(
                        1,
                        SizedBox(
                          width: railWidth,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              // 側欄收起且有紅黃綠時，紅黃綠橫跨左端與標籤列：上方 46 與標籤列共用同一底色與底線，不畫右邊線切過按鈕。
                              tone == null
                                  ? _railTopCap(c)
                                  : const SizedBox(height: 46 * desktopPx, child: WindowDragSurface()),
                              Expanded(child: grounded(widget.rail)),
                            ],
                          ),
                        ),
                      )
                    else
                      block(1, grounded(widget.rail)),
                    Expanded(
                      child: MainTopBarInset(leading: mainTopLeading, child: block(4, widget.child)),
                    ),
                  ],
                ),
              ),
              if (open)
                Positioned(
                  left: width - 7 * desktopPx,
                  top: 0,
                  bottom: 0,
                  width: 7 * desktopPx,
                  child: BrowserContextMenuGuard(
                    child: FocusTraversalOrder(order: const NumericFocusOrder(2), child: _handle()),
                  ),
                ),
              Positioned(
                left: toggleLeft,
                top: toggleTop,
                child: BrowserContextMenuGuard(
                  child: FocusTraversalOrder(
                    order: const NumericFocusOrder(3),
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        DeskIconButton(
                          icon: open ? TapIcon.panelLeftClose : TapIcon.panelLeftOpen,
                          label: open
                              ? '收起侧栏'
                              : widget.waiting > 0
                              ? '展开侧栏（${widget.waiting} 个在等你）'
                              : '展开侧栏',
                          color: c.fg,
                          onTap: _toggle,
                        ),
                        if (!open && widget.waiting > 0)
                          Positioned(top: -4, right: -6, child: ExcludeSemantics(child: CountBadge(widget.waiting))),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// 側欄收起且有紅黃綠時，窄側欄上方的 46 頂列左端銜接塊：主區有標籤列頂欄時與 [TabRow] 共用同款底色與底線，否則同主區底色且無底線。
  Widget _railTopCap(TapColors c) {
    if (!widget.hasMainTabBar) {
      return SurfaceBox(
        paint: ThemePaints.of(context).session,
        color: c.sessionBg,
        child: const SizedBox(height: 46 * desktopPx, child: WindowDragSurface()),
      );
    }
    return ThemePart(
      part: 'tabbar',
      effects: false,
      builder: (context, tabbar) {
        if (tabbar.isEmpty) {
          return PixelSeams(
            border: Border(
              bottom: BorderSide(color: c.border, width: desktopPx),
            ),
            child: Container(height: 46 * desktopPx, color: c.surface, child: const WindowDragSurface()),
          );
        }
        return Container(
          height: 46 * desktopPx,
          decoration: PartSurface(
            tabbar,
            color: c.surface,
            inset: [BoxShadow(color: c.border, offset: const Offset(0, -desktopPx))],
            current: c.fg,
            scale: desktopPx,
          ).decoration(context),
          child: const WindowDragSurface(),
        );
      },
    );
  }

  /// 拖動會話欄的右緣調整寬度（`ResizeHandle`）：220–440，放開時存起來；雙擊回到 272，方向鍵每次 16。
  Widget _handle() => ResizeHandle(
    label: '调整会话栏宽度',
    bar: ResizeBar.right,
    px: desktopPx,
    value: _dragging ?? widget.prefs.sidebarWidth,
    onStart: () => setState(() => _dragging = widget.prefs.sidebarWidth),
    onDrag: (dx) =>
        setState(() => _dragging = ((_dragging ?? widget.prefs.sidebarWidth) + dx / desktopPx).clamp(220, 440)),
    onEnd: () {
      if (_dragging != null) widget.prefs.sidebarWidth = _dragging!;
      setState(() => _dragging = null);
    },
    onReset: () => widget.prefs.sidebarWidth = 272,
    onStep: (step) => widget.prefs.sidebarWidth = (widget.prefs.sidebarWidth + step * 16).clamp(220, 440),
  );
}
