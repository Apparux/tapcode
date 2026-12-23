// 一般按鈕的鍵盤焦點：對應網頁端 <button> 的預設行為與 `:focus-visible` 規則：
// - 可以用 Tab、Shift+Tab 移到。順序照畫面上的順序（Flutter 預設的 ReadingOrderTraversalPolicy）；會話欄、會話區、右側欄、
//   設定的分類與內容這幾塊各包一個 FocusTraversalGroup，照網頁端 DOM 的先後一塊一塊走（見 desktop_shell.dart、
//   session_screen.dart、settings.dart）。
// - Enter 按下時就算點一下（按住會重複），空白鍵按著是按下的樣子、放開時才算點一下（Chromium 的 <button>）。帶 ⌘、Ctrl、
//   Alt 的不接，留給快捷鍵。方向鍵不接：外層的選單、分頁列照舊收得到；沒人接時 App 那一層捲動焦點所在的捲動區
//   （[arrowScrollShortcuts]，網頁端方向鍵捲動頁面，不在按鈕之間移動）。
// - 焦點外框只在用鍵盤操作時畫（`:focus-visible`，[KeyModality]）：按下不帶 ⌘、Ctrl、Alt 的鍵之後算鍵盤操作，按下滑鼠、
//   手指就不算。滑鼠、手指點按鈕不把焦點移到按鈕上（搭配 TextFieldTapRegion，點擊輸入卡按鈕時輸入框不失焦）。
// - 焦點在按鈕上時按到畫面上別的地方，按鈕失焦（網頁端點空白處焦點回到 body），之後按 Enter 不會再按到它。
// - 外框照網頁端量到的：官方 2 寬、品牌色 55%（--focus-ring）、離元件 2（--focus-ring-offset），圓角跟著元件；設定的列、
//   標籤是 -2（畫在裡面），交付卡是 --ring、離 1。粗細、距離照主題（[FocusRingPainter]）。
// - 選單裡的項目照舊用 ui/menu_focus.dart 的 MenuItemFocus；包在 MenuItemFocus 裡的按鈕（確認鍵）不另外拿焦點。
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'menu_focus.dart' show FocusRingPainter;
import 'ui_scale.dart';

/// 最近一次是不是用鍵盤操作（網頁端 `:focus-visible` 的判斷）：按下不帶 ⌘、Ctrl、Alt 的鍵之後是，按下滑鼠、手指之後不是。
/// 全域只有一份，第一次用到時接上 [HardwareKeyboard] 與指標的全域路由。
class KeyModality {
  KeyModality._();

  static final instance = KeyModality._();

  final _keyboard = ValueNotifier(false);

  /// 接上的那一個焦點系統（測試在每一項結束時換一個新的，換了就重新接上）。
  FocusManager? _manager;
  var _routed = false;

  /// 最近一次是鍵盤操作。
  ValueListenable<bool> get keyboard {
    ensure();
    return _keyboard;
  }

  void ensure() {
    // 接在焦點系統最前面，只看、不攔。不用 HardwareKeyboard.addHandler：測試在每一項結束時 clearState 會清掉那些處理器、
    // 換一個新的焦點系統，同一個 App 裡接著跑的整合測試就收不到按鍵；這裡照焦點系統是不是同一個決定要不要重新接上。
    final manager = FocusManager.instance;
    if (!identical(manager, _manager)) {
      _manager = manager;
      manager.addEarlyKeyEventHandler(_onKey);
    }
    if (!_routed) {
      _routed = true;
      GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
    }
  }

  /// 測試之間重來（元件測試共用同一個 binding，上一個測試按過鍵，下一個測試的截圖不該畫出外框）。
  @visibleForTesting
  void reset() {
    _keyboard.value = false;
    ensure();
  }

  static final _modifiers = {
    LogicalKeyboardKey.shift,
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.control,
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.alt,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.meta,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
    LogicalKeyboardKey.capsLock,
    LogicalKeyboardKey.fn,
  };

  KeyEventResult _onKey(KeyEvent event) {
    if (event is! KeyDownEvent || _modifiers.contains(event.logicalKey)) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    // 帶 ⌘、Ctrl、Alt 的是快捷鍵，不算（Chromium 與 focus-visible 的參考實作都這樣）。
    if (keys.isMetaPressed || keys.isControlPressed || keys.isAltPressed) return KeyEventResult.ignored;
    _keyboard.value = true;
    return KeyEventResult.ignored;
  }

  void _onPointer(PointerEvent event) {
    if (event is! PointerDownEvent) return;
    _keyboard.value = false;
    // 焦點在按鈕上、按在別的地方：按鈕失焦（網頁端點了不能聚焦的地方，焦點回到 body）。按在別的輸入框、按鈕上時，它們自己
    // 照舊處理；按在同一顆上時留著。
    final focus = FocusManager.instance.primaryFocus;
    if (focus is TapFocusNode && !focus._under(event.position)) focus.unfocus();
  }
}

/// [FocusTap] 的焦點（[KeyModality] 照它認出焦點在一般的按鈕上；小框跟著按鈕時空白鍵算按下按鈕，見 ui/anchor_follow.dart）。
class TapFocusNode extends FocusNode {
  TapFocusNode({super.debugLabel});

  bool _under(Offset position) {
    final box = context?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return false;
    return (Offset.zero & box.size).contains(box.globalToLocal(position));
  }
}

/// 外框的樣子：離元件多遠（CSS 像素，負的畫在裡面）、什麼顏色。沒給的照主題（--focus-ring-offset、--focus-ring）。
class RingStyle {
  const RingStyle({this.offset, this.color});

  /// `outline-offset`：設定的列、會話的標籤是 -2（`.settings-card button.setting-row:focus-visible`、`.tab-main`）。
  final double? offset;
  final Color? color;

  /// 設定的列、分類、標籤這類撐滿的：畫在裡面（outline-offset: -2px）。
  static const inside = RingStyle(offset: -2);
}

/// 一般按鈕的鍵盤焦點：Tab 移得到、Enter／空白鍵按下、用鍵盤移到時畫外框（見檔頭）。[child] 是原本的按鈕（GestureDetector
/// 照舊接滑鼠與手指）；[radius] 是按鈕的圓角（已經乘好的數），[unit] 是一個 CSS 像素在這裡多大（沒給時觸控 1、滑鼠 desktopPx）。
class FocusTap extends StatefulWidget {
  const FocusTap({
    super.key,
    required this.onTap,
    required this.child,
    this.radius = 0,
    this.unit,
    this.ring = const RingStyle(),
    this.enabled = true,
    this.traverse = true,
    this.onPress,
    this.focusNode,
    this.autofocus = false,
    this.space = true,
  }) : builder = null;

  /// 自己畫焦點的樣子（`focused` 是用鍵盤移到這一顆；選單列那種換底色的）：不另外畫外框。
  const FocusTap.builder({
    super.key,
    required this.onTap,
    required Widget Function(BuildContext context, bool focused) this.builder,
    this.enabled = true,
    this.traverse = true,
    this.onPress,
    this.focusNode,
    this.autofocus = false,
    this.space = true,
  }) : child = null,
       radius = 0,
       unit = null,
       ring = null;

  /// 按下（Enter、放開空白鍵）時做的事；是 null 或 [enabled] 是 false 時移不到（網頁端 `:disabled` 的按鈕不能聚焦）。
  final VoidCallback? onTap;
  final Widget? child;
  final Widget Function(BuildContext context, bool focused)? builder;
  final double radius;
  final double? unit;

  /// 外框的樣子；null 時不畫（[builder] 自己畫）。
  final RingStyle? ring;
  final bool enabled;

  /// 在 Tab 的順序裡（分頁列只有選中的那一格在，其他的用方向鍵換，網頁端的 roving tabindex）。
  final bool traverse;

  /// 空白鍵按著、放開（按鈕畫按下的樣子，網頁端空白鍵按著時是 `:active`）。
  final ValueChanged<bool>? onPress;
  final FocusNode? focusNode;
  final bool autofocus;

  /// 空白鍵也按：按鈕是；連結（`<a href>`）只認 Enter（瀏覽器在連結上按空白鍵是捲動頁面），給 false。
  final bool space;

  @override
  State<FocusTap> createState() => _FocusTapState();
}

/// 包在 [MenuItemFocus] 裡的按鈕：焦點由選單那一項拿，按鈕自己不另外拿（不然 Tab 要按兩次）。
class FocusOwned extends InheritedWidget {
  const FocusOwned({super.key, required super.child});

  static bool of(BuildContext context) => context.getInheritedWidgetOfExactType<FocusOwned>() != null;

  @override
  bool updateShouldNotify(FocusOwned oldWidget) => false;
}

class _FocusTapState extends State<FocusTap> {
  TapFocusNode? _own;
  var _focused = false;
  var _pressing = false;

  @override
  void didUpdateWidget(FocusTap old) {
    super.didUpdateWidget(old);
    // 單選的一組（[RadioKeys]）用方向鍵換了選擇：那一組換上的這一個接過焦點。只認同一組：換了主題時「深浅」那一組的
    // 選中也跟著變，不能讓它搶走焦點。
    final moved = RadioKeys._moved;
    if (widget.traverse && !old.traverse && moved != null && _inGroup(moved)) {
      RadioKeys._moved = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _node.requestFocus();
      });
    }
  }

  /// 這一個在用方向鍵換了選擇的那一組裡（[RadioKeys.group]，沒給時是那一組的焦點節點）。
  bool _inGroup(Object moved) {
    final radio = context.findAncestorWidgetOfExactType<RadioKeys>();
    if (radio?.group != null) return radio!.group == moved;
    return moved is FocusNode && _node.ancestors.contains(moved);
  }

  FocusNode get _node => widget.focusNode ?? (_own ??= TapFocusNode(debugLabel: 'button'));

  bool get _active => widget.enabled && widget.onTap != null;

  @override
  void initState() {
    super.initState();
    KeyModality.instance.ensure();
  }

  @override
  void dispose() {
    KeyModality.instance.keyboard.removeListener(_changed);
    _own?.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _focusChange(bool focused) {
    // 只有拿著焦點的那一顆聽鍵盤操作的變化（畫面上幾百顆按鈕不必每次按下滑鼠都重畫）。
    if (focused) {
      KeyModality.instance.ensure();
      KeyModality.instance.keyboard.addListener(_changed);
    } else {
      KeyModality.instance.keyboard.removeListener(_changed);
    }
    if (!focused && _pressing) _press(false);
    setState(() => _focused = focused);
  }

  void _press(bool down) {
    _pressing = down;
    widget.onPress?.call(down);
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    final enter = key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter;
    final space = widget.space && key == LogicalKeyboardKey.space;
    if (!enter && !space) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    if (keys.isMetaPressed || keys.isControlPressed || keys.isAltPressed) return KeyEventResult.ignored;
    if (!_active) return KeyEventResult.ignored;
    if (enter) {
      // Enter：按下就算點一下，按住重複（Chromium 的 keydown 觸發 click）。
      if (event is! KeyUpEvent) widget.onTap!();
      return KeyEventResult.handled;
    }
    // 空白鍵：按著是按下的樣子，放開才算點一下。
    if (event is KeyDownEvent) {
      _press(true);
    } else if (event is KeyUpEvent && _pressing) {
      _press(false);
      widget.onTap!();
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    // 選單那一項已經拿焦點（確認鍵包在 MenuItemFocus 裡）：照原樣畫。
    if (FocusOwned.of(context)) return widget.builder?.call(context, false) ?? widget.child!;
    final visible = _focused && KeyModality.instance.keyboard.value;
    final ring = widget.ring;
    final Widget child;
    if (widget.builder != null) {
      child = widget.builder!(context, visible);
    } else {
      final unit = widget.unit ?? (UiScale.touchOf(context) ? 1.0 : desktopPx);
      // 外框不佔位置；沒有焦點時照樣留著這一層（元件樹不變，按鈕裡的狀態不會重來）。
      child = CustomPaint(
        foregroundPainter: visible && ring != null
            ? FocusRingPainter(
                ring.color ?? TapTheme.colorsOf(context).focusRing,
                radius: widget.radius,
                unit: unit,
                offset: ring.offset,
              )
            : null,
        child: widget.child,
      );
    }
    return Focus(
      focusNode: _node,
      autofocus: widget.autofocus,
      canRequestFocus: _active,
      skipTraversal: !widget.traverse,
      includeSemantics: false,
      onFocusChange: _focusChange,
      onKeyEvent: _key,
      child: child,
    );
  }
}

/// 方向鍵沒有元件接時捲動焦點所在的捲動區（網頁端方向鍵捲動頁面），沒有捲動區時什麼也不做；不在按鈕之間跳（Flutter 電腦版
/// 預設的 DirectionalFocusIntent）。輸入框、選單、分頁列、終端自己接的方向鍵照舊先給它們。
Map<ShortcutActivator, Intent> arrowScrollShortcuts(Map<ShortcutActivator, Intent> base) => {
  ...base,
  for (final (key, direction) in const [
    (LogicalKeyboardKey.arrowUp, AxisDirection.up),
    (LogicalKeyboardKey.arrowDown, AxisDirection.down),
    (LogicalKeyboardKey.arrowLeft, AxisDirection.left),
    (LogicalKeyboardKey.arrowRight, AxisDirection.right),
  ])
    SingleActivator(key): PrioritizedIntents(
      orderedIntents: [
        ScrollIntent(direction: direction),
        const DoNothingIntent(),
      ],
    ),
};

/// 焦點在一般的按鈕上（[FocusTap]）。
bool focusOnButton() => FocusManager.instance.primaryFocus is TapFocusNode;

/// 一組單選（網頁端的 radio 與分頁）：每一個用 [FocusTap]，`traverse` 給「是選中的那一個」，只有它在 Tab 的順序裡；焦點在
/// 組裡時方向鍵換選擇（左、上是前一個，右、下是後一個，到底繞回另一端），焦點跟著換上的那一個。包在整組外面。
class RadioKeys extends StatelessWidget {
  const RadioKeys({
    super.key,
    required this.count,
    required this.selected,
    required this.onSelect,
    required this.child,
    this.group,
  });

  /// 剛用方向鍵換了選擇的那一組（[group]，沒給時是那一組的焦點節點）：那一組換上的那一個（traverse 從 false 變 true）
  /// 接過焦點。換上之後（或下一格畫完還沒換上時）清掉。
  static Object? _moved;

  /// 同一組分成好幾個 RadioKeys 包（每一個選項各包一個，例如外观的主題跟「主题商店」排在同一排）時，給同一個物件。
  final Object? group;

  final int count;

  /// 選中的是第幾個（沒有選中的時是 -1：方向鍵從第一個起）。
  final int selected;
  final ValueChanged<int>? onSelect;
  final Widget child;

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    includeSemantics: false,
    onKeyEvent: (node, event) {
      final select = onSelect;
      if (event is KeyUpEvent || select == null || count == 0) return KeyEventResult.ignored;
      final step = switch (event.logicalKey) {
        LogicalKeyboardKey.arrowLeft || LogicalKeyboardKey.arrowUp => -1,
        LogicalKeyboardKey.arrowRight || LogicalKeyboardKey.arrowDown => 1,
        _ => 0,
      };
      if (step == 0) return KeyEventResult.ignored;
      final keys = HardwareKeyboard.instance;
      if (keys.isMetaPressed || keys.isControlPressed || keys.isAltPressed) return KeyEventResult.ignored;
      final next = selected < 0 ? 0 : (selected + step + count) % count;
      if (next != selected) {
        final mark = group ?? node;
        _moved = FocusManager.instance.primaryFocus is TapFocusNode ? mark : null;
        select(next);
        // 選擇沒換成（外面不接受）時，記號不留到之後滑鼠點的那一次。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (identical(_moved, mark)) _moved = null;
        });
        WidgetsBinding.instance.ensureVisualUpdate();
      }
      return KeyEventResult.handled;
    },
    child: child,
  );
}

/// 開關列（`label.setting-row` 包著 `input[role=switch]`）用鍵盤移到時，外框畫在開關外面，不畫在整列：整列的焦點由
/// 列拿（agent_pages.dart 的 DocPressable），開關（form.dart 的 TapSwitch）照這裡畫外框。
class SwitchFocus extends InheritedWidget {
  const SwitchFocus({super.key, required this.on, required super.child});

  final bool on;

  static bool of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<SwitchFocus>()?.on ?? false;

  @override
  bool updateShouldNotify(SwitchFocus oldWidget) => oldWidget.on != on;
}
