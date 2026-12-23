// 提醒小卡（`.toast`）：畫面上方浮出來的一張卡，幾秒後自己收起。對應 web/src/App.tsx 的 toasts 與 styles.css 的
// .toasts、.toast（頁面的底色、邊框、圓角 12、浮起的陰影，出現時 menu-in 220 毫秒）。位置：手機版在頂部列下面、左右各留 8；
// 電腦版在右上角（上緣 58、右邊 16、寬 min(380, 寬 − 32)），右側欄並排時讓出它的寬（[ToastAvoid]）。位置、內距、框線、
// 圓角、圖示都是寫死的 CSS 像素，滑鼠操作時乘 desktopPx；字級跟著介面大小。卡片裡各項隔 10；右邊的文字按鈕高是 --hit，
// worktree 的提示最右邊還有「×」（web/src/WorktreeSheets.tsx）。網頁端沒有對應的提醒（App 自己的：「「…」尚未在应用中提供」、
// 「复制终端输出」的結果…）也照 worktree 的提示加「×」（`close: '关闭提示'`）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import '../ui/icon.dart';
import 'form.dart' show cssPx, hitOf;
import 'key_focus.dart';
import 'press_fill.dart';
import 'ui_scale.dart';

/// 電腦上並排的右側欄佔掉視窗右邊多寬：網頁端提醒照 `.main > .toasts` 的 `right: calc(16px + var(--insp-col))` 讓出
/// 並排的右側欄（浮在對話上面的不讓）。提醒在最上層的浮層裡量不到右側欄，由 [ToastAvoid] 量好填進來。
final _avoid = ValueNotifier<double>(0);
Object? _avoidOwner;

void _setAvoid(Object owner, double? width) {
  if (width != null) {
    _avoidOwner = owner;
    _avoid.value = width;
  } else if (_avoidOwner == owner) {
    _avoidOwner = null;
    _avoid.value = 0;
  }
}

/// 包住電腦上並排的右側欄：[active]（看得到的那個會話）時把它的寬交給提醒小卡，提醒排在它左邊；拿掉、換到別的會話時
/// 不再讓。拖動改寬也跟著（每次排版都量）。
class ToastAvoid extends SingleChildRenderObjectWidget {
  const ToastAvoid({super.key, required this.active, super.child});

  final bool active;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderToastAvoid(active);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) =>
      (renderObject as _RenderToastAvoid).active = active;
}

class _RenderToastAvoid extends RenderProxyBox {
  _RenderToastAvoid(this._active);

  bool _active;
  double? _reported;

  set active(bool value) {
    if (value == _active) return;
    _active = value;
    markNeedsLayout();
    // 換到別的會話時這一頁可能不再排版：先拿掉，看得到時排版會再填上。
    if (!value) _report(null);
  }

  @override
  void performLayout() {
    super.performLayout();
    _report(_active ? size.width : null);
  }

  @override
  void detach() {
    _report(null);
    super.detach();
  }

  /// 排版、拆樹的當下不能通知（提醒小卡會跟著重建）：等這一格畫完再交出去。
  void _report(double? width) {
    if (width == _reported) return;
    _reported = width;
    SchedulerBinding.instance.addPostFrameCallback((_) => _setAvoid(this, _reported));
  }
}

/// 浮出一張提醒：粗體一行，底下一行淡的說明。[success] 時圖示是綠色的勾（worktree 合併、同步、刪除成功，
/// `.worktree-toasts`）；[onTap] 是點擊整張提示卡時的動作（沒給時點了只收起提醒）；[action] 是右邊的一顆文字按鈕
/// （合併完接著「删除 worktree…」），點了先收起提醒；[close] 是最右邊「×」的名稱（worktree 的提示與 App 自己的提醒是
/// 「关闭提示」，`.icon-button.is-small`），沒給就不畫。
VoidCallback showToast(
  BuildContext context,
  String title, {
  String? note,
  Duration duration = const Duration(seconds: 4),
  bool success = false,
  VoidCallback? onTap,
  ({String label, VoidCallback run})? action,
  String? close,
  Key? toastKey,
}) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return () {};
  return showToastIn(
    overlay,
    title,
    note: note,
    duration: duration,
    success: success,
    onTap: onTap,
    action: action,
    close: close,
    toastKey: toastKey,
  );
}

/// 同 [showToast]，畫在先前取得的最上層 [overlay]：等請求回來的期間，發起的那一頁可能已被換掉（重建成新的一份），
/// 提醒照樣畫出來。[overlay] 已經不在畫面上時不畫。
VoidCallback showToastIn(
  OverlayState overlay,
  String title, {
  String? note,
  Duration duration = const Duration(seconds: 4),
  bool success = false,
  VoidCallback? onTap,
  ({String label, VoidCallback run})? action,
  String? close,
  Key? toastKey,
}) {
  if (!overlay.mounted) return () {};
  late OverlayEntry entry;
  var removed = false;
  void remove() {
    if (removed) return;
    removed = true;
    entry.remove();
  }

  entry = OverlayEntry(
    builder: (context) => _Toast(
      key: toastKey,
      title: title,
      note: note,
      onDone: remove,
      onTap: onTap,
      duration: duration,
      success: success,
      action: action,
      close: close,
    ),
  );
  overlay.insert(entry);
  return remove;
}

class _Toast extends StatefulWidget {
  const _Toast({
    super.key,
    required this.title,
    required this.note,
    required this.onDone,
    required this.duration,
    this.onTap,
    this.success = false,
    this.action,
    this.close,
  });

  final String title;
  final String? note;
  final bool success;
  final VoidCallback? onTap;
  final ({String label, VoidCallback run})? action;
  final String? close;
  final VoidCallback onDone;
  final Duration duration;

  @override
  State<_Toast> createState() => _ToastState();
}

class _ToastState extends State<_Toast> with SingleTickerProviderStateMixin {
  late final _in = AnimationController(vsync: this, duration: TapMotion.normal)..forward();
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _avoid.addListener(_avoidChanged);
    _timer = Timer(widget.duration, () async {
      if (!mounted) return;
      await _in.reverse();
      widget.onDone();
    });
  }

  void _avoidChanged() => setState(() {});

  @override
  void dispose() {
    _avoid.removeListener(_avoidChanged);
    _timer?.cancel();
    _in.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final media = MediaQuery.of(context);
    final top = media.padding.top;
    final curve = CurvedAnimation(parent: _in, curve: tapEase);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    // 並排的右側欄（`.main > .toasts` 的 --insp-col）：手機沒有並排。
    final inspector = mobile ? 0.0 : _avoid.value;
    return Positioned(
      // 手機上：頂部列下面，左右各留 8（styles.css 的 @media (max-width: 767px) .toasts）；電腦上：右上角（`.toasts` 的
      // top 58、right 16、width min(380px, 100% − 32px)），右側欄並排時再讓出它的寬。
      top: top + (mobile ? 56 : 58) * k,
      left: mobile ? 8 * k : null,
      right: (mobile ? 8 : 16) * k + inspector,
      width: mobile ? null : math.min(380 * k, media.size.width - 32 * k),
      child: FadeTransition(
        opacity: curve,
        child: AnimatedBuilder(
          animation: curve,
          builder: (context, child) => Transform.translate(
            offset: Offset(0, -4 * k * (1 - curve.value)),
            child: Transform.scale(scale: 0.97 + 0.03 * curve.value, child: child),
          ),
          child: Semantics(
            liveRegion: true,
            child: GestureDetector(
              onTap: () {
                widget.onDone();
                widget.onTap?.call();
              },
              child: Container(
                padding: EdgeInsets.fromLTRB(12 * k, 8 * k, 6 * k, 8 * k),
                decoration: BoxDecoration(
                  color: c.panelBg,
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
                  boxShadow: theme.shadows.shadowOverlay,
                ).withInset(theme.shadows.overlayInset),
                child: Row(
                  children: [
                    if (widget.success)
                      TapIconView(TapIcon.check, size: 16 * k, stroke: 2, color: c.success)
                    else
                      TapIconView(TapIcon.info, size: 16 * k, color: c.warning),
                    SizedBox(width: 10 * k),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.title,
                            style: TapText.sans(12.0714, weight: FontWeight.w600, color: c.fg),
                          ),
                          if (widget.note != null) Text(widget.note!, style: TapText.sans(11.1429, color: c.mutedFg)),
                        ],
                      ),
                    ),
                    // 卡片裡各項之間隔 10（`.toast` 的 gap）。
                    if (widget.action case final action?) ...[
                      SizedBox(width: 10 * k),
                      Semantics(
                        button: true,
                        container: true,
                        label: action.label,
                        excludeSemantics: true,
                        onTap: () {
                          widget.onDone();
                          action.run();
                        },
                        // 按著時品牌色薄染的底（`.text-button:active`）。
                        child: PressFill(
                          onTap: () {
                            widget.onDone();
                            action.run();
                          },
                          child: Container(
                            // `.text-button` 的 --hit：觸控 34×縮放（31.6），滑鼠 32 個 CSS 像素。
                            height: hitOf(context),
                            padding: EdgeInsets.symmetric(horizontal: 8 * k),
                            alignment: Alignment.center,
                            child: Text(
                              action.label,
                              style: TapText.sans(12.0714, weight: FontWeight.w500, color: c.brand),
                            ),
                          ),
                        ),
                      ),
                    ],
                    if (widget.close case final close?) ...[
                      SizedBox(width: 10 * k),
                      _CloseButton(label: close, onTap: widget.onDone),
                    ],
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

/// 最右邊的「×」（`.icon-button.is-small`）：26 見方、15 的圖示、淡灰色；按著（觸控也算）與滑鼠移上去時淡灰底、圖示變深
/// （`.icon-button:active`）。都是 CSS 像素，滑鼠操作時乘 desktopPx。點了直接收起（網頁端 setToast(null)，不等淡出）。
class _CloseButton extends StatefulWidget {
  const _CloseButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  State<_CloseButton> createState() => _CloseButtonState();
}

class _CloseButtonState extends State<_CloseButton> {
  var _over = false;
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lit = _down || (_over && !UiScale.touchOf(context));
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusXs * 6 / 5 * k,
      unit: k,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        label: widget.label,
        onTap: widget.onTap,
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
              width: 26 * k,
              height: 26 * k,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: lit ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * k),
              ),
              child: TapIconView(TapIcon.x, size: 15 * k, color: lit ? c.fg : c.mutedFg),
            ),
          ),
        ),
      ),
    );
  }
}
