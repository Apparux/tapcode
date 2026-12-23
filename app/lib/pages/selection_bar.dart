// 選了多個會話之後的動作列（會話欄底部）與勾選框。對應 web/src/SelectionBar.tsx 與 styles.css 的 .selection-bar、
// .selection-head、.selection-actions、.selection-action、.selection-confirm、.selection-error、.select-box：
// - 上面一行「已选 N 个」（沒選時「选择会话」，處理中「正在删除 N 个…」），右邊「全选」（都選了時「全不选」）、「取消」。
// - 下面一排動作，平分寬度；會結束進程或刪除的排在最後、跟其他的隔開（中間一條細線，不標紅），點了先在原地換成一段
//   確認（說清楚會結束幾個、刪掉幾個），確認鍵出現後 0.6 秒內按不下去；處理中整排停用，部分失敗時說明哪些沒做成。
// 數字照網頁端量的（app/tool/spec/measure.mjs 的 servers 情境，SELECT、PICK、ACTION）。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../logic/selection.dart';
import '../logic/session_list.dart';
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/float_portal.dart' show RouteBackScope;
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/ui_scale.dart';

/// 勾選框的樣子（會話列、資料夾、「已结束」那一列共用；可點的是外層的整列或按鈕）：15 見方、圓角 4，沒選時淡灰框，
/// 選了（或選了一些）是品牌色底加白色的勾（橫線）。
class SelectBox extends StatelessWidget {
  const SelectBox(this.state, {super.key});

  final Check state;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final on = state != Check.off;
    return AnimatedContainer(
      duration: TapMotion.fast,
      width: 15 * 13 / 14,
      height: 15 * 13 / 14,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: on ? c.brandFill : c.panelBg,
        border: Border.all(color: on ? c.brandFill : c.mutedFg.withValues(alpha: 0.55), width: 1.5 * px),
        borderRadius: BorderRadius.circular(4 * 13 / 14),
      ),
      child: switch (state) {
        Check.on => TapIconView(TapIcon.check, size: 11 * px, stroke: 3, color: c.brandFg),
        Check.mixed => TapIconView(TapIcon.minus, size: 11 * px, stroke: 3, color: c.brandFg),
        Check.off => null,
      },
    );
  }
}

/// 隔開危險動作的那條細線（測試量它的位置與透明度）。
const apartLineKey = ValueKey<String>('selection-apart-line');

/// 動作的圖示（網頁端 Sidebar.tsx 的 barItems 各給一個）。
TapIcon _iconOf(BatchAction action) => switch (action) {
  BatchAction.pin || BatchAction.unpin => TapIcon.pin,
  BatchAction.restore => TapIcon.rotateCcw,
  BatchAction.hide => TapIcon.eyeOff,
  // 「已隐藏的会话」的取消隱藏（HiddenSessions.tsx 的 Eye）。
  BatchAction.unhide => TapIcon.eye,
  BatchAction.terminate => TapIcon.power,
  BatchAction.delete => TapIcon.trash2,
};

class SelectionBar extends StatefulWidget {
  const SelectionBar({
    super.key,
    required this.count,
    required this.everything,
    required this.onAll,
    this.onCancel,
    required this.items,
    required this.run,
    required this.onDone,
    this.onConfirming,
    this.padding,
    this.unreadCount = 0,
    this.onMarkRead,
  });

  /// 外面的留白：會話欄底部是左右 10、上 6、下 10；「已隐藏的会话」是左右 20、上 8、下 14（`.hidden-foot .selection-bar`）。
  final EdgeInsets? padding;

  /// 已選中會話裡未讀的數量；大於 0 且提供 [onMarkRead] 時顯示「标为已读」。
  final int unreadCount;

  /// 將已選中的未讀會話標為已讀。
  final Future<void> Function()? onMarkRead;

  /// 選了幾個（每段工作算一個）。
  final int count;

  /// 能選的都選了：「全选」換成「全不选」。
  final bool everything;
  final VoidCallback onAll;

  /// 離開選擇；沒有時（「已隐藏」清單一直可以選）不顯示「取消」。
  final VoidCallback? onCancel;
  final List<BarItem> items;
  final Future<BatchResult> Function(BatchAction action, List<String> ids) run;

  /// 處理完了；部分失敗時錯誤留在動作列上，由呼叫端把失敗的那幾個留著選中。
  final void Function(BatchAction action, BatchResult result) onDone;

  /// 換成確認、收起確認時（會話欄照它決定 Esc 給誰：確認打開時 Esc 先收起確認）。
  final ValueChanged<bool>? onConfirming;

  @override
  State<SelectionBar> createState() => _SelectionBarState();
}

class _SelectionBarState extends State<SelectionBar> with SingleTickerProviderStateMixin {
  BatchAction? _confirming;
  BatchAction? _busy;
  var _markingRead = false;

  /// 上一次沒做成的說明：留到下一次動作，改選失敗的那幾個時也看得到。
  var _error = '';

  // rise-in：TapMotion.normal，從下面 6 淡入。
  late final _enter = AnimationController(vsync: this, duration: TapMotion.normal)..forward();

  BarItem? get _pending =>
      _confirming == null ? null : widget.items.where((item) => item.action == _confirming).firstOrNull;

  @override
  void didUpdateWidget(SelectionBar old) {
    super.didUpdateWidget(old);
    // 確認裡的數字跟著選擇即時更新；什麼都沒選了（或那一項不在了）就收起確認。
    if (_confirming != null && (widget.count == 0 || _pending == null)) _confirm(null);
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_escape);
    _enter.dispose();
    super.dispose();
  }

  void _confirm(BatchAction? action) {
    if (_confirming == action) return;
    final was = _confirming != null;
    setState(() => _confirming = action);
    // 確認打開時 Esc 先收起確認（不離開選擇、不關抽屜）：打開、收起時各登記、拿掉一次。
    if (action != null && !was) {
      FocusManager.instance.addEarlyKeyEventHandler(_escape);
    } else if (action == null && was) {
      FocusManager.instance.removeEarlyKeyEventHandler(_escape);
    }
    widget.onConfirming?.call(action != null);
  }

  /// 這一顆按得下（`disabled={!count || !item.ids.length || !!busy}` 的反面）。
  bool _enabled(BarItem item) => widget.count > 0 && item.ids.isNotEmpty && _busy == null && !_markingRead;

  Future<void> _markRead() async {
    final handler = widget.onMarkRead;
    if (handler == null || _busy != null || _markingRead || widget.unreadCount <= 0) return;
    setState(() {
      _markingRead = true;
      _error = '';
    });
    try {
      await handler();
    } catch (error) {
      if (!mounted) return;
      final message = '$error';
      setState(() => _error = message.isNotEmpty ? message : '标为已读失败，请重试');
    } finally {
      if (mounted) setState(() => _markingRead = false);
    }
  }

  KeyEventResult _escape(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) return KeyEventResult.ignored;
    if (_busy == null) _confirm(null);
    return KeyEventResult.handled;
  }

  Future<void> _start(BarItem item) async {
    if (item.confirm != null && _confirming != item.action) {
      _confirm(item.action);
      setState(() => _error = '');
      return;
    }
    setState(() {
      _busy = item.action;
      _error = '';
    });
    try {
      final result = await widget.run(item.action, item.ids);
      if (!mounted) return;
      _confirm(null);
      setState(() => _error = failureText(item.action, result));
      widget.onDone(item.action, result);
    } catch (error) {
      if (!mounted) return;
      final message = '$error';
      setState(() => _error = message.isNotEmpty ? message : '操作失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final pending = _pending;
    final confirm = pending?.confirm;
    final busy = _busy;
    final head = Container(
      // 平常是「全选」「取消」撐高（觸控 34、滑鼠 32）；換成確認時照 calc(30 * var(--u))。
      constraints: BoxConstraints(minHeight: confirm != null ? 30 * 13 / 14 : (touch ? 34 * 13 / 14 : 32 * desktopPx)),
      child: Row(
        spacing: 2 * px,
        children: [
          Expanded(
            child: Semantics(
              liveRegion: true,
              child: Padding(
                padding: EdgeInsets.only(left: 2 * px),
                child: Text(
                  selectionTitle(widget.count, busy),
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.clip,
                  style: TapText.sans(
                    12.0714,
                    height: 18.1071,
                    weight: FontWeight.w600,
                    color: c.fg,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
            ),
          ),
          if (confirm == null)
            // 最後一顆的右外距是 −4（字跟下面最右邊那顆動作的右緣對齊）：兩顆一起往右移 4。
            Transform.translate(
              offset: Offset(widget.onCancel != null ? 4 * px : 0, 0),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 2 * px,
                children: [
                  _HeadButton(
                    label: widget.everything ? '全不选' : '全选',
                    onTap: busy != null || _markingRead ? null : widget.onAll,
                  ),
                  if (widget.onCancel != null)
                    _HeadButton(label: '取消', onTap: busy != null || _markingRead ? null : widget.onCancel),
                ],
              ),
            ),
        ],
      ),
    );
    final Widget body;
    if (pending != null && confirm != null) {
      body = _Confirm(
        text: confirm.text,
        action: confirm.action,
        armKey: pending.action,
        busy: busy != null,
        onCancel: busy != null ? null : () => _confirm(null),
        onConfirm: () => _start(pending),
      );
    } else {
      final actionsRow = LayoutBuilder(
        builder: (context, box) {
          final stacked = touch && widget.items.length >= 4;
          // 會話欄拉得很窄時只留字（@container selection (max-width: 250px)：量的是動作列的內容寬）；手機縱向雙層一定顯示圖示。
          final icons = stacked || box.maxWidth > 250 * px;
          final barHeight = stacked ? 47.0 : (touch ? 40 : 32) * 13 / 14;
          return Row(
            children: [
              for (final (index, entry) in barOrder(widget.items).indexed) ...[
                // 跟前面隔開的那一顆多空 6（共 12）。細線是那一顆的 `::before`：照它的內框（框線 1 裡面）往左 7、上下各縮 7，
                // 所以離前一顆 6、離它 5，上下各離按鈕的外緣 8；那一顆停用時跟著淡到 0.45。
                if (entry.apart) ...[
                  SizedBox(width: (stacked ? 4 : 6) * px),
                  Opacity(
                    key: apartLineKey,
                    opacity: _enabled(entry.item) ? 1 : 0.45,
                    child: Container(
                      width: px,
                      height: barHeight,
                      padding: EdgeInsets.symmetric(vertical: 8 * px),
                      child: ColoredBox(color: c.border),
                    ),
                  ),
                  SizedBox(width: (stacked ? 4 : 5) * px),
                ] else if (index > 0)
                  SizedBox(width: (stacked ? 4 : 6) * px),
                Expanded(
                  child: _Action(
                    item: entry.item,
                    icon: busy == entry.item.action ? null : _iconOf(entry.item.action),
                    spinning: busy == entry.item.action,
                    showIcon: icons,
                    stacked: stacked,
                    enabled: _enabled(entry.item),
                    onTap: () => _start(entry.item),
                  ),
                ),
              ],
            ],
          );
        },
      );
      body = widget.unreadCount > 0 && widget.onMarkRead != null
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * px,
              children: [
                _MarkReadButton(
                  unreadCount: widget.unreadCount,
                  busy: _markingRead,
                  enabled: busy == null && !_markingRead,
                  onTap: _markRead,
                ),
                actionsRow,
              ],
            )
          : actionsRow;
    }
    // 網頁端整排是「选中的会话」的工具列；這裡不在外層掛名稱：有名稱的容器在 iOS 上會被當成一個元素，裡面的按鈕就點不到、
    // 念不到（ui/drawer.dart 也是這樣）。
    return RouteBackScope(
      active: _confirming != null,
      onPop: () {
        if (_busy == null) _confirm(null);
      },
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        child: FadeTransition(
          opacity: CurvedAnimation(parent: _enter, curve: tapEase),
          child: AnimatedBuilder(
            animation: _enter,
            builder: (context, child) =>
                Transform.translate(offset: Offset(0, 6 * (1 - tapEase.transform(_enter.value))), child: child),
            child: Container(
              padding: widget.padding ?? EdgeInsets.fromLTRB(10 * px, 6 * px, 10 * px, 10 * px),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: px),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6 * px,
                children: [
                  head,
                  body,
                  if (_error.isNotEmpty)
                    Semantics(
                      liveRegion: true,
                      child: Padding(
                        padding: EdgeInsets.symmetric(horizontal: 2 * px),
                        child: Text(_error, style: TapText.sans(11.1429, height: 16.7143, color: c.destructive)),
                      ),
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

/// 「全选」「取消」（`.selection-head .text-button`）：主色的字，左右 7，按著時淡底。
class _HeadButton extends StatefulWidget {
  const _HeadButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  State<_HeadButton> createState() => _HeadButtonState();
}

class _HeadButtonState extends State<_HeadButton> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final enabled = widget.onTap != null;
    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      label: widget.label,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: widget.onTap,
          child: Container(
            height: touch ? 34 * 13 / 14 : 32 * desktopPx,
            padding: EdgeInsets.symmetric(horizontal: 7 * px),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: _down ? c.brandSoft : null,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * px),
            ),
            child: Text(
              widget.label,
              style: TapText.sans(
                12.0714,
                height: 18.1071,
                weight: FontWeight.w500,
                letterSpacing: noSpacing,
                color: c.brand,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一顆動作（`.selection-action`）：框、白底，圖示加字置中；按下的（選的都已置頂）是品牌色的淡底與框；停用時淡到 0.45。
class _Action extends StatefulWidget {
  const _Action({
    required this.item,
    required this.icon,
    required this.spinning,
    required this.showIcon,
    this.stacked = false,
    required this.enabled,
    required this.onTap,
  });

  final BarItem item;
  final TapIcon? icon;
  final bool spinning;
  final bool showIcon;
  final bool stacked;
  final bool enabled;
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
    final item = widget.item;
    final pressed = item.pressed;
    final hot = widget.enabled && (_down || (!touch && _over));
    final background = pressed ? (hot ? c.brand.withValues(alpha: 0.14) : c.brandSoft) : (hot ? c.muted : c.panelBg);
    final iconColor = pressed ? c.brand : c.mutedFg;
    final iconWidget = widget.spinning
        ? Spinner(size: (widget.stacked ? 15 : 14) * px, color: iconColor)
        : TapIconView(widget.icon!, size: (widget.stacked ? 15 : 14) * px, color: iconColor);
    return Semantics(
      container: true,
      button: true,
      enabled: widget.enabled,
      toggled: pressed ? true : null,
      // 名稱是按鈕上的字；完整的說明（「取消置顶」「接着原来的对话重新开（2 个）」）當提示念（網頁端的 title）。
      label: item.label,
      hint: item.title == item.label ? null : item.title,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _over = true),
        onExit: (_) => setState(() => _over = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: widget.enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: widget.enabled ? widget.onTap : null,
          child: Opacity(
            opacity: widget.enabled ? 1 : 0.45,
            child: AnimatedContainer(
              duration: TapMotion.fast,
              // 手機 >=4 顆按鈕改縱向圖示在上、字在下（47px），杜絕 5 鈕水平截斷。
              height: widget.stacked ? 47.0 : (touch ? 40 : 32) * 13 / 14,
              padding: EdgeInsets.symmetric(horizontal: (widget.stacked ? 2 : 4) * px),
              decoration: BoxDecoration(
                color: background,
                border: Border.all(color: pressed ? c.brand.withValues(alpha: 0.4) : c.border, width: px),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
              ),
              child: widget.stacked
                  ? Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      spacing: 2 * px,
                      children: [
                        if (widget.showIcon) iconWidget,
                        Text(
                          item.label,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(
                            10.4,
                            height: 14.0,
                            weight: FontWeight.w500,
                            letterSpacing: noSpacing,
                            color: pressed ? c.brand : c.fg,
                          ),
                        ),
                      ],
                    )
                  : Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      spacing: 5 * px,
                      children: [
                        if (widget.showIcon) iconWidget,
                        Flexible(
                          child: Text(
                            item.label,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(
                              11.6071,
                              height: 17.4107,
                              weight: FontWeight.w500,
                              letterSpacing: noSpacing,
                              color: pressed ? c.brand : c.fg,
                            ),
                          ),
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

/// 多選「标为已读」按鈕：已選中含未讀會話時顯示。
class _MarkReadButton extends StatefulWidget {
  const _MarkReadButton({required this.unreadCount, required this.busy, required this.enabled, required this.onTap});

  final int unreadCount;
  final bool busy;
  final bool enabled;
  final VoidCallback onTap;

  @override
  State<_MarkReadButton> createState() => _MarkReadButtonState();
}

class _MarkReadButtonState extends State<_MarkReadButton> {
  var _over = false;
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final hot = widget.enabled && (_down || (!touch && _over));
    final radius = TapSizes.radiusSm * px;
    return FocusTap(
      onTap: widget.enabled ? widget.onTap : null,
      enabled: widget.enabled,
      radius: radius,
      child: Semantics(
        container: true,
        button: true,
        enabled: widget.enabled,
        label: '标为已读',
        hint: '将 ${widget.unreadCount} 个未读会话标为已读',
        excludeSemantics: true,
        child: MouseRegion(
          cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: widget.enabled ? (_) => setState(() => _down = true) : null,
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.enabled ? widget.onTap : null,
            child: Opacity(
              opacity: widget.enabled ? 1 : 0.45,
              child: AnimatedContainer(
                duration: TapMotion.fast,
                height: (touch ? 36 : 30) * 13 / 14,
                padding: EdgeInsets.symmetric(horizontal: 8 * px),
                decoration: BoxDecoration(
                  color: hot ? c.muted : c.panelBg,
                  border: Border.all(color: c.border, width: px),
                  borderRadius: BorderRadius.circular(radius),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  spacing: 5 * px,
                  children: [
                    if (widget.busy)
                      Spinner(size: 14 * px, color: c.mutedFg)
                    else
                      TapIconView(TapIcon.checkCheck, size: 14 * px, color: c.mutedFg),
                    Text(
                      '标为已读',
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(
                        11.6071,
                        height: 17.4107,
                        weight: FontWeight.w500,
                        letterSpacing: noSpacing,
                        color: c.fg,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 確認（`.selection-confirm`）：一段說明，右下「取消」與危險確認鍵（剛出現的 0.6 秒按不下）；處理中確認鍵轉圈。
class _Confirm extends StatefulWidget {
  const _Confirm({
    required this.text,
    required this.action,
    required this.armKey,
    required this.busy,
    required this.onCancel,
    required this.onConfirm,
  });

  final String text;
  final String action;
  final Object armKey;
  final bool busy;
  final VoidCallback? onCancel;
  final VoidCallback onConfirm;

  @override
  State<_Confirm> createState() => _ConfirmState();
}

class _ConfirmState extends State<_Confirm> with SingleTickerProviderStateMixin {
  // fade-in：150ms 淡入。
  late final _fade = AnimationController(vsync: this, duration: TapMotion.fast)..forward();
  Timer? _armTimer;
  Object? _armedFor;

  bool get _armed => _armedFor != null && _armedFor == widget.armKey;

  @override
  void initState() {
    super.initState();
    _arm();
  }

  @override
  void didUpdateWidget(_Confirm old) {
    super.didUpdateWidget(old);
    if (old.armKey != widget.armKey) _arm();
  }

  void _arm() {
    _armTimer?.cancel();
    final key = widget.armKey;
    _armTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _armedFor = key);
    });
  }

  @override
  void dispose() {
    _armTimer?.cancel();
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    // `.button.is-small`：觸控 34、滑鼠 28。
    final height = touch ? 34.0 : 28 * desktopPx;
    return FadeTransition(
      opacity: CurvedAnimation(parent: _fade, curve: Curves.easeOut),
      // 網頁端是以確認鍵上的字為名的 alertdialog；外層不掛名稱（iOS 會把有名稱的容器當成一個元素），說明是即時念出的。
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: 12 * px, vertical: 10 * px),
          decoration: BoxDecoration(
            color: c.panelBg,
            border: Border.all(color: c.border, width: px),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(
                liveRegion: true,
                child: Text(widget.text, style: TapText.sans(11.6071, height: 18.5714, color: c.fg2)),
              ),
              SizedBox(height: 10 * px),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                spacing: 6 * px,
                children: [
                  TapButton(label: '取消', small: true, onPressed: widget.onCancel),
                  TapButton(
                    label: widget.action,
                    danger: true,
                    small: true,
                    height: height,
                    busy: widget.busy,
                    onPressed: _armed && !widget.busy ? widget.onConfirm : null,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
