// 右鍵（觸控上是長按）、「⋯」打開的選單。對應 web/src/ContextMenu.tsx 的 ContextMenu、useMenuLevels、MenuBody 與
// styles.css 的 .context-menu、menuLevel.css：
// - 位置照 web/src/menuPlace.ts（lib/logic/menu_place.dart）：右邊放得下就從 x 往右，放不下時下拉的貼著範圍的右緣；
//   從手機的會話欄抽屜打開時左右不超出抽屜。
// - 一項一行（15 的圖示、名稱，有的右邊一段淡色的等寬小字）：觸控時 44 高，滑鼠時 32；`separated` 的上面隔 9、中間一條
//   接縫色的線；有下一層的右邊一個箭頭。項目、一層一層的資料與危險操作的排法在 lib/logic/menu_entry.dart。
// - 危險的項目先在選單裡換成一句確認（「取消」與紅色的確認鍵，0.6 秒後才按得下），再點一次才做；有下一層的項目在同一個
//   選單裡換成下一層（上面一列返回與標題、一句說明，收起來的危險操作是紅字），換層時寬高平滑變化、內容滑入
//   （ui/level_motion.dart）。
// - 執行中那一項的圖示換成轉圈、其他項目按不下；做完收起，失敗時把原因寫在選單最下面，不收起。
// - 點外面、Esc（在下一層或確認時回上一層）、切到別的 App、視窗大小變了（選單裡的輸入框正在打字時除外）時收起；出現時
//   淡入並從上方縮放一點（menu-in，160ms），收起時淡出、縮一點（menu-out，120ms，收起中點不到）。
// - 鍵盤（ui/menu_focus.dart）：電腦上打開、換一層、換成確認時焦點放到第一項（確認時是「取消」），上下鍵在項目間移動，
//   Enter 執行，Tab 收起；用鍵盤移到的那一項是淡灰底（跟滑過一樣）。收起後焦點回到打開前的地方（輸入框接著打字）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart' show HitTestResult, RenderEditable;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../logic/menu_entry.dart';
import '../logic/menu_place.dart';
import '../platform/page.dart' show suppressBrowserContextMenu;
import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import 'controls.dart';
import 'drop_menu.dart' show LevelHead;
import 'float_portal.dart' show RouteBackGuard;
import 'icon.dart';
import 'level_motion.dart';
import 'menu_focus.dart';
import 'option_menu.dart' show DangerButton;
import 'theme_part.dart';
import 'theme_surface.dart';
import 'ui_scale.dart';

export '../logic/menu_entry.dart';

/// 開著幾個選單（[contextMenuOpen]）。
var _open = 0;

/// 有右鍵選單開著：切換會話的快捷鍵這時不攔（網頁端 useSessionKeys 看到 `.context-menu` 就不攔）。
bool get contextMenuOpen => _open > 0;

/// 打開選單。`x`、`y`、`flipY`、`area` 是 Overlay 裡的座標（[overlayRect] 換算）：`x`、`y` 是左上角想放的地方（從按鈕
/// 拉出來的是按鈕的右下角往下 4），`flipY` 是往上翻時底邊貼著的地方；`area` 是左右的範圍（從抽屜打開時是抽屜），
/// 沒給是整個畫面。`dropdown`：右邊放不下時貼著範圍的右緣（從按鈕拉出來的），不翻到 x 的左邊。`onClose`：收起時（選了
/// 一項、點外面、Esc）。`confirm`：一打開就是這一項的確認（標籤上的 X），取消、Esc 就整個收起，[items] 可以是空的。
/// `keepFocus`：點選單、點外面收起時，焦點留在原本的輸入框（網頁端的 keepFocus：鍵盤不收起，電腦上接著打字）。
void showContextMenu(
  BuildContext context, {
  required double x,
  required double y,
  double? flipY,
  bool dropdown = false,
  ({double left, double right})? area,
  List<MenuEntry> items = const [],
  MenuEntry? confirm,
  VoidCallback? onClose,
  bool keepFocus = false,
}) {
  final overlay = Overlay.of(context);
  final route = ModalRoute.of(context);
  final openedTheme = context.dependOnInheritedWidgetOfExactType<TapTheme>();
  late final OverlayEntry entry;
  var removed = false;
  void remove() {
    if (removed) return;
    removed = true;
    entry.remove();
    onClose?.call();
  }

  entry = OverlayEntry(
    builder: (overlayContext) {
      final menu = _ContextMenu(
        x: x,
        y: y,
        flipY: flipY,
        dropdown: dropdown,
        area: area,
        items: items,
        confirm: confirm,
        route: route,
        onDone: remove,
      );
      // 點在這裡算點在輸入框裡（輸入框不因為點了外面而失去焦點）。
      Widget result = keepFocus ? TextFieldTapRegion(child: menu) : menu;
      if (openedTheme != null && overlayContext.dependOnInheritedWidgetOfExactType<TapTheme>() == null) {
        result = openedTheme.copyWith(child: result);
      }
      return result;
    },
  );
  overlay.insert(entry);
}

/// 元件在 Overlay 裡的位置（[showContextMenu] 的座標）。
Rect overlayRect(BuildContext context, {BuildContext? overlayContext}) {
  final box = context.findRenderObject()! as RenderBox;
  final overlay = Overlay.of(overlayContext ?? context).context.findRenderObject()! as RenderBox;
  return MatrixUtils.transformRect(box.getTransformTo(overlay), Offset.zero & box.size);
}

/// 畫面上的一點（指標的位置）在 Overlay 裡的座標（右鍵打開的選單放在指標旁邊）。
Offset overlayPoint(BuildContext context, Offset global) {
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  return overlay.globalToLocal(global);
}

class _ContextMenu extends StatefulWidget {
  const _ContextMenu({
    required this.x,
    required this.y,
    required this.flipY,
    required this.dropdown,
    required this.area,
    required this.items,
    required this.onDone,
    this.route,
    this.confirm,
  });

  final double x;
  final double y;
  final double? flipY;
  final bool dropdown;
  final ({double left, double right})? area;
  final List<MenuEntry> items;
  final ModalRoute<dynamic>? route;

  /// 一打開就是這一項的確認（[showContextMenu] 的 `confirm`）。
  final MenuEntry? confirm;

  /// 收起的動畫做完：拿掉選單。
  final VoidCallback onDone;

  @override
  State<_ContextMenu> createState() => _ContextMenuState();
}

class _ContextMenuState extends State<_ContextMenu> with TickerProviderStateMixin {
  late final _enter = AnimationController(vsync: this, duration: TapMotion.fast)..forward();
  // 收起：TapMotion.fast 淡出、縮一點（menu-out，ease-in）。
  late final _leave = AnimationController(vsync: this, duration: TapMotion.fast);
  AppLifecycleListener? _life;

  /// 推進到哪一層、正在確認哪一項、正在執行哪一項、錯誤（網頁端 useMenuLevels）。
  final _levels = <MenuLevel>[];
  late MenuEntry? _confirming = widget.confirm;
  String? _running;
  String _error = '';

  /// 執行中換過畫面（推進、要確認）就留在選單裡，不收起。
  var _moves = 0;
  var _closing = false;

  /// 鍵盤：選單的焦點、打開前焦點在哪（收起後放回去）、上一次放焦點時是哪一層。
  final _focus = GlobalKey<MenuFocusState>();
  FocusNode? _previous;
  String? _focusedLevel;

  /// 打開時的視窗大小：變了就收起（網頁端的 resize）。
  Size? _size;
  VoidCallback? _unback;

  @override
  void initState() {
    super.initState();
    _open++;
    _previous = FocusManager.instance.primaryFocus;
    FocusManager.instance.addEarlyKeyEventHandler(_escape);
    _life = AppLifecycleListener(onInactive: _close);
    _unback = RouteBackGuard.register(widget.route, () {
      if (_closing) return;
      if (!_back()) _close();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final size = MediaQuery.sizeOf(context);
    final before = _size;
    _size = size;
    if (before == null || before == size || _closing) return;
    // 選單裡的輸入框正在打字（手機的鍵盤彈出也會改大小）：不收起。
    final focus = FocusManager.instance.primaryFocus;
    final typing = focus?.context?.findAncestorStateOfType<EditableTextState>() != null;
    if (typing && (_focus.currentState?.hasFocus ?? false)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _close());
  }

  /// 電腦上把焦點放進選單（網頁端：定位好、看得到之後聚焦第一項；換成確認、換一層、執行完留在選單裡時再聚焦一次）。觸控不搬
  /// 焦點（不自己叫出或收起螢幕鍵盤）。
  void _claimFocus(String level) {
    if (UiScale.touchOf(context) || _closing) return;
    final moved = level != _focusedLevel;
    if (!moved && (_running != null || (_focus.currentState?.hasFocus ?? false))) return;
    _focusedLevel = level;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_closing) _focus.currentState?.focusFirst();
    });
  }

  /// 收起時焦點回到打開前的地方（電腦上選單拿走了焦點；焦點已經移到別處的不搶回來）。
  void _restoreFocus() {
    final previous = _previous;
    _previous = null;
    final menu = _focus.currentState;
    if (previous == null || previous.context == null || menu == null || !menu.mounted) return;
    final focus = FocusManager.instance.primaryFocus;
    if (focus == null || menu.hasFocus || focus == FocusManager.instance.rootScope) previous.requestFocus();
  }

  @override
  void dispose() {
    _open--;
    _unback?.call();
    _unback = null;
    FocusManager.instance.removeEarlyKeyEventHandler(_escape);
    _life?.dispose();
    _enter.dispose();
    _leave.dispose();
    super.dispose();
  }

  void _close() {
    if (_closing) return;
    _closing = true;
    _unback?.call();
    _unback = null;
    if (!mounted) return widget.onDone();
    _restoreFocus();
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) return widget.onDone();
    setState(() {});
    unawaited(_leave.forward().whenComplete(widget.onDone));
  }

  /// Esc：在下一層或確認時回上一層，在最上層收起。
  KeyEventResult _escape(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) return KeyEventResult.ignored;
    if (_closing) return KeyEventResult.ignored;
    if (!_back()) _close();
    return KeyEventResult.handled;
  }

  /// 返回：確認時回到清單，在下一層時回上一層。傳回還有沒有上一層（一打開就是確認的沒有清單可以回去）。
  bool _back() {
    if (_confirming != null && identical(_confirming, widget.confirm)) return false;
    if (_confirming != null) {
      setState(() {
        _confirming = null;
        _error = '';
      });
      return true;
    }
    if (_levels.isNotEmpty) {
      setState(() {
        _moves++;
        _levels.removeLast();
        _error = '';
      });
      return true;
    }
    return false;
  }

  Future<void> _run(MenuEntry entry) async {
    if (entry.disabled || _running != null || _closing) return;
    final submenu = entry.submenu;
    if (submenu != null) {
      setState(() {
        _moves++;
        _levels.add(submenu);
        _confirming = null;
        _error = '';
      });
      return;
    }
    if (entry.danger != null && _confirming != entry) {
      setState(() {
        _moves++;
        _confirming = entry;
        _error = '';
      });
      return;
    }
    final before = _moves;
    setState(() {
      _running = entry.id;
      _error = '';
    });
    try {
      final result = entry.run?.call();
      if (result is Future) await result;
      if (!mounted) return;
      if (_moves == before) {
        _close();
      } else {
        setState(() => _running = null);
      }
    } catch (error) {
      if (!mounted) return;
      final message = '$error';
      setState(() {
        _error = message.isNotEmpty ? message : '操作失败';
        _running = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final touch = UiScale.touchOf(context);
    // 網頁端的固定 CSS 像素：電腦上乘 desktopPx（放大 14/13 之後剛好）。
    final px = touch ? 1.0 : desktopPx;
    final size = MediaQuery.sizeOf(context);
    final curve = CurvedAnimation(parent: _enter, curve: tapEase);
    final level = _levels.lastOrNull;
    final confirming = _confirming;
    // 換層的過場照它決定：確認也算一層。
    final key = confirming != null
        ? 'confirm:${confirming.id}'
        : level != null
        ? 'level:${_levels.length}:${level.title}'
        : 'root';
    final depth = confirming != null ? _levels.length + 1 : _levels.length;
    _claimFocus(key);
    final maxWidth = math.min((touch ? 256 : 284) * px, size.width - 16 * px);
    final Widget body;
    if (confirming != null) {
      // `.context-menu.is-confirm`：寬度與內距收斂至精緻比例。
      body = SizedBox(
        width: math.min((touch ? 256 : 280) * px, size.width - 16 * px) - 2 * px,
        child: Padding(
          padding: EdgeInsets.fromLTRB(12 * px, 10 * px, 10 * px, 9 * px),
          child: _Confirm(
            entry: confirming,
            busy: _running != null,
            error: _error,
            onCancel: () {
              if (!_back()) _close();
            },
            onRun: () => _run(confirming),
          ),
        ),
      );
    } else {
      final risky = level?.risky ?? false;
      final rows = riskyLast(level?.items ?? widget.items);
      body = ConstrainedBox(
        constraints: BoxConstraints(minWidth: (touch ? 172 : 192) * px - 2 * px),
        child: IntrinsicWidth(
          child: Padding(
            padding: EdgeInsets.all(3.5 * px),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (level != null)
                  LevelHead(
                    back: _levels.length > 1 ? _levels[_levels.length - 2].title : '返回',
                    title: level.title,
                    onBack: _back,
                  ),
                if (level?.lead case final lead?)
                  Padding(
                    padding: EdgeInsets.fromLTRB(9 * px, 2 * px, 9 * px, 5 * px),
                    child: Text(lead, style: TapText.sans(10.8, height: 16.0, color: c.mutedFg)),
                  ),
                for (final entry in rows)
                  _Row(
                    entry: entry,
                    touch: touch,
                    busy: _running != null,
                    running: _running == entry.id,
                    red: risky && entry.danger != null,
                    onTap: () => _run(entry),
                  ),
                if (_error.isNotEmpty) ContextMenuError(_error),
              ],
            ),
          ),
        ),
      );
    }
    // 選單的名稱（「服务器「构建机」的操作」）不掛在外層：有名稱的容器在 iOS 上會被當成一個元素，裡面的項目就點不到、
    // 念不到（ui/drawer.dart 也是這樣）。
    final menu = Semantics(
      container: true,
      explicitChildNodes: true,
      child: MenuFocus(
        key: _focus,
        arrows: true,
        onTab: _close,
        // 確認那一層是受保護的畫面（網頁端 `.context-menu` 在確認時寫 data-protected）：選單本身與裡面的按鈕都照核心的樣子。
        child: ThemeProtected(
          enabled: confirming != null,
          // 主題的掛勾樣式（`[data-part="menu"]`）。
          child: ThemePart(
            part: 'menu',
            effects: false,
            builder: (context, part) => Container(
              // 框線的 1 由 Container 自己讓出來（裡面的內容不壓到線），寬度含框線。底照 --panel-bg（主題包可以是漸層、圖檔或
              // 半透明，見 ui/theme_surface.dart）。
              constraints: BoxConstraints(maxWidth: maxWidth),
              decoration: PartSurface(
                part,
                paint: ThemePaints.of(context).panel,
                color: c.panelBg,
                border: Border.all(color: c.border, width: px),
                radius: BorderRadius.circular(TapSizes.radiusMd * 1.05 * px),
                shadows: theme.shadows.shadowOverlay,
                inset: theme.shadows.overlayInset,
                current: c.fg,
                scale: px,
              ).decoration(context),
              child: LevelMotion(level: key, depth: depth, child: body),
            ),
          ),
        ),
      ),
    );
    final leave = CurvedAnimation(parent: _leave, curve: Curves.easeIn);
    return IgnorePointer(
      ignoring: _closing,
      child: Stack(
        children: [
          Positioned.fill(
            child: BrowserContextMenuGuard(
              child: ExcludeSemantics(
                child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: _close, onSecondaryTap: _close),
              ),
            ),
          ),
          CustomSingleChildLayout(
            delegate: ContextMenuPlace(
              x: widget.x,
              y: widget.y,
              flipY: widget.flipY,
              dropdown: widget.dropdown,
              area: widget.area,
              margin: 8 * px,
              viewInsetsBottom: MediaQuery.viewInsetsOf(context).bottom,
            ),
            // menu-in：從透明、小一點、往上 4 長出來；收起時淡出、縮到 0.98。主題寫了 --panel-backdrop 時後面是毛玻璃，淡入改在
            // 毛玻璃裡面（見 PanelBackdrop）。
            child: AnimatedBuilder(
              animation: Listenable.merge([curve, leave]),
              builder: (context, child) => Opacity(
                opacity: panelGlass(context) ? 1 : curve.value * (1 - leave.value),
                child: Transform.translate(
                  offset: Offset(0, -4 * (1 - curve.value)),
                  child: Transform.scale(
                    scale: (0.97 + 0.03 * curve.value) * (1 - 0.02 * leave.value),
                    child: PanelBackdrop(
                      borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
                      opacity: curve.value * (1 - leave.value),
                      child: child!,
                    ),
                  ),
                ),
              ),
              child: menu,
            ),
          ),
        ],
      ),
    );
  }
}

/// 照 placeMenu 擺：量好選單的大小再算貼著哪一邊（從按鈕拉出、照右鍵選單畫的選單也用它）。
class ContextMenuPlace extends SingleChildLayoutDelegate {
  ContextMenuPlace({
    required this.x,
    required this.y,
    this.flipY,
    this.dropdown = false,
    this.area,
    this.margin = 8,
    this.viewInsetsBottom = 0,
  });

  final double x;
  final double y;
  final double? flipY;
  final bool dropdown;
  final ({double left, double right})? area;

  /// 離畫面邊緣至少多少（網頁端的 8 個 CSS 像素；電腦上乘 desktopPx）。
  final double margin;

  /// 軟鍵盤佔用的底部高度（`MediaQuery.viewInsetsOf(context).bottom`）：定位與高度上限均避讓軟鍵盤。
  final double viewInsetsBottom;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => BoxConstraints(
    maxWidth: math.max(0.0, constraints.maxWidth - 2 * margin),
    maxHeight: math.max(0.0, constraints.maxHeight - viewInsetsBottom - 2 * margin),
  );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final visibleBottom = math.max(margin * 2, size.height - viewInsetsBottom);
    final place = placeMenu(
      x: x,
      y: y,
      width: childSize.width,
      height: childSize.height,
      flipY: flipY,
      dropdown: dropdown,
      area: area ?? (left: 0, right: size.width),
      view: (width: size.width, height: size.height),
      visible: (top: 0.0, bottom: visibleBottom),
      margin: margin,
    );
    final left = place.left ?? size.width - place.right! - childSize.width;
    final top = place.top ?? size.height - place.bottom! - childSize.height;
    return Offset(left, top);
  }

  @override
  bool shouldRelayout(ContextMenuPlace old) =>
      old.x != x ||
      old.y != y ||
      old.flipY != flipY ||
      old.dropdown != dropdown ||
      old.area != area ||
      old.margin != margin ||
      old.viewInsetsBottom != viewInsetsBottom;
}

/// 一項（`.context-menu [role='menuitem']`）：按下的那一下有底色（--fg 的 9%），滑鼠滑過時 --muted。執行中的那一項圖示
/// 換成轉圈；[red]：收起來的危險操作那一層裡的項目，紅字。
class _Row extends StatefulWidget {
  const _Row({
    required this.entry,
    required this.touch,
    required this.onTap,
    this.busy = false,
    this.running = false,
    this.red = false,
  });

  final MenuEntry entry;
  final bool touch;
  final VoidCallback onTap;
  final bool busy;
  final bool running;
  final bool red;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = widget.touch;
    final px = touch ? 1.0 : desktopPx;
    final entry = widget.entry;
    final enabled = !widget.busy && !entry.disabled;
    final color = widget.red ? c.destructive : c.fg;
    final iconColor = widget.red ? c.destructive : c.mutedFg;
    final icon = entry.icon;
    final row = MenuItemFocus(
      enabled: enabled,
      onTap: widget.onTap,
      builder: (focused) => Semantics(
        button: true,
        enabled: enabled,
        label: entry.label,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.forbidden,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: enabled ? widget.onTap : null,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 42 : 30 * 13 / 14),
              padding: EdgeInsets.symmetric(horizontal: 9 * px),
              decoration: BoxDecoration(
                color: _down
                    ? c.fg.withValues(alpha: 0.09)
                    : (enabled && (focused || (!touch && _over)) ? c.muted : null),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.82 * px),
              ),
              child: Row(
                spacing: 8 * px,
                children: [
                  SizedBox(
                    width: 14 * px,
                    height: 14 * px,
                    child: widget.running
                        ? Spinner(size: 14 * px, color: iconColor)
                        : icon == null
                        ? null
                        : TapIconView(icon, size: 14 * px, color: iconColor),
                  ),
                  Expanded(
                    child: entry.note == null
                        ? Text(
                            entry.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            // 右鍵選單的一項是 button：不繼承主題的字距。
                            style: TapText.sans(11.8, height: 17.2, color: color, letterSpacing: noSpacing),
                          )
                        : Padding(
                            padding: EdgeInsets.symmetric(vertical: 4 * px),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              spacing: 1.5 * px,
                              children: [
                                Text(
                                  entry.label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(11.8, height: 17.2, color: color, letterSpacing: noSpacing),
                                ),
                                Text(
                                  entry.note!,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(10.6, height: 14.5, color: c.mutedFg, letterSpacing: noSpacing),
                                ),
                              ],
                            ),
                          ),
                  ),
                  // 名稱右邊的淡色小字（`small`：左邊多隔 12，等寬字，不縮）。
                  if (entry.hint case final hint?)
                    Padding(
                      padding: EdgeInsets.only(left: 12 * px),
                      child: Text(hint, maxLines: 1, style: TapText.mono(10.4, color: c.mutedFg)),
                    ),
                  // 有下一層：右邊一個淡一點的箭頭（`.context-chevron`）。
                  if (entry.submenu != null)
                    Opacity(
                      opacity: 0.7,
                      child: TapIconView(TapIcon.chevronRight, size: 13.5 * px, color: c.mutedFg),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (!entry.separated) return row;
    // 上面隔 7，線在這一項上面 4（左右各縮 7）。
    return Padding(
      padding: EdgeInsets.only(top: 7 * px),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          row,
          Positioned(
            left: 7 * px,
            right: 7 * px,
            top: -4 * px,
            child: Container(height: px, color: c.border.withValues(alpha: 0.78)),
          ),
        ],
      ),
    );
  }
}

/// 確認（`.menu-confirm-view`）：一句說明（13、--fg-2、行高 1.65），右下「取消」與確認鍵（紅色，0.6 秒後才按得下；
/// 執行中轉圈、按不下）。
class _Confirm extends StatelessWidget {
  const _Confirm({
    required this.entry,
    required this.busy,
    required this.error,
    required this.onCancel,
    required this.onRun,
  });

  final MenuEntry entry;
  final bool busy;
  final String error;
  final VoidCallback onCancel;
  final VoidCallback onRun;

  @override
  Widget build(BuildContext context) {
    final danger = entry.danger!;
    return ContextConfirm(
      text: danger.confirm,
      action: danger.action,
      armKey: entry,
      busy: busy,
      error: error,
      onCancel: onCancel,
      onRun: onRun,
    );
  }
}

/// 右鍵選單換成確認時的內容（`.context-menu.is-confirm` 裡的 `.menu-confirm-view`）：一句說明（13、--fg-2、行高 1.65），
/// 隔 10，右下「取消」與確認鍵（[danger] 是紅色、0.6 秒後才按得下，不然是主要按鈕；執行中轉圈、按不下），最下面是沒做成的
/// 原因。外框（寬 min(300, 100vw − 16)、留白 12 12 10 14）由選單畫。從按鈕拉出、照右鍵選單畫的選單（drop_menu.dart）也用它。
class ContextConfirm extends StatelessWidget {
  const ContextConfirm({
    super.key,
    required this.text,
    required this.action,
    required this.armKey,
    required this.busy,
    required this.error,
    required this.onCancel,
    required this.onRun,
    this.danger = true,
  });

  final String text;
  final String action;

  /// 換了一項確認時重新計時（危險的確認鍵 0.6 秒後才按得下）。
  final Object armKey;
  final bool danger;
  final bool busy;
  final String error;
  final VoidCallback onCancel;
  final VoidCallback onRun;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final height = touch ? 34.0 : 28 * desktopPx;
    Widget ring(VoidCallback onTap, Widget button) => MenuItemFocus(
      role: MenuRole.action,
      onTap: onTap,
      builder: (focused) => FocusRing(on: focused, radius: TapSizes.radiusSm * 7 / 8, unit: px, child: button),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          liveRegion: true,
          child: Text(
            text,
            style: TapText.sans(12.0714, height: 12.0714 * 1.65, color: c.fg2),
          ),
        ),
        SizedBox(height: 10 * px),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          spacing: 8 * px,
          children: [
            // 自己一個節點：確認框外層不掛名稱，兩顆按鈕各自點得到。打開確認時焦點放在「取消」（網頁端的第一顆
            // `.context-actions button`），Tab 移到確認鍵。
            Semantics(
              container: true,
              child: ring(onCancel, TapButton(label: '取消', small: true, onPressed: onCancel)),
            ),
            Semantics(
              container: true,
              child: busy
                  ? _Busy(label: action, height: height, danger: danger)
                  : danger
                  ? DangerButton(label: action, armKey: armKey, height: height, onPressed: onRun)
                  : ring(onRun, TapButton(label: action, small: true, primary: true, onPressed: onRun)),
            ),
          ],
        ),
        if (error.isNotEmpty) ContextMenuError(error),
      ],
    );
  }
}

/// 執行中的確認鍵：紅底（不危險的是品牌色的主要按鈕）轉圈、按不下（`.button.is-danger:disabled` 加 LoaderCircle）。
class _Busy extends StatelessWidget {
  const _Busy({required this.label, required this.height, this.danger = true});

  final String label;
  final double height;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    const white = Color(0xffffffff);
    return Semantics(
      button: true,
      enabled: false,
      label: label,
      excludeSemantics: true,
      child: Container(
        height: height,
        padding: EdgeInsets.symmetric(horizontal: 10 * k),
        decoration: BoxDecoration(
          color: !danger ? c.brand : c.destructiveFill,
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
        ).shadowed(theme.shadows.buttonShadow, theme.shadows.buttonInset, scale: k),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 7 * k,
          children: [
            Spinner(size: 14 * k, color: white),
            Text(
              TapType.buttonCase.apply(label),
              style: TapText.sans(
                11.6071,
                height: 17.4107,
                weight: TapType.button,
                letterSpacing: noSpacing,
                color: white,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 沒做成的原因（`.context-error`）：上 6、左右 8、下 4，紅字。
class ContextMenuError extends StatelessWidget {
  const ContextMenuError(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Padding(
      padding: EdgeInsets.fromLTRB(8 * px, 6 * px, 8 * px, 4 * px),
      child: Semantics(
        liveRegion: true,
        child: Text(text, style: TapText.sans(11.1429, height: 16.7143, color: c.destructive)),
      ),
    );
  }
}

/// 僅在其覆蓋區域且 [enabled] 為真時屏蔽網頁版瀏覽器原生右鍵選單（`contextmenu`）。
///
/// 透過 [WidgetsBinding.hitTestInView] 確認游標確實落在本元件且未被上層元件遮擋，不在範圍外或彈層上誤攔瀏覽器選單；
/// [allowEditable] 為真時放行內嵌文字輸入框（[RenderEditable]），保留瀏覽器剪下／複製／貼上選單。
class BrowserContextMenuGuard extends StatefulWidget {
  const BrowserContextMenuGuard({super.key, this.enabled = true, this.allowEditable = false, required this.child});

  final bool enabled;

  /// 為真時若右鍵落在內嵌文字輸入框（如側欄行內重命名欄位）上，不攔截瀏覽器系統選單。
  final bool allowEditable;
  final Widget child;

  static final _activeGuards = <bool Function(double clientX, double clientY)>{};

  /// 測試用：模擬瀏覽器於 [position]（邏輯座標）觸發 `contextmenu` 時，目前畫面是否會屏蔽瀏覽器原生選單。
  static bool debugWouldSuppressAt(Offset position) {
    for (final guard in _activeGuards.toList()) {
      if (guard(position.dx, position.dy)) return true;
    }
    return false;
  }

  @override
  State<BrowserContextMenuGuard> createState() => _BrowserContextMenuGuardState();
}

class _BrowserContextMenuGuardState extends State<BrowserContextMenuGuard> {
  VoidCallback? _stop;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(BrowserContextMenuGuard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled) _sync();
  }

  @override
  void dispose() {
    _unregister();
    super.dispose();
  }

  void _sync() {
    if (widget.enabled) {
      if (_stop == null) {
        BrowserContextMenuGuard._activeGuards.add(_hitTest);
        _stop = suppressBrowserContextMenu(_hitTest);
      }
    } else {
      _unregister();
    }
  }

  void _unregister() {
    BrowserContextMenuGuard._activeGuards.remove(_hitTest);
    _stop?.call();
    _stop = null;
  }

  bool _hitTest(double clientX, double clientY) {
    if (!mounted) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return false;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return false;
    final view = View.maybeOf(context);
    if (view == null) return false;
    final position = Offset(clientX, clientY);
    if (!(Offset.zero & box.size).contains(box.globalToLocal(position))) return false;
    final hit = HitTestResult();
    WidgetsBinding.instance.hitTestInView(hit, position, view.viewId);
    if (widget.allowEditable &&
        hit.path.any((entry) => entry.target is RenderEditable && !(entry.target as RenderEditable).readOnly)) {
      return false;
    }
    return hit.path.any((entry) => identical(entry.target, box));
  }

  @override
  Widget build(BuildContext context) => MetaData(behavior: HitTestBehavior.translucent, child: widget.child);
}
