// 選單的鍵盤。對應 web/src/ContextMenu.tsx 的焦點與方向鍵（focus、move、onKeyDown）、DropMenu 換層時的焦點，與
// useSessionKeys.ts 的 OWNED（焦點在選單裡時切換會話的快捷鍵不攔）：
// - 選單外面包 [MenuFocus]；裡面可以點的一項用 [MenuItemFocus] 包一層（可以聚焦，Enter、空白鍵也算點），確認的按鈕是
//   `MenuRole.action`，下一層的返回鍵是 `MenuRole.other`。
// - 右鍵選單（[MenuFocus.arrows]）：上下鍵在項目間移動，到底繞回另一端（網頁端的 move，只算 `[role="menuitem"]`，不含
//   確認的按鈕）；Tab 收起（[MenuFocus.onTab]，焦點在輸入框裡時照常移到下一個）。自己畫的一層（[MenuFocus.form]，網頁端
//   MenuLevel 的 render：推送、未完成、表單）Tab 不收起，照網頁端在這一層的項目、按鈕與輸入框之間往下移（Shift+Tab 往上），
//   移出最後一個、第一個時收起（網頁端焦點移出頁面、視窗失焦時收起）。從按鈕拉出的選單照網頁端不接方向鍵。
// - 電腦上打開右鍵選單、換一層、換成確認時，焦點放到第一個輸入框、項目或確認的按鈕（[MenuFocusState.focusFirst]，網頁端
//   照 DOM 的順序，這裡照畫面上由上而下）；觸控不搬焦點（不自己叫出或收起螢幕鍵盤）。
// - 用鍵盤操作過才畫出焦點（網頁端的 :focus-visible：滑鼠打開、點了換層時，焦點雖然在第一項，看不出來）。
// - 焦點在選單裡時，切換會話的快捷鍵不攔（[MenuFocus.holds]）。
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'key_focus.dart';

class MenuFocus extends StatefulWidget {
  const MenuFocus({super.key, required this.child, this.arrows = false, this.onTab, this.form = false});

  final Widget child;

  /// 上下鍵在項目間移動（右鍵選單）。
  final bool arrows;

  /// 焦點在一項上時按 Tab：收起選單（右鍵選單）；沒給時照常移到下一個。
  final VoidCallback? onTab;

  /// 現在這一層是自己畫的（網頁端 MenuLevel 的 render）：Tab、Shift+Tab 在項目、按鈕與輸入框之間移動，移出兩端才收起
  /// （[onTab]）。
  final bool form;

  /// 焦點在某個選單裡（切換會話的快捷鍵讓開，網頁端 useSessionKeys 的 OWNED 含 `[role="menu"]`、`.context-menu`）。
  static bool holds(BuildContext? focused) =>
      focused != null && focused.findAncestorStateOfType<MenuFocusState>() != null;

  static MenuFocusState? maybeOf(BuildContext context) => context.findAncestorStateOfType<MenuFocusState>();

  @override
  State<MenuFocus> createState() => MenuFocusState();
}

class MenuFocusState extends State<MenuFocus> {
  final _box = FocusNode(debugLabel: '选单');

  /// 最近一次是用鍵盤操作選單：用鍵盤移到的那一項才畫出焦點。按下滑鼠、手指時清掉。
  final _keyboard = ValueNotifier(false);

  ValueListenable<bool> get keyboard => _keyboard;

  /// 焦點在選單裡。
  bool get hasFocus => _box.hasFocus;

  @override
  void dispose() {
    _box.dispose();
    _keyboard.dispose();
    super.dispose();
  }

  /// 選單裡可以放焦點的（[items] 只算項目；不然是項目、確認的按鈕與輸入框，[buttons] 再加上一般的按鈕：自己畫的一層按 Tab
  /// 時，網頁端照 DOM 走過每一個能聚焦的）：照畫面上的位置由上而下。
  List<FocusNode> _targets({bool items = false, bool buttons = false}) {
    bool wanted(FocusNode node) => switch (node) {
      MenuItemNode(:final role) => role == MenuRole.item || (!items && role == MenuRole.action),
      TapFocusNode() => buttons,
      _ => !items && _editable(node),
    };
    final nodes = [
      for (final node in _box.traversalDescendants)
        if (node.canRequestFocus && node.context != null && wanted(node)) node,
    ];
    nodes.sort((a, b) {
      final top = a.rect.top.compareTo(b.rect.top);
      return top != 0 ? top : a.rect.left.compareTo(b.rect.left);
    });
    return nodes;
  }

  static bool _editable(FocusNode node) => node.context?.findAncestorStateOfType<EditableTextState>() != null;

  /// 把焦點放到第一個輸入框、項目或確認的按鈕；都沒有就放在選單本身（Esc 照樣能用）。
  void focusFirst() {
    if (!mounted) return;
    final targets = _targets();
    (targets.firstOrNull ?? _box).requestFocus();
  }

  /// 上下鍵：移到上一項、下一項（到底繞回另一端）。
  void move(int step) {
    final list = _targets(items: true);
    if (list.isEmpty) return;
    final index = list.indexOf(FocusManager.instance.primaryFocus ?? _box);
    final next = index < 0 ? (step > 0 ? 0 : list.length - 1) : (index + step + list.length) % list.length;
    list[next].requestFocus();
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    _keyboard.value = true;
    final key = event.logicalKey;
    if (widget.arrows && (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp)) {
      move(key == LogicalKeyboardKey.arrowDown ? 1 : -1);
      return KeyEventResult.handled;
    }
    final onTab = widget.onTab;
    if (key == LogicalKeyboardKey.tab && event is KeyDownEvent && onTab != null) {
      final focus = FocusManager.instance.primaryFocus;
      if (widget.form) {
        // 自己畫的一層：照畫面上的順序移到下一個（Shift 往上）；焦點在選單本身時 Tab 是第一個。移出兩端時收起。
        final back = HardwareKeyboard.instance.isShiftPressed;
        final targets = _targets(buttons: true);
        final index = focus == null ? -1 : targets.indexOf(focus);
        final next = index < 0 ? (back ? -1 : 0) : index + (back ? -1 : 1);
        if (next < 0 || next >= targets.length) {
          onTab();
        } else {
          targets[next].requestFocus();
        }
        return KeyEventResult.handled;
      }
      // 選單裡的輸入框（「其他端口…」這類）：照常移到下一個欄位。
      if (focus != null && _editable(focus)) return KeyEventResult.ignored;
      onTab();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (_) => _keyboard.value = false,
    child: Focus(focusNode: _box, onKeyEvent: _key, includeSemantics: false, child: widget.child),
  );
}

/// 選單裡可以聚焦的東西是哪一種：項目（`[role="menuitem"]`：上下鍵在它們之間移動，打開時放焦點）、確認的按鈕
/// （`.context-actions button`：打開時放焦點，不在上下鍵裡）、其他按鈕（下一層的返回鍵：只有 Tab 移得到）。
enum MenuRole { item, action, other }

/// 選單裡一項的焦點（[MenuFocusState.move]、[MenuFocusState.focusFirst] 照它的 [role] 找）。
class MenuItemNode extends FocusNode {
  MenuItemNode(this.role) : super(debugLabel: '选单 ${role.name}');

  final MenuRole role;
}

/// 選單裡可以點的一項：可以聚焦，Enter、空白鍵也算點。[builder] 拿到的 `focused` 是用鍵盤移到這一項（畫淡灰底或外框；
/// 不在選單裡時照系統的焦點顯示方式）。
class MenuItemFocus extends StatefulWidget {
  const MenuItemFocus({
    super.key,
    required this.onTap,
    required this.builder,
    this.enabled = true,
    this.role = MenuRole.item,
  });

  final VoidCallback? onTap;
  final Widget Function(bool focused) builder;
  final bool enabled;
  final MenuRole role;

  @override
  State<MenuItemFocus> createState() => _MenuItemFocusState();
}

class _MenuItemFocusState extends State<MenuItemFocus> {
  late final _node = MenuItemNode(widget.role);
  var _focused = false;

  @override
  void initState() {
    super.initState();
    KeyModality.instance.ensure();
  }

  @override
  void dispose() {
    _node.dispose();
    super.dispose();
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter || key == LogicalKeyboardKey.space) {
      if (widget.enabled) widget.onTap?.call();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final menu = MenuFocus.maybeOf(context);
    // 裡面的按鈕（確認鍵是 TapButton）不另外拿焦點（FocusOwned）；不在選單裡時照一般按鈕的 `:focus-visible`（ui/key_focus.dart）。
    final child = ValueListenableBuilder<bool>(
      valueListenable: menu?.keyboard ?? KeyModality.instance.keyboard,
      builder: (context, keyboard, _) => FocusOwned(child: widget.builder(_focused && keyboard)),
    );
    return Focus(
      focusNode: _node,
      canRequestFocus: widget.enabled && widget.onTap != null,
      includeSemantics: false,
      onFocusChange: (focused) => setState(() => _focused = focused),
      onKeyEvent: _key,
      child: child,
    );
  }
}

/// 鍵盤焦點的外框（網頁端全域的 `:focus-visible`：官方 2 寬、品牌色 55%，離邊 2；粗細與距離照主題）：畫在 [child] 外面，
/// 不佔位置。[radius] 是 [child] 的圓角，[unit] 是一個 CSS 像素在這裡多大（電腦上是 desktopPx）。
class FocusRing extends StatelessWidget {
  const FocusRing({super.key, required this.child, required this.on, this.radius = 0, this.unit = 1, this.offset});

  final Widget child;
  final bool on;
  final double radius;
  final double unit;

  /// `outline-offset`（CSS 像素，負的畫在裡面）；沒給時照主題。
  final double? offset;

  @override
  Widget build(BuildContext context) {
    if (!on) return child;
    return CustomPaint(
      foregroundPainter: FocusRingPainter(
        TapTheme.colorsOf(context).focusRing,
        radius: radius,
        unit: unit,
        offset: offset,
      ),
      child: child,
    );
  }
}

/// 鍵盤焦點的外框（`:focus-visible` 的 outline）：粗細與離元件的距離照主題（`--focus-ring-width`、`--focus-ring-offset`，
/// 官方 2、2，中線在離邊 3 的地方），圓角是元件的 [radius] 加上中線離邊的距離。
class FocusRingPainter extends CustomPainter {
  /// [offset] 是 `outline-offset`（CSS 像素，負的畫在裡面）；沒給時照主題。
  FocusRingPainter(this.color, {required this.radius, required this.unit, double? offset})
    : width = TapSizes.focusRingWidth,
      offset = offset ?? TapSizes.focusRingOffset;

  final Color color;
  final double radius;
  final double unit;
  final double width;
  final double offset;

  @override
  void paint(Canvas canvas, Size size) {
    final middle = (offset + width / 2) * unit;
    final rect = (Offset.zero & size).inflate(middle);
    // 畫在裡面（負的 offset）時圓角跟著縮，最小是直角。
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(radius + middle < 0 ? 0 : radius + middle)),
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = width * unit,
    );
  }

  @override
  bool shouldRepaint(FocusRingPainter old) =>
      old.color != color || old.radius != radius || old.unit != unit || old.width != width || old.offset != offset;
}
