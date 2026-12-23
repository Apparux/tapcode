// 從按鈕彈出的選單：輸入卡左下的「+」（往上、靠左展開）、頂欄的「⋯」（往下、靠右展開）。對應 web/src/ContextMenu.tsx
// 的 DropMenu、menuLevel.tsx 的一層一層，與 styles.css 的 .menu、.menu.is-up、.menu-label、menuLevel.css 的
// .level-head、.level-back、.level-title：
// - 一項一行（圖示、名稱，右邊可以放命令或箭頭）；觸控時一列至少 44，滑鼠時 32；按下的那一下有底色，滑過的底色
//   只給滑鼠。
// - 可以推進下一層（[DropLevels.push]）：上面一列左邊「‹ 返回」（品牌色），標題置中；Esc 在下一層時回上一層，在
//   最上層時收起。
// - 點外面收起；切到別的 App 收起。
// - 鍵盤（ui/menu_focus.dart）：項目可以用 Tab 移到、Enter 執行；電腦上換到下一層、換成確認時焦點放進選單（第一個輸入框、
//   項目或「取消」），焦點在選單裡時切換會話的快捷鍵不攔；收起後焦點回到打開前的地方。
// - 右側欄的選單照右鍵選單畫（[DropMenu.contextMenu]，網頁端是 ContextMenu）：樣子、位置、動畫照 context_menu.dart，
//   上下鍵在項目間移動、Tab 收起、視窗大小變了收起。
// - 網頁端寫死的 CSS 像素（最窄 208／236、內距、圓角、圖示、離按鈕 6／10…）在滑鼠操作時乘 desktopPx（整個畫面放大 14/13
//   之後剛好）；跟著字級的（列高 32u、字）照觸控的數字寫。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import 'context_menu.dart' show BrowserContextMenuGuard, ContextConfirm, ContextMenuPlace;
import 'controls.dart';
import 'float_portal.dart';
import 'icon.dart';
import 'level_motion.dart';
import 'menu_focus.dart';
import 'option_menu.dart' show DangerButton;
import 'theme_surface.dart';
import 'ui_scale.dart';

/// 下一層。
class DropLevel {
  const DropLevel({required this.title, required this.builder, this.wide = false, this.form = false});

  final String title;
  final Widget Function(BuildContext context, DropLevels levels) builder;

  /// 寬的一層（斜杠命令的清單：寬 min(380, 畫面寬 − 24)，最高 min(60%, 460)，清單自己捲動）。
  final bool wide;

  /// 自己畫的一層（網頁端 MenuLevel 的 render：推送、未完成、新建分支這類表單）：照右鍵選單畫時 Tab 不收起，在這一層的
  /// 項目、按鈕與輸入框之間移動（見 ui/menu_focus.dart）。只列項目的一層（網頁端的 items）是 false。
  final bool form;
}

/// 危險的操作先在選單裡確認（`menu-confirm-view`）：一句說明，右下「取消」與確認鍵（剛出現的 0.6 秒按不下）。
class DropConfirm {
  const DropConfirm({
    required this.text,
    required this.action,
    required this.run,
    this.danger = true,
    this.manual = false,
  });

  /// 危險的操作：確認鍵是紅的、剛出現的 0.6 秒按不下；不是的（合併、變基）是主要按鈕。
  final bool danger;

  /// 做完之後不自己收起選單：[run] 自己決定收起或換到下一層（git 操作失敗時換成原因與下一步）。
  final bool manual;
  final String text;

  /// 確認鍵上的字（「结束进程」）。
  final String action;

  /// 確認之後做的事；丟出錯誤時把原因寫在選單裡，不收起。
  final Future<void> Function() run;
}

/// 選單裡用來換層、收起的控制（[DropMenu] 的選單，或畫在一頁裡的 [LevelsPage]）。
abstract class DropLevels {
  void push(DropLevel level);

  /// 先確認再做（危險的操作）。
  void confirm(DropConfirm confirm);
  void pop();

  /// 換掉最上面那一層（從失敗那一層重試又失敗：返回時不經過舊的原因）。
  void replace(DropLevel level);

  /// 選單還開著（非同步的操作做完時先看）。
  bool get open;

  /// 收起選單（選了一項之後）。
  void close();

  /// 收起再做（選完就關）。
  void choose(VoidCallback action) {
    close();
    action();
  }
}

class _MenuLevels extends DropLevels {
  _MenuLevels(this._state);

  final _DropMenuState _state;

  @override
  void push(DropLevel level) => _state._push(level);

  @override
  void confirm(DropConfirm confirm) => _state._ask(confirm);

  @override
  void pop() => _state._pop();

  @override
  void replace(DropLevel level) => _state._replace(level);

  @override
  bool get open => _state.mounted && _state._open;

  @override
  void close() => _state._close();
}

/// 同一套層（[DropLevel]、[DropConfirm]）畫在一頁裡（手機的分支選單）：最上層是 [builder]；下一層上面一列左邊
/// 「‹ 上一層」、標題置中，內容自己捲；[onClose] 收起這一頁。
class LevelsPage extends StatefulWidget {
  const LevelsPage({super.key, required this.title, required this.builder, required this.onClose, this.padding});

  /// 最上層的名稱（下一層左上角返回到哪裡）。
  final String title;
  final Widget Function(BuildContext context, DropLevels levels) builder;
  final VoidCallback onClose;
  final EdgeInsets? padding;

  @override
  State<LevelsPage> createState() => _LevelsPageState();
}

class _LevelsPageState extends State<LevelsPage> implements DropLevels {
  final _levels = <DropLevel>[];
  DropConfirm? _confirming;
  var _busy = false;
  var _closed = false;
  String? _error;

  @override
  bool get open => mounted && !_closed;

  @override
  void push(DropLevel level) => setState(() => _levels.add(level));

  @override
  void replace(DropLevel level) => setState(() {
    if (_levels.isNotEmpty) _levels.removeLast();
    _levels.add(level);
  });

  @override
  void confirm(DropConfirm confirm) => setState(() {
    _confirming = confirm;
    _error = null;
  });

  @override
  void pop() {
    if (_confirming != null) {
      setState(() {
        _confirming = null;
        _error = null;
      });
    } else if (_levels.isNotEmpty) {
      setState(_levels.removeLast);
    } else {
      close();
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    widget.onClose();
  }

  @override
  void choose(VoidCallback action) {
    close();
    action();
  }

  Future<void> _run(DropConfirm confirm) async {
    setState(() => _busy = true);
    try {
      await confirm.run();
      if (!mounted) return;
      if (confirm.manual) {
        setState(() => _confirming = null);
      } else {
        close();
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final level = _levels.lastOrNull;
    final confirming = _confirming;
    final body = KeyedSubtree(
      key: ValueKey(confirming == null ? _levels.length : -1),
      child: switch (confirming) {
        final confirm? => Align(
          alignment: Alignment.topLeft,
          child: _ConfirmView(
            confirm: confirm,
            busy: _busy,
            error: _error,
            onBack: pop,
            onRun: () => _run(confirm),
            wide: true,
          ),
        ),
        null => level == null ? widget.builder(context, this) : level.builder(context, this),
      },
    );
    return Padding(
      padding: widget.padding ?? EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (level != null)
            LevelHead(
              back: _levels.length > 1 ? _levels[_levels.length - 2].title : widget.title,
              title: level.title,
              onBack: pop,
            ),
          // 最上層或寬的一層（例如標籤清單）自己管捲動（搜尋框固定、清單在下面捲）；其他下一層整個捲。
          Expanded(
            child: (level == null || level.wide) && confirming == null ? body : SingleChildScrollView(child: body),
          ),
        ],
      ),
    );
  }
}

/// 從外面打開選單（長按、右鍵那一列）：[open] 的 at 是畫面上的位置，選單的左上角放在那裡；沒給時照按鈕的位置。
class DropMenuHandle {
  void Function(Offset? at)? _open;

  void open([Offset? at]) => _open?.call(at);
}

class DropMenu extends StatefulWidget {
  const DropMenu({
    super.key,
    required this.builder,
    required this.anchor,
    this.up = false,
    this.back,
    this.handle,
    this.left = false,
    this.maxWidth,
    this.maxHeight,
    this.contextMenu = false,
    this.place,
    this.dropdown = false,
    this.rootForm = false,
  });

  /// 往下展開時左緣對齊按鈕（分支按鈕、推送鈕底下的選單）；不然右緣對齊。
  final bool left;

  /// 最寬多少（git 的選單是 320，說明會換行；網頁端的 CSS 像素，電腦上乘 desktopPx）；沒給照內容。
  final double? maxWidth;

  /// 個別選單的高度上限；仍需服從鍵盤與安全區內的可用空間。
  final double? maxHeight;

  /// 從外面打開（長按、右鍵）。
  final DropMenuHandle? handle;

  /// 最上層的內容。
  final Widget Function(BuildContext context, DropLevels levels) builder;

  /// 打開選單的那顆按鈕：`toggle` 打開或收起，`open` 是現在開著沒有。
  final Widget Function(bool open, VoidCallback toggle) anchor;

  /// 往上展開、靠左（輸入卡的「+」）；不然往下、靠右（頂欄的「⋯」）。
  final bool up;

  /// 最上層的名稱（下一層左上角返回到哪裡）；沒有就寫「返回」。
  final String? back;

  /// 照右鍵選單畫（網頁端右側欄的選單是 ContextMenu，GitUi 的 ActionMenu）：浮起面的底色、至少 220 寬、最寬 320、四邊 4
  /// 的內距；位置照 placeMenu（放不下時翻到另一邊）；出現與收起、換層照右鍵選單的動畫；上下鍵在項目間移動、Tab 收起；電腦上
  /// 一打開焦點就在第一項；視窗大小變了收起。從外面打開（[handle]）時左上角在那一點（右鍵的游標、長按的位置），從按鈕打開時
  /// 照 [place]。
  final bool contextMenu;

  /// 照右鍵選單畫、從按鈕打開時，選單的左上角放在哪（[anchor] 是按鈕在 Overlay 裡的位置；`flipY` 是往上翻時底邊貼著的地方）。
  /// 沒給時是按鈕右下角往左 4、往下 4（網頁端「⋯」的 `rect.right - 4, rect.bottom + 4`）。
  final ({double x, double y, double? flipY}) Function(Rect anchor)? place;

  /// 照右鍵選單畫時：右邊放不下時貼著畫面右緣（網頁端 ActionMenu 的 dropdown，從按鈕往下拉的），不翻到左邊。
  final bool dropdown;

  /// 最上層是自己畫的一層（[DropLevel.form]，Git 頂欄推送鈕一打開就是的「推送」、获取失敗的「未完成」）。
  final bool rootForm;

  @override
  State<DropMenu> createState() => _DropMenuState();
}

class _DropMenuState extends State<DropMenu> with TickerProviderStateMixin {
  final _portal = FloatPortalController();
  // 出現（menu-up／menu-in，200ms；照右鍵選單畫時 160ms）。
  late final _enter = AnimationController(vsync: this, duration: TapMotion.normal);
  // 照右鍵選單畫時收起：TapMotion.fast 淡出、縮一點（menu-out，ease-in），這段時間點不到。
  late final _leave = AnimationController(vsync: this, duration: TapMotion.fast);
  final _levels = <DropLevel>[];
  DropConfirm? _confirming;
  var _busy = false;
  String? _error;
  late final DropLevels _controls = _MenuLevels(this);
  var _listening = false;
  AppLifecycleListener? _life;

  /// 照右鍵選單畫、正在收起（淡出中）。
  var _closing = false;

  bool get _open => _portal.isShowing && !_closing;

  /// 從外面打開時選單左上角的位置（Overlay 裡的座標）；從按鈕打開是 null。
  Offset? _at;

  /// 鍵盤：選單的焦點、打開前焦點在哪（收起後放回去）、上一次放焦點時是哪一層。
  final _focus = GlobalKey<MenuFocusState>();
  FocusNode? _previous;
  String? _focusedLevel;

  /// 打開時的視窗大小（照右鍵選單畫的，變了就收起）。
  Size? _size;

  @override
  void initState() {
    super.initState();
    widget.handle?._open = _openAt;
  }

  @override
  void didUpdateWidget(DropMenu old) {
    super.didUpdateWidget(old);
    if (old.handle != widget.handle) {
      old.handle?._open = null;
      widget.handle?._open = _openAt;
    }
  }

  void _openAt(Offset? at) {
    if (!mounted || _open) return;
    // 畫面上的位置換成 Overlay 裡的座標（電腦上整個畫面放大過，以前直接拿來用，越往右下偏越多）。
    final overlay = Overlay.maybeOf(context)?.context.findRenderObject();
    _show(at == null || overlay is! RenderBox ? at : overlay.globalToLocal(at));
  }

  void _toggle() => _open ? _close() : _show();

  void _show([Offset? at]) {
    _at = at;
    _levels.clear();
    _confirming = null;
    _error = null;
    _closing = false;
    _leave.value = 0;
    _previous = FocusManager.instance.primaryFocus;
    _focusedLevel = null;
    _size = MediaQuery.sizeOf(context);
    setState(_portal.show);
    _listen(true);
    _enter.duration = Duration(milliseconds: widget.contextMenu ? 160 : 200);
    _enter.forward(from: 0);
  }

  void _close() {
    if (!_open) return;
    _listen(false);
    _restoreFocus();
    if (!widget.contextMenu || (MediaQuery.maybeDisableAnimationsOf(context) ?? false)) {
      setState(() {
        _portal.hide();
        _levels.clear();
      });
      return;
    }
    setState(() => _closing = true);
    _leave.forward(from: 0).whenComplete(() {
      if (!mounted || !_closing) return;
      setState(() {
        _closing = false;
        _portal.hide();
        _levels.clear();
      });
    });
  }

  /// 電腦上換了一層、換成確認時把焦點放進選單（網頁端：第一個輸入框、項目或確認的按鈕）；最上層只有照右鍵選單畫的才放
  /// （從按鈕拉出的選單打開時焦點留在原處）。回到最上層時，焦點本來在選單裡的放回第一項。觸控不搬焦點。
  void _claimFocus(String level) {
    if (!_open || UiScale.touchOf(context) || level == _focusedLevel) return;
    final before = _focusedLevel;
    _focusedLevel = level;
    final root = level == 'root';
    final inside = _focus.currentState?.hasFocus ?? false;
    if (root && !widget.contextMenu && !(before != null && inside)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _open) _focus.currentState?.focusFirst();
    });
  }

  /// 收起時焦點回到打開前的地方（焦點已經移到選單外面別處的不搶回來）。
  void _restoreFocus() {
    final previous = _previous;
    _previous = null;
    final menu = _focus.currentState;
    if (previous == null || previous.context == null || menu == null || !menu.mounted) return;
    final focus = FocusManager.instance.primaryFocus;
    if (focus == null || menu.hasFocus || focus == FocusManager.instance.rootScope) previous.requestFocus();
  }

  void _push(DropLevel level) => setState(() => _levels.add(level));

  void _replace(DropLevel level) => setState(() {
    if (_levels.isNotEmpty) _levels.removeLast();
    _levels.add(level);
  });

  void _pop() {
    if (_confirming != null) {
      setState(() {
        _confirming = null;
        _error = null;
      });
    } else if (_levels.isNotEmpty) {
      setState(_levels.removeLast);
    }
  }

  void _ask(DropConfirm confirm) => setState(() {
    _confirming = confirm;
    _error = null;
  });

  Future<void> _run(DropConfirm confirm) async {
    setState(() => _busy = true);
    try {
      await confirm.run();
      if (!mounted) return;
      if (confirm.manual) {
        setState(() => _confirming = null);
      } else {
        _close();
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _listen(bool on) {
    if (on == _listening) return;
    _listening = on;
    if (on) {
      FocusManager.instance.addEarlyKeyEventHandler(_escape);
      _life = AppLifecycleListener(onInactive: _close);
    } else {
      FocusManager.instance.removeEarlyKeyEventHandler(_escape);
      _life?.dispose();
      _life = null;
    }
  }

  /// Esc：在下一層時回上一層，在最上層收起；不讓它傳到輸入卡去中斷 CLI。
  KeyEventResult _escape(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) return KeyEventResult.ignored;
    _levels.isNotEmpty || _confirming != null ? _pop() : _close();
    return KeyEventResult.handled;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 會話切走了（保持掛載、不在眼前）：選單直接拿掉。
    if (!TickerMode.valuesOf(context).enabled && _open) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _close());
    }
    // 照右鍵選單畫的：視窗大小變了收起（網頁端的 resize；選單裡的輸入框正在打字時不收，手機的鍵盤彈出也會改大小）。
    final size = MediaQuery.sizeOf(context);
    final before = _size;
    if (!widget.contextMenu || !_open || before == null || before == size) return;
    _size = size;
    final focus = FocusManager.instance.primaryFocus;
    final typing = focus?.context?.findAncestorStateOfType<EditableTextState>() != null;
    if (typing && (_focus.currentState?.hasFocus ?? false)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _close());
  }

  @override
  void dispose() {
    if (widget.handle?._open == _openAt) widget.handle?._open = null;
    _listen(false);
    _enter.dispose();
    _leave.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FloatPortal.layoutBuilder(
    controller: _portal,
    overlayChildBuilder: _layer,
    onPop: () => _levels.isNotEmpty || _confirming != null ? _pop() : _close(),
    child: TextFieldTapRegion(child: widget.anchor(_open, _toggle)),
  );

  /// 這一層的名稱（換層的過場、放焦點照它）：確認也算一層。
  String get _levelKey =>
      _confirming != null ? 'confirm:${_levels.length}' : (_levels.isEmpty ? 'root' : 'level:${_levels.length}');

  /// 選單的內容：下一層上面那一列（返回與標題）與這一層（或確認）。
  ({Widget? head, Widget body}) _content(BuildContext context) {
    final level = _levels.lastOrNull;
    return (
      head: level == null
          ? null
          : LevelHead(
              back: _levels.length > 1 ? _levels[_levels.length - 2].title : (widget.back ?? '返回'),
              title: level.title,
              onBack: _pop,
            ),
      // 換了一層就換一份內容（key 照層數）；先確認時換成確認的說明與按鈕。
      body: KeyedSubtree(
        key: ValueKey(_confirming == null ? _levels.length : -1),
        child: switch (_confirming) {
          final confirm? => _ConfirmView(
            confirm: confirm,
            busy: _busy,
            error: _error,
            onBack: _pop,
            onRun: () => _run(confirm),
          ),
          null => level == null ? widget.builder(context, _controls) : level.builder(context, _controls),
        },
      ),
    );
  }

  Widget _layer(BuildContext context, OverlayChildLayoutInfo info) {
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final overlay = info.overlaySize;
    _claimFocus(_levelKey);
    if (widget.contextMenu) return _contextLayer(context, anchor, overlay);
    final level = _levels.lastOrNull;
    final wide = level?.wide ?? false;
    final media = MediaQuery.of(context);
    final touch = UiScale.touchOf(context);
    final k = touch ? 1.0 : desktopPx;
    final insets = FloatHost.verticalInsetsOf(context);
    final topLimit = math.min(overlay.height, insets.top + 8 * k);
    final bottomLimit = math.max(topLimit, math.min(overlay.height, media.size.height - insets.bottom) - 8 * k);
    // `.menu.is-up`：底邊在按鈕上面 10、左邊比按鈕往左 6；`.menu`：在按鈕下面 6、靠右。
    final width = wide ? math.min((touch ? 316 : 368) * k, overlay.width - 24 * k) : null;
    final available = math.max(
      0.0,
      widget.up
          ? math.min(anchor.top - 10 * k, bottomLimit) - topLimit
          : bottomLimit - math.max(anchor.bottom + 6 * k, topLimit),
    );
    final preferred = wide
        ? math.min(overlay.height * 0.6, 460 * k)
        : widget.maxHeight == null
        ? available
        : widget.maxHeight! * k;
    final maxHeight = math.min(available, preferred);
    final content = _content(context);
    final box = MenuFocus(
      key: _focus,
      child: _Panel(
        maxWidth: widget.maxWidth == null ? null : math.min(widget.maxWidth! * k, overlay.width - 16),
        width: width,
        minWidth: (widget.up ? (touch ? 188 : 210) : (touch ? 172 : 188)) * k,
        maxHeight: maxHeight,
        wide: wide,
        unit: k,
        head: content.head,
        body: content.body,
      ),
    );
    return Positioned.fill(
      child: TextFieldTapRegion(
        // 選單開著時後面點不到（遮罩），iOS 的無障礙樹也只留選單：照手指的位置找、VoiceOver 都只在選單裡。只在選單接在
        // 宿主底下時擋（FloatPortal；接在按鈕底下時擋掉按鈕，選單跟著從樹裡拿掉）。網頁版照舊不擋。
        child: BlockSemantics(
          blocking: FloatPortal.dockedOf(context),
          child: Stack(
            children: [
              Positioned.fill(
                child: ExcludeSemantics(
                  child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: _close),
                ),
              ),
              CustomSingleChildLayout(
                delegate: _Place(
                  anchor: anchor,
                  up: widget.up,
                  bottom: bottomLimit,
                  top: topLimit,
                  at: _at,
                  left: widget.left,
                  unit: k,
                ),
                child: FadeTransition(
                  opacity: CurvedAnimation(parent: _enter, curve: tapEase),
                  child: ScaleTransition(
                    scale: Tween(begin: 0.96, end: 1.0).animate(CurvedAnimation(parent: _enter, curve: tapEase)),
                    alignment: _at != null || widget.left
                        ? Alignment.topLeft
                        : (widget.up ? Alignment.bottomLeft : Alignment.topRight),
                    child: box,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 照右鍵選單畫（`.context-menu`）：浮起面的底色、一圈接縫色的線、圓角 10、四邊 4 的內距，至少 220 寬、最寬 320；確認時寬
  /// min(300, 100vw − 16)、留白 12 12 10 14。位置照 placeMenu；出現時從上方 4 淡入、縮放 0.97（160ms），收起時淡出、縮到
  /// 0.98（120ms，收起中點不到）；換層時寬高平滑變化、內容滑入。
  Widget _contextLayer(BuildContext context, Rect anchor, Size overlay) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final at = _at;
    final point = at != null
        ? (x: at.dx, y: at.dy, flipY: null)
        : widget.place?.call(anchor) ?? (x: anchor.right - 4 * px, y: anchor.bottom + 4 * px, flipY: null);
    final confirming = _confirming;
    final Widget inner;
    if (confirming != null) {
      inner = SizedBox(
        width: math.min((touch ? 256 : 280) * px, overlay.width - 16 * px) - 2 * px,
        child: Padding(
          padding: EdgeInsets.fromLTRB(12 * px, 10 * px, 10 * px, 9 * px),
          child: ContextConfirm(
            text: confirming.text,
            action: confirming.action,
            danger: confirming.danger,
            armKey: confirming,
            busy: _busy,
            error: _error ?? '',
            onCancel: _pop,
            onRun: () => _run(confirming),
          ),
        ),
      );
    } else {
      final content = _content(context);
      inner = ConstrainedBox(
        constraints: BoxConstraints(minWidth: (touch ? 172 : 192) * px - 2 * px),
        child: IntrinsicWidth(
          child: Padding(
            padding: EdgeInsets.all(3.5 * px),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ?content.head,
                Flexible(child: SingleChildScrollView(child: content.body)),
              ],
            ),
          ),
        ),
      );
    }
    final box = MenuFocus(
      key: _focus,
      arrows: true,
      onTab: _close,
      // 現在這一層是不是自己畫的（確認也照它所在的那一層，網頁端確認時 level 照舊）。
      form: _levels.lastOrNull?.form ?? widget.rootForm,
      child: Semantics(
        // 外層不掛名稱（iOS 把有名稱的容器當成一個元素，裡面的項目點不到）。
        container: true,
        explicitChildNodes: true,
        child: Container(
          constraints: BoxConstraints(maxWidth: math.min((touch ? 260 : 288) * px, overlay.width - 16 * px)),
          // 照右鍵選單畫：底照 --panel-bg（主題包可以是漸層、圖檔或半透明，見 ui/theme_surface.dart）。
          decoration: surfaceDecoration(
            context,
            paint: ThemePaints.of(context).panel,
            color: c.panelBg,
            border: Border.all(color: c.border, width: px),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * 1.05 * px),
            boxShadow: theme.shadows.shadowOverlay,
            inset: theme.shadows.overlayInset,
          ),
          child: LevelMotion(level: _levelKey, depth: _levels.length + (confirming != null ? 1 : 0), child: inner),
        ),
      ),
    );
    final enter = CurvedAnimation(parent: _enter, curve: tapEase);
    final leave = CurvedAnimation(parent: _leave, curve: Curves.easeIn);
    return Positioned.fill(
      child: IgnorePointer(
        ignoring: _closing,
        child: TextFieldTapRegion(
          child: BlockSemantics(
            blocking: FloatPortal.dockedOf(context),
            child: Stack(
              children: [
                // 點外面、在外面按右鍵都收起（`.context-scrim`）。
                Positioned.fill(
                  child: BrowserContextMenuGuard(
                    child: ExcludeSemantics(
                      child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: _close, onSecondaryTap: _close),
                    ),
                  ),
                ),
                CustomSingleChildLayout(
                  delegate: ContextMenuPlace(
                    x: point.x,
                    y: point.y,
                    flipY: point.flipY,
                    dropdown: widget.dropdown,
                    margin: 8 * px,
                  ),
                  // 主題寫了 --panel-backdrop 時後面是毛玻璃，淡入改在毛玻璃裡面（見 PanelBackdrop）。
                  child: AnimatedBuilder(
                    animation: Listenable.merge([enter, leave]),
                    builder: (context, child) => Opacity(
                      opacity: panelGlass(context) ? 1 : enter.value * (1 - leave.value),
                      child: Transform.translate(
                        offset: Offset(0, -4 * (1 - enter.value)),
                        child: Transform.scale(
                          scale: (0.97 + 0.03 * enter.value) * (1 - 0.02 * leave.value),
                          child: PanelBackdrop(
                            borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
                            opacity: enter.value * (1 - leave.value),
                            child: child!,
                          ),
                        ),
                      ),
                    ),
                    child: box,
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

/// 選單擺在哪：往上的底邊在按鈕上面 10、左邊往左 6；往下的在按鈕下面 6、右邊對齊按鈕；放不下時往畫面裡移，
/// 離邊 8。
class _Place extends SingleChildLayoutDelegate {
  _Place({
    required this.anchor,
    required this.up,
    required this.bottom,
    required this.top,
    this.at,
    this.left = false,
    this.unit = 1,
  });

  /// 網頁端的 CSS 像素乘多少（滑鼠操作時 desktopPx）：離按鈕的 6、10。
  final double unit;

  final bool left;

  /// 從外面打開（長按、右鍵）：左上角放在這裡。
  final Offset? at;
  final Rect anchor;
  final bool up;
  final double bottom;
  final double top;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(maxWidth: constraints.maxWidth - 16, maxHeight: math.max(0.0, bottom - top));

  @override
  Offset getPositionForChild(Size size, Size child) {
    final x = at?.dx ?? (up ? anchor.left - 6 * unit : (left ? anchor.left : anchor.right - child.width));
    final y = at?.dy ?? (up ? anchor.top - 10 * unit - child.height : anchor.bottom + 6 * unit);
    return Offset(
      x.clamp(8.0, math.max(8.0, size.width - 8 - child.width)),
      y.clamp(top, math.max(top, bottom - child.height)),
    );
  }

  @override
  bool shouldRelayout(_Place old) =>
      old.anchor != anchor ||
      old.up != up ||
      old.bottom != bottom ||
      old.top != top ||
      old.at != at ||
      old.left != left ||
      old.unit != unit;
}

/// 選單的框（`.menu`）：4 的內距、圓角 10、一圈接縫色的線、浮起的陰影。
class _Panel extends StatelessWidget {
  const _Panel({
    required this.body,
    required this.minWidth,
    required this.maxHeight,
    required this.wide,
    this.head,
    this.width,
    this.maxWidth,
    this.unit = 1,
  });

  /// 網頁端的 CSS 像素乘多少（滑鼠操作時 desktopPx）：內距 4、框 1、圓角。
  final double unit;
  final double? maxWidth;
  final Widget body;
  final Widget? head;
  final double? width;
  final double minWidth;
  final double maxHeight;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ?head,
        // 寬的一層自己管捲動（清單在搜尋框下面捲）；其他的整個選單捲。
        wide ? Flexible(child: body) : Flexible(child: SingleChildScrollView(child: body)),
      ],
    );
    // 外層不掛名稱（跟右鍵選單、會話欄的動作列一樣）：iOS 把有名稱的容器當成一個元素，裡面的項目 VoiceOver 與照名稱找都
    // 找不到（iOS 上會讓「+」選單內各項目無法被輔助技術定位）。
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        width: width,
        constraints: BoxConstraints(
          minWidth: width ?? minWidth,
          maxWidth: width ?? maxWidth ?? double.infinity,
          maxHeight: maxHeight,
        ),
        padding: EdgeInsets.fromLTRB(3.5 * unit, 3.5 * unit, 3.5 * unit, wide ? 0 : 3.5 * unit),
        decoration: BoxDecoration(
          color: c.bg,
          border: Border.all(color: c.border, width: unit),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * 1.05 * unit),
          boxShadow: theme.shadows.shadowOverlay,
        ).withInset(theme.shadows.overlayInset),
        // 寬度已定時不包 IntrinsicWidth，讓寬的一層可直接使用延遲建立的 ListView.builder。
        child: width != null ? content : IntrinsicWidth(child: content),
      ),
    );
  }
}

/// 下一層上面那一列（`.level-head`）：左邊「‹ 上一層」（品牌色），標題置中（右邊放一份看不見的返回，左右一樣寬，
/// 標題才在正中間）；跟內容之間一條接縫。
class LevelHead extends StatelessWidget {
  const LevelHead({
    super.key,
    required this.back,
    required this.title,
    required this.onBack,
    this.glyph = 17,
    this.stroke = 2,
  });

  final String back;
  final String title;

  /// 返回；沒有時（一打開就在這一層，網頁端 ContextMenu 的 `start`，例如 Git 頂欄的「推送」）左右不放返回鍵，標題撐滿、
  /// 置中（`.level-head` 兩邊是空的 span，標題左右各隔 4）。
  final VoidCallback? onBack;

  /// 返回的箭頭：照網頁端 menuLevel.tsx 的 LevelHead，17、線寬 2（DropMenu、右鍵選單、狀態列的小框都用它；以前預設
  /// 是 16、1.75，只有右鍵選單另外給）。
  final double glyph;
  final double stroke;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    // 內距、間距、框、箭頭是網頁端的固定 CSS 像素（滑鼠操作時乘 desktopPx）；最低的高照字級（36u、32u）。
    final k = touch ? 1.0 : desktopPx;
    Widget backButton() {
      final content = Container(
        constraints: BoxConstraints(minHeight: touch ? 30 : 28 * desktopPx),
        padding: EdgeInsets.fromLTRB(2 * k, 0, 6 * k, 0),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: k,
          children: [
            TapIconView(TapIcon.chevronLeft, size: math.min(glyph, 15.0) * k, stroke: stroke, color: c.brand),
            Text(back, style: TapText.sans(11.4, height: 16.8, color: c.brand)),
          ],
        ),
      );
      return _Pressable(
        label: back,
        radius: TapSizes.radiusSm * 0.82 * k,
        soft: true,
        role: MenuRole.other,
        onTap: onBack!,
        child: content,
      );
    }

    final titleWidget = Text(
      title,
      textAlign: TextAlign.center,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TapText.sans(11.8, height: 17.4, weight: FontWeight.w600, color: c.fg),
    );
    return Container(
      constraints: BoxConstraints(minHeight: touch ? 34 : 32 * desktopPx),
      margin: EdgeInsets.only(bottom: 3 * k),
      padding: EdgeInsets.only(bottom: 2 * k),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: c.border.withValues(alpha: 0.78), width: k),
        ),
      ),
      child: onBack == null
          ? Padding(
              padding: EdgeInsets.symmetric(horizontal: 6 * k),
              child: Center(child: titleWidget),
            )
          : _LevelHeadRow(gap: 4 * k, rightInset: 6 * k, back: backButton(), title: titleWidget),
    );
  }
}

/// 標題列自適應排版：寬度充裕時將標題嚴格置中；窄小浮層返回鍵較長時向右讓開，避免右側隱形占位造成標題提早截斷。
class _LevelHeadRow extends MultiChildRenderObjectWidget {
  _LevelHeadRow({required this.gap, required this.rightInset, required Widget back, required Widget title})
    : super(children: [back, title]);

  final double gap;
  final double rightInset;

  @override
  _RenderLevelHeadRow createRenderObject(BuildContext context) => _RenderLevelHeadRow(gap, rightInset);

  @override
  void updateRenderObject(BuildContext context, _RenderLevelHeadRow renderObject) {
    renderObject
      ..gap = gap
      ..rightInset = rightInset;
  }
}

class _LevelHeadParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderLevelHeadRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _LevelHeadParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _LevelHeadParentData> {
  _RenderLevelHeadRow(this._gap, this._rightInset);

  double _gap;
  set gap(double value) {
    if (_gap == value) return;
    _gap = value;
    markNeedsLayout();
  }

  double _rightInset;
  set rightInset(double value) {
    if (_rightInset == value) return;
    _rightInset = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _LevelHeadParentData) child.parentData = _LevelHeadParentData();
  }

  RenderBox? get _back => firstChild;
  RenderBox? get _title => _back == null ? null : childAfter(_back!);

  @override
  double computeMinIntrinsicWidth(double height) {
    final back = _back?.getMinIntrinsicWidth(height) ?? 0;
    final title = _title?.getMinIntrinsicWidth(height) ?? 0;
    return back + _gap + title + _rightInset;
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final back = _back?.getMaxIntrinsicWidth(height) ?? 0;
    final title = _title?.getMaxIntrinsicWidth(height) ?? 0;
    return back + _gap + title + _rightInset;
  }

  @override
  double computeMinIntrinsicHeight(double width) =>
      math.max(_back?.getMinIntrinsicHeight(width) ?? 0, _title?.getMinIntrinsicHeight(width) ?? 0);

  @override
  double computeMaxIntrinsicHeight(double width) =>
      math.max(_back?.getMaxIntrinsicHeight(width) ?? 0, _title?.getMaxIntrinsicHeight(width) ?? 0);

  @override
  void performLayout() {
    final back = _back!;
    final title = _title!;
    final maxW = constraints.maxWidth;
    final loose = BoxConstraints(maxWidth: maxW, maxHeight: constraints.maxHeight);
    back.layout(loose, parentUsesSize: true);
    final backEnd = back.size.width + _gap;
    final titleRoom = math.max(0.0, maxW - backEnd - _rightInset);
    title.layout(BoxConstraints(maxWidth: titleRoom, maxHeight: constraints.maxHeight), parentUsesSize: true);

    final width = constraints.constrainWidth(maxW.isFinite ? maxW : backEnd + title.size.width + _rightInset);
    final height = constraints.constrainHeight(math.max(back.size.height, title.size.height));
    size = Size(width, height);

    (back.parentData! as _LevelHeadParentData).offset = Offset(0, (height - back.size.height) / 2);
    final centered = (width - title.size.width) / 2;
    final maxLeft = math.max(backEnd, width - _rightInset - title.size.width);
    final titleLeft = centered >= backEnd && centered + title.size.width <= width - _rightInset
        ? centered
        : backEnd + math.max(0.0, (maxLeft - backEnd) / 2);
    (title.parentData! as _LevelHeadParentData).offset = Offset(titleLeft, (height - title.size.height) / 2);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);
}

/// 確認（`.menu-confirm-view`）：一句說明（13、--fg-2、行高 1.65），右下「取消」與確認鍵。
class _ConfirmView extends StatelessWidget {
  const _ConfirmView({
    required this.confirm,
    required this.busy,
    required this.error,
    required this.onBack,
    required this.onRun,
    this.wide = false,
  });

  /// 畫在一頁裡：照頁面的寬度，不限 272。
  final bool wide;
  final DropConfirm confirm;
  final bool busy;
  final String? error;
  final VoidCallback onBack;
  final VoidCallback onRun;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: wide ? double.infinity : 272 * k),
      child: Padding(
        padding: EdgeInsets.fromLTRB(8 * k, 8 * k, 6 * k, 4 * k),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              liveRegion: true,
              child: Text(
                confirm.text,
                style: TapText.sans(12.0714, height: 12.0714 * 1.65, color: c.fg2),
              ),
            ),
            SizedBox(height: 12 * k),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              spacing: 8 * k,
              children: [
                _ActionFocus(
                  onTap: onBack,
                  child: TapButton(label: '取消', small: true, onPressed: onBack),
                ),
                busy
                    ? SizedBox(
                        width: 34 * k,
                        height: 34 * k,
                        child: Center(
                          child: Spinner(size: 14 * k, color: c.destructive),
                        ),
                      )
                    : confirm.danger
                    ? DangerButton(label: confirm.action, armKey: confirm, onPressed: onRun)
                    : _ActionFocus(
                        onTap: onRun,
                        child: TapButton(label: confirm.action, small: true, primary: true, onPressed: onRun),
                      ),
              ],
            ),
            if (error != null)
              Padding(
                padding: EdgeInsets.only(top: 8 * k),
                child: Text(error!, style: TapText.sans(11.1429, height: 16.7, color: c.destructive)),
              ),
          ],
        ),
      ),
    );
  }
}

/// 選單裡的一項（`.menu > button`）：圖示（16，--muted-fg）、名稱，右邊可以放命令（mono 小字）或箭頭（有下一層）。
class DropItem extends StatelessWidget {
  const DropItem({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.end,
    this.chevron = false,
    this.hint,
  });

  final TapIcon icon;
  final String label;
  final VoidCallback onTap;

  /// 右邊的命令（`code.menu-end`，例如「/compact」）。
  final String? end;

  /// 有下一層：右邊一個箭頭。
  final bool chevron;

  /// 滑過的提示（無障礙的補充）。
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    // 內距、間距、圖示、圓角是網頁端的固定 CSS 像素：滑鼠操作時乘 desktopPx（列寬才是 226，不是 243.4）。
    final k = touch ? 1.0 : desktopPx;
    return _Pressable(
      label: label,
      hint: hint ?? end,
      radius: TapSizes.radiusSm * 0.82 * k,
      onTap: onTap,
      child: Container(
        constraints: BoxConstraints(minHeight: touch ? 34 : 30 * desktopPx),
        padding: EdgeInsets.symmetric(horizontal: 9 * k),
        child: Row(
          spacing: 8 * k,
          children: [
            TapIconView(icon, size: 14 * k, color: c.mutedFg),
            Expanded(
              child: Text(
                label,
                style: TapText.sans(11.8, height: 17.2, color: c.fg, letterSpacing: noSpacing),
              ),
            ),
            if (end != null) Text(end!, style: TapText.mono(10.5, height: 15.6, color: c.mutedFg)),
            if (chevron) TapIconView(TapIcon.chevronRight, size: 13.5 * k, color: c.mutedFg),
          ],
        ),
      ),
    );
  }
}

/// 一組項目的名稱（`.menu-label`）：上面一條接縫，小一號的淡字。
class DropLabel extends StatelessWidget {
  const DropLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Container(
      margin: EdgeInsets.only(top: 3 * k),
      padding: EdgeInsets.fromLTRB(9 * k, 7 * k, 9 * k, 3 * k),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: c.border.withValues(alpha: 0.78), width: k),
        ),
      ),
      child: Text(text, style: TapText.sans(10.3, height: 15, color: c.mutedFg)),
    );
  }
}

/// 按下時亮一下（`:active`，--fg 的 9%）；滑鼠滑過時 --muted 的底色（`soft` 的是品牌色的淡底，返回鍵）。
class _Pressable extends StatefulWidget {
  const _Pressable({
    required this.label,
    required this.radius,
    required this.onTap,
    required this.child,
    this.hint,
    this.soft = false,
    this.role = MenuRole.item,
  });

  final String label;
  final String? hint;
  final double radius;
  final VoidCallback onTap;
  final Widget child;
  final bool soft;

  /// 鍵盤：選單的一項（上下鍵、打開時放焦點），或返回鍵這類其他按鈕（只有 Tab 移得到）。
  final MenuRole role;

  @override
  State<_Pressable> createState() => _PressableState();
}

class _PressableState extends State<_Pressable> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final Color? color = widget.soft
        ? (_down || (!touch && _over) ? c.brandSoft : null)
        : _down
        ? c.fg.withValues(alpha: 0.09)
        : (!touch && _over ? c.muted : null);
    // 用鍵盤移到時畫焦點的外框（`.menu > button`、`.level-back` 照全域的 `:focus-visible`）。
    return MenuItemFocus(
      role: widget.role,
      onTap: widget.onTap,
      builder: (focused) => FocusRing(
        on: focused,
        radius: widget.radius,
        unit: touch ? 1 : desktopPx,
        child: Semantics(
          button: true,
          label: widget.label,
          hint: widget.hint,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _over = true),
            onExit: (_) => setState(() => _over = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (_) => setState(() => _down = true),
              onTapCancel: () => setState(() => _down = false),
              onTapUp: (_) => setState(() => _down = false),
              onTap: widget.onTap,
              child: DecoratedBox(
                decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(widget.radius)),
                child: widget.child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 確認的按鈕（「取消」、不危險的確認鍵）：可以用鍵盤移到（換成確認時焦點放在「取消」），Enter 也算按；移到時畫焦點的外框。
class _ActionFocus extends StatelessWidget {
  const _ActionFocus({required this.onTap, required this.child});

  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => MenuItemFocus(
    role: MenuRole.action,
    onTap: onTap,
    builder: (focused) => FocusRing(on: focused, radius: TapSizes.radiusSm * 7 / 8, child: child),
  );
}
