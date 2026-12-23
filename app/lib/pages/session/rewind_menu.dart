// 回到某一輪之前（CLI 的 /rewind）：從那一輪收尾列的「⋯」旁彈出的 CLI 動作選單。對應 web/src/MenuSheet.tsx 的 MenuPopover
// （`command` 是 REWIND 的那幾處）與 optionMenu.css 的 `.option-menu.is-compact.is-cli`、`.option-menu-quote`、
// `.option-menu-note`：
// - 標題「回到这一轮之前」；還在 CLI 的訊息清單裡找那一輪時寫「正在 /rewind 的列表中查找这一轮…」（轉圈）。
// - 找到了：標題下面是那一輪的提問（最多兩行），列出 CLI 的動作（恢复代码和对话、恢复对话…，中文照 CLI 的 menuText），最下面
//   一句說明（恢復代碼不包括哪些）。點一項就由 Tap-Code 在終端裡替你選（那一項轉圈、其他的淡一點），沒選成的原因寫在
//   選項下面。
// - 點外面、按 Esc 收起（替你按 Esc 退出 CLI 的動作選單與清單）；開著時後面的對話點不到、捲不動（網頁端的 option-scrim）。
// - 受保護的畫面（網頁端的 data-protected，docs/extensions/security.md 的 S-09）：包著 ThemeProtected，主題的 theme.css 碰不到；
//   外框照設計變數畫，沒有接掛勾 menu（網頁端受保護之後也照核心的）。
// 位置照 logic/anchor_place.dart 的規則（預設在按鈕上方、左緣對齊，見 [_Anchored]）。數字照網頁端量的（measure.mjs 的 turn 情境 STEP=rewind）：
// 跟著介面大小的照觸控的數寫，固定的 CSS 像素在滑鼠操作時乘 desktopPx。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../cli/index.dart' show cliOf;
import '../../cli/types.dart' show RewindOutcome;
import '../../logic/cli_menu.dart';
import '../../state/cli_menu_controller.dart';
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/controls.dart' show Spinner, mix;
import '../../ui/float_portal.dart';
import '../../ui/icon.dart';
import '../../ui/menu_focus.dart';
import '../../ui/theme_part.dart' show ThemeProtected;
import '../../ui/theme_surface.dart';
import '../../ui/ui_scale.dart';

/// 介面縮放（觸控 13/14）下的長度：網頁端的 `calc(N * var(--u))`。
double _u(double value) => value * 13 / 14;

/// 選單的外框（測試量它在畫面上的位置與大小，跟網頁端的 `.option-menu.is-cli` 比）。
const rewindMenuKey = ValueKey<String>('rewind-menu');

/// 回退的選單開著沒有（找那一輪、或列著動作）。
bool rewindShown(MenuState? state) =>
    state != null && state.command == rewindCommand && !(state is MenuOpening && state.auto);

/// 掛在收尾列的「⋯」（[child]）上：[state] 是回退的選單時從它旁邊彈出。
class RewindMenu extends StatefulWidget {
  const RewindMenu({
    super.key,
    required this.state,
    required this.agent,
    required this.onChoose,
    required this.onCancel,
    required this.onTerminal,
    required this.child,
  });

  final MenuState? state;
  final String agent;
  final ValueChanged<MenuItem> onChoose;
  final VoidCallback onCancel;

  /// 「在终端里操作」：交回終端（不按任何鍵），切到終端畫面在 CLI 自己的清單或選單裡選。
  final VoidCallback onTerminal;
  final Widget child;

  @override
  State<RewindMenu> createState() => _RewindMenuState();
}

class _RewindMenuState extends State<RewindMenu> with SingleTickerProviderStateMixin {
  final _portal = FloatPortalController();
  // 出現（menu-up：TapMotion.normal，從下面 4 長出來、從 0.97 放大）。
  late final _enter = AnimationController(vsync: this, duration: TapMotion.normal);
  final _focus = GlobalKey<MenuFocusState>();
  var _listening = false;

  /// 打開前焦點在哪（通常是輸入框）：收起時放回去（網頁端 MenuPopover 的 previous）。
  FocusNode? _previous;

  /// 覆寫代碼選項的原地二段確認狀態：首次點擊鎖定 0.6s 後允許二次點擊確認，防止誤觸。
  int? _armedNumber;
  var _armedReady = false;
  Timer? _armUnlock;
  Timer? _armReset;

  void _clearArm() {
    _armUnlock?.cancel();
    _armUnlock = null;
    _armReset?.cancel();
    _armReset = null;
    if (_armedNumber != null || _armedReady) {
      if (mounted) {
        setState(() {
          _armedNumber = null;
          _armedReady = false;
        });
      } else {
        _armedNumber = null;
        _armedReady = false;
      }
    }
  }

  bool _overwritesCode(MenuItem item, String label, RewindOutcome? outcome) {
    if (outcome == RewindOutcome.code || outcome == RewindOutcome.both) return true;
    if (outcome != null) return false;
    final lower = item.label.toLowerCase();
    return lower.contains('code') || label.contains('代码');
  }

  void _handleItemTap(MenuItem item, String label, RewindOutcome? outcome) {
    if (!_overwritesCode(item, label, outcome)) {
      _clearArm();
      widget.onChoose(item);
      return;
    }
    if (_armedNumber == item.number) {
      if (!_armedReady) return;
      _clearArm();
      widget.onChoose(item);
      return;
    }
    _armUnlock?.cancel();
    _armReset?.cancel();
    setState(() {
      _armedNumber = item.number;
      _armedReady = false;
    });
    _armUnlock = Timer(const Duration(milliseconds: 600), () {
      if (mounted && _armedNumber == item.number) {
        setState(() => _armedReady = true);
      }
    });
    _armReset = Timer(const Duration(seconds: 5), _clearArm);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didUpdateWidget(RewindMenu old) {
    super.didUpdateWidget(old);
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  void _sync() {
    if (!mounted) return;
    final shown = rewindShown(widget.state);
    if (shown && !_portal.isShowing) {
      _previous = FocusManager.instance.primaryFocus;
      _portal.show();
      _enter.forward(from: 0);
      _listen(true);
    } else if (!shown && _portal.isShowing) {
      _clearArm();
      final held = _focus.currentState?.hasFocus ?? false;
      _portal.hide();
      _listen(false);
      // 焦點在選單裡（電腦上打開時放進去的）：收起後放回打開前的地方；焦點已經移到別處的不搶回來。
      final previous = _previous;
      _previous = null;
      if (held && previous != null && previous.context != null) previous.requestFocus();
    }
    // 電腦上列出動作時把焦點放到第一項（上下鍵在項目間移動、Enter 選）；觸控不搬焦點。
    if (shown && widget.state is MenuOpen && !UiScale.touchOf(context)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final menu = _focus.currentState;
        if (mounted && menu != null && !menu.hasFocus) menu.focusFirst();
      });
    }
  }

  void _listen(bool on) {
    if (on == _listening) return;
    _listening = on;
    if (on) {
      FocusManager.instance.addEarlyKeyEventHandler(_escape);
    } else {
      FocusManager.instance.removeEarlyKeyEventHandler(_escape);
    }
  }

  /// Esc 收起；輸入框握著焦點時也一樣，而且不讓 Esc 傳到輸入卡去中斷 CLI。
  KeyEventResult _escape(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) return KeyEventResult.ignored;
    widget.onCancel();
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    // 選單跟著拿掉（回退做完或收起時「⋯」不再包著它）：焦點掉了就放回打開前的地方。
    final previous = _previous;
    if (_portal.isShowing && previous != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final focus = FocusManager.instance.primaryFocus;
        if (previous.context != null && (focus == null || focus == FocusManager.instance.rootScope)) {
          previous.requestFocus();
        }
      });
    }
    _armUnlock?.cancel();
    _armReset?.cancel();
    _listen(false);
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FloatPortal.layoutBuilder(
    controller: _portal,
    onPop: widget.onCancel,
    overlayChildBuilder: _layer,
    child: widget.child,
  );

  Widget _layer(BuildContext context, OverlayChildLayoutInfo info) {
    final state = widget.state;
    if (!rewindShown(state)) return const SizedBox.shrink();
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final open = state is MenuOpen ? state : null;
    final cap = info.overlaySize.width - 16 * px;
    final fixed = open == null ? null : math.min(_u(touch ? 264 : 284), cap);
    final curve = CurvedAnimation(parent: _enter, curve: tapEase);
    return Positioned.fill(
      child: Stack(
        children: [
          // 後面點不到、捲不動；點一下收起（網頁端的 option-scrim）。
          Positioned.fill(
            child: ExcludeSemantics(
              child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: widget.onCancel),
            ),
          ),
          _Anchored(
            anchor: anchor,
            px: px,
            safe: MediaQuery.paddingOf(context),
            viewInsetsBottom: MediaQuery.viewInsetsOf(context).bottom,
            // 主題寫了 --panel-backdrop 時選單後面是毛玻璃（`.option-menu`），淡入改在毛玻璃裡面（見 PanelBackdrop）。
            child: AnimatedBuilder(
              animation: curve,
              builder: (context, child) => Opacity(
                opacity: panelGlass(context) ? 1 : curve.value,
                child: Transform.translate(
                  offset: Offset(0, 4 * px * (1 - curve.value)),
                  child: Transform.scale(
                    scale: 0.97 + 0.03 * curve.value,
                    alignment: Alignment.bottomLeft,
                    child: PanelBackdrop(
                      borderRadius: BorderRadius.circular(TapSizes.radiusMd * 1.1 * px),
                      opacity: curve.value,
                      child: child!,
                    ),
                  ),
                ),
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minWidth: fixed ?? math.min(_u(touch ? 188 : 204), cap),
                  maxWidth: fixed ?? math.min(_u(touch ? 264 : 284), cap),
                ),
                // CLI 選單卡片是受保護的畫面：主題的 theme.css 碰不到這一塊。
                child: ThemeProtected(
                  child: fixed == null
                      ? IntrinsicWidth(child: _panel(context, state!, px))
                      : _panel(context, state!, px),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _panel(BuildContext context, MenuState state, double px) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final cli = cliOf(widget.agent);
    final text = cli?.session?.menuText;
    final open = state is MenuOpen ? state : null;
    // 那一輪的提問（回退的第一步記著它）：照 CLI 的清單那樣把換行與連續的空白收成一個空白。
    final prompt = open?.path.firstOrNull?.label.replaceAll(RegExp(r'\s+'), ' ');
    final busy = open?.busy;
    final muted = TapText.sans(_u(11.5), height: _u(11.5) * 1.5, color: c.mutedFg);
    return MenuFocus(
      key: _focus,
      arrows: true,
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        child: Container(
          key: rewindMenuKey,
          // 底照 --panel-bg（主題包可以是漸層、圖檔或半透明，見 ui/theme_surface.dart）。
          decoration: surfaceDecoration(
            context,
            paint: ThemePaints.of(context).panel,
            color: c.panelBg,
            border: Border.all(color: c.border, width: px),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * 1.1 * px),
            boxShadow: theme.shadows.shadowOverlay,
            inset: theme.shadows.overlayInset,
          ),
          child: SingleChildScrollView(
            padding: EdgeInsets.all(3.5 * px),
            child: DefaultTextStyle.merge(
              style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // `.option-menu-label`：上 7、左右 10、下 5 的淡色小字。
                  Padding(
                    padding: EdgeInsets.fromLTRB(10 * px, 7 * px, 10 * px, 5 * px),
                    child: Text('回到这一轮之前', style: muted),
                  ),
                  // `.option-menu-quote`：那一輪的提問，最多兩行（左右 10、下 6）。
                  if (prompt != null && prompt.isNotEmpty)
                    Padding(
                      padding: EdgeInsets.fromLTRB(10 * px, 0, 10 * px, 6 * px),
                      child: Text(
                        '「$prompt」',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(_u(12.5), height: _u(12.5) * 1.5, color: c.fg2),
                      ),
                    ),
                  if (open == null) ...[
                    // `.option-menu-wait`：還在 CLI 的清單裡找那一輪。
                    Semantics(
                      liveRegion: true,
                      child: Container(
                        constraints: BoxConstraints(minHeight: _hitOf(context)),
                        padding: EdgeInsets.symmetric(horizontal: 10 * px),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Spinner(size: 14 * px, color: c.mutedFg),
                            SizedBox(width: 8 * px),
                            Flexible(
                              child: Text(
                                '正在 ${cli?.rewind?.command ?? 'CLI'} 的列表中查找这一轮…',
                                style: TapText.sans(_u(13), height: _u(13) * 1.5, color: c.mutedFg),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Container(height: px, margin: EdgeInsets.fromLTRB(6 * px, 4 * px, 6 * px, 4 * px), color: c.border),
                    _Action(label: '取消', icon: TapIcon.x, onTap: widget.onCancel),
                  ] else ...[
                    for (final item in open.menu.items)
                      Builder(
                        builder: (context) {
                          final translated = menuLabel(item.label, text);
                          final outcome = cli?.rewind?.outcome(item.label);
                          final armed = _armedNumber == item.number;
                          final armedLabel = armed
                              ? (_armedReady ? '再次点击确认：$translated' : '请稍候，即将可确认覆写代码')
                              : translated;
                          return _Item(
                            label: armedLabel,
                            isDefault: !armed && item.isDefault,
                            current: !armed && item.current,
                            busy: busy == item.number,
                            dimmed: (busy != null && busy != item.number) || (armed && !_armedReady),
                            danger: armed,
                            onTap: busy == null ? () => _handleItemTap(item, translated, outcome) : null,
                          );
                        },
                      ),
                    if (open.error case final error?)
                      Padding(
                        padding: EdgeInsets.fromLTRB(10 * px, 4 * px, 10 * px, 2 * px),
                        child: Semantics(
                          liveRegion: true,
                          child: Text(
                            error,
                            style: TapText.sans(_u(12), height: _u(12) * 1.5, color: c.destructive),
                          ),
                        ),
                      ),
                    // `.option-menu-note`：上面一條線（上隔 4），留白 8 10 6。
                    if (cli?.rewind?.note case final note? when note.isNotEmpty)
                      Container(
                        margin: EdgeInsets.only(top: 4 * px),
                        padding: EdgeInsets.fromLTRB(10 * px, 8 * px, 10 * px, 6 * px),
                        decoration: BoxDecoration(
                          border: Border(
                            top: BorderSide(color: c.border, width: px),
                          ),
                        ),
                        child: Text(
                          note,
                          style: TapText.sans(_u(11.5), height: _u(11.5) * 1.55, color: c.mutedFg),
                        ),
                      ),
                  ],
                  // `.option-menu-sep`（上下 4、左右縮 6）與 `.option-menu-action`：在终端里操作（找那一輪時也有）。
                  Container(height: px, margin: EdgeInsets.fromLTRB(6 * px, 4 * px, 6 * px, 4 * px), color: c.border),
                  _Action(label: '在终端里操作', icon: TapIcon.squareTerminal, onTap: widget.onTerminal),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一項一行的高（觸控 40px、滑鼠 30 CSS 像素）。
double _hitOf(BuildContext context) => UiScale.touchOf(context) ? 40 : 30 * desktopPx;

/// 選單放在哪（照 logic/anchor_place.dart 的 anchorPlace，離邊 8、離按鈕 6、上方放不下而下方比較寬才往下，高度放不下時
/// 裡面捲動，最少 120；上下讓開系統的安全區域與軟鍵盤）：先照內容量出要多高，再決定放上方或下方、要不要矮一點。
class _Anchored extends SingleChildRenderObjectWidget {
  const _Anchored({required this.anchor, required this.px, required this.safe, this.viewInsetsBottom = 0, super.child});

  final Rect anchor;
  final double px;
  final EdgeInsets safe;
  final double viewInsetsBottom;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderAnchored(anchor, px, safe, viewInsetsBottom);

  @override
  void updateRenderObject(BuildContext context, _RenderAnchored renderObject) => renderObject
    ..anchor = anchor
    ..px = px
    ..safe = safe
    ..viewInsetsBottom = viewInsetsBottom;
}

class _RenderAnchored extends RenderShiftedBox {
  _RenderAnchored(this._anchor, this._px, this._safe, this._viewInsetsBottom) : super(null);

  Rect _anchor;
  set anchor(Rect value) {
    if (value == _anchor) return;
    _anchor = value;
    markNeedsLayout();
  }

  double _px;
  set px(double value) {
    if (value == _px) return;
    _px = value;
    markNeedsLayout();
  }

  EdgeInsets _safe;
  set safe(EdgeInsets value) {
    if (value == _safe) return;
    _safe = value;
    markNeedsLayout();
  }

  double _viewInsetsBottom;
  set viewInsetsBottom(double value) {
    if (value == _viewInsetsBottom) return;
    _viewInsetsBottom = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    size = constraints.biggest;
    final child = this.child;
    if (child == null) return;
    final margin = 8 * _px;
    final gap = 6 * _px;
    final bottomInset = math.max(_safe.bottom, _viewInsetsBottom);
    final above = _anchor.top - gap - margin - _safe.top;
    final below = size.height - bottomInset - _anchor.bottom - gap - margin;
    final loose = BoxConstraints(maxWidth: size.width);
    child.layout(loose, parentUsesSize: true);
    final natural = child.size.height;
    final down = above < math.min(natural, 240 * _px) && below > above;
    final maxAllowed = math.max(120 * _px, down ? below : above);
    final totalRoom = math.max(120 * _px, size.height - _safe.top - bottomInset - margin * 2);
    final height = math.min(natural, math.min(totalRoom, maxAllowed));
    if (height < natural) child.layout(loose.copyWith(maxHeight: height), parentUsesSize: true);
    final maxLeft = math.max(margin, size.width - child.size.width - margin);
    final left = _anchor.left.clamp(margin, maxLeft).toDouble();
    final rawTop = down ? _anchor.bottom + gap : _anchor.top - gap - child.size.height;
    final minTop = _safe.top + margin;
    final maxTop = math.max(minTop, size.height - bottomInset - margin - child.size.height);
    final top = rawTop.clamp(minTop, maxTop).toDouble();
    (child.parentData! as BoxParentData).offset = Offset(left, top);
  }
}

/// 動作列（`.option-menu-action`）：15 的圖示（淡色）、隔 10、13 的字（--fg-2，滑過、用鍵盤移到時變深），跟一項一樣高。
class _Action extends StatefulWidget {
  const _Action({required this.label, required this.icon, required this.onTap});

  final String label;
  final TapIcon icon;
  final VoidCallback onTap;

  @override
  State<_Action> createState() => _ActionState();
}

class _ActionState extends State<_Action> {
  var _over = false;
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    return MenuItemFocus(
      onTap: widget.onTap,
      builder: (focused) {
        final lit = focused || (!touch && _over);
        return Semantics(
          button: true,
          label: widget.label,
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
              child: Container(
                constraints: BoxConstraints(minHeight: _hitOf(context)),
                padding: EdgeInsets.symmetric(horizontal: 10 * px),
                decoration: BoxDecoration(
                  color: _down
                      ? c.fg.withValues(alpha: 0.09)
                      : lit
                      ? c.muted
                      : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * px),
                ),
                child: Row(
                  children: [
                    TapIconView(widget.icon, size: 15 * px, color: c.mutedFg),
                    SizedBox(width: 10 * px),
                    Flexible(
                      child: Text(
                        widget.label,
                        style: TapText.sans(_u(13), height: _u(13) * 1.5, color: lit ? c.fg : c.fg2),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 一項（`.option-menu-item`，一行）：名稱 13.5、500；CLI 標了預設的後面一個「默认」；目前使用的右邊打勾；正在替你選的
/// 那一項轉圈、其他的淡一點（`:disabled`）。滑過、用鍵盤移到時淡灰底，按下時再深一點。
class _Item extends StatefulWidget {
  const _Item({
    required this.label,
    required this.isDefault,
    required this.current,
    required this.busy,
    required this.dimmed,
    required this.onTap,
    this.danger = false,
  });

  final String label;
  final bool isDefault;
  final bool current;
  final bool busy;
  final bool dimmed;
  final bool danger;
  final VoidCallback? onTap;

  @override
  State<_Item> createState() => _ItemState();
}

class _ItemState extends State<_Item> {
  var _over = false;
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final enabled = widget.onTap != null;
    final name = TapText.sans(
      _u(13.5),
      height: _u(13.5) * 1.35,
      weight: widget.danger ? FontWeight.w600 : FontWeight.w500,
      color: widget.danger ? c.destructive : c.fg,
    );
    final row = MenuItemFocus(
      enabled: enabled,
      onTap: widget.onTap,
      builder: (focused) => Semantics(
        button: true,
        enabled: enabled,
        selected: widget.current,
        label: widget.label,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.progress,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: _hitOf(context)),
              padding: EdgeInsets.fromLTRB(10 * px, 0, 36 * px, 0),
              decoration: BoxDecoration(
                color: widget.danger
                    ? mix(c.destructive, _down ? 0.18 : 0.11, c.panelBg)
                    : _down
                    ? c.fg.withValues(alpha: 0.09)
                    : enabled && (focused || (!touch && _over))
                    ? c.muted
                    : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * px),
              ),
              alignment: Alignment.centerLeft,
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.centerLeft,
                children: [
                  Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(text: widget.label),
                        // `.option-menu-tag`：「默认」。
                        if (widget.isDefault) ...[
                          WidgetSpan(child: SizedBox(width: 7 * px)),
                          WidgetSpan(
                            alignment: PlaceholderAlignment.middle,
                            child: Container(
                              padding: EdgeInsets.symmetric(horizontal: 6 * px),
                              decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(5 * px)),
                              child: Text(
                                '默认',
                                style: TapText.sans(
                                  _u(11),
                                  height: _u(11) * 1.5,
                                  weight: FontWeight.w500,
                                  color: c.mutedFg,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: name,
                  ),
                  // 右邊 11（`.option-menu-check`）：轉圈或打勾。
                  if (widget.busy || widget.current)
                    Positioned(
                      right: -25 * px,
                      child: widget.busy
                          ? Spinner(size: 15 * px, color: c.brand)
                          : TapIconView(TapIcon.check, size: 15 * px, stroke: 2.25, color: c.brand),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return widget.dimmed ? Opacity(opacity: 0.55, child: row) : row;
  }
}
