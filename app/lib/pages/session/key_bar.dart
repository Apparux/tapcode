// 鍵帽列（web/src/KeyBar.tsx，styles.css 的 `.keybar`、`.keycap`）：手機缺少的實體按鍵，兩排各七個（Esc、⇧Tab、^C、/、
// ↑、PgUp、PgDn／Tab、Ctrl、Alt、←、↓、→、回车）。方向鍵與翻頁鍵按下即送出並支援長按連發（380 毫秒後每 70 毫秒一次）；
// ^C、Esc、回车等高風險鍵經手勢競技場於放開時觸發且位移超過 8px 即取消，防止上滑誤觸；Ctrl、Alt 是只作用於下一個鍵的黏滯鍵
// （按下的樣子：淡品牌底）。不搶輸入框或終端的焦點，鍵盤不會收起。送什麼見 logic/keys.dart。
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../logic/keys.dart';
import '../../theme/theme.dart';
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';

/// 容易誤觸中斷或送出的鍵：改由手勢競技場在放開時觸發，位移超過 [_safeCancelDistance] 立即取消。
const _safeOnUpKeys = {KeyId.interrupt, KeyId.esc, KeyId.enter};

/// 方向鍵與翻頁鍵保留長按連發。
const _repeatableKeys = {...repeating, KeyId.pageup, KeyId.pagedown};

const _safeCancelDistance = 8.0;

class KeyBar extends StatefulWidget {
  const KeyBar({
    super.key,
    required this.disabled,
    required this.modifiers,
    required this.onModifiers,
    required this.onKey,
  });

  final bool disabled;
  final Modifiers modifiers;
  final ValueChanged<Modifiers> onModifiers;
  final ValueChanged<KeyId> onKey;

  @override
  State<KeyBar> createState() => _KeyBarState();
}

class _KeyBarState extends State<KeyBar> {
  Timer? _delay;
  Timer? _every;

  /// 按著的那一顆（按下的樣子）。
  KeyId? _down;

  @override
  void didUpdateWidget(KeyBar old) {
    super.didUpdateWidget(old);
    if (widget.disabled) _stop();
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  void _stop() {
    _delay?.cancel();
    _every?.cancel();
    _delay = _every = null;
  }

  void _press(KeyId id) {
    if (widget.disabled) return;
    HapticFeedback.selectionClick();
    if (id == KeyId.ctrl || id == KeyId.alt) {
      final modifiers = widget.modifiers;
      widget.onModifiers(
        id == KeyId.ctrl ? (ctrl: !modifiers.ctrl, alt: modifiers.alt) : (ctrl: modifiers.ctrl, alt: !modifiers.alt),
      );
      return;
    }
    widget.onKey(id);
  }

  void _pointerDown(KeyId id) {
    if (widget.disabled) return;
    setState(() => _down = id);
    _press(id);
    if (_repeatableKeys.contains(id)) {
      _stop();
      _delay = Timer(const Duration(milliseconds: 380), () {
        _every = Timer.periodic(const Duration(milliseconds: 70), (_) {
          if (!widget.disabled) widget.onKey(id);
        });
      });
    }
  }

  void _holdVisual(KeyId id) {
    if (widget.disabled) return;
    if (_down != id) setState(() => _down = id);
  }

  void _pointerUp() {
    _stop();
    if (_down != null) setState(() => _down = null);
  }

  @override
  Widget build(BuildContext context) {
    final mobile = UiScale.mobileOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    // 手機：列與列、鍵與鍵之間 4，圓角 7；其餘 6、8。手機右側另讓出 22px（加外層 6px 共 28px）避開右緣側滑熱區。
    final gap = (mobile ? 4 : 6) * px;
    // 點鍵帽不讓輸入框失去焦點（網頁版點輸入框以外的地方會收起鍵盤）。
    return TextFieldTapRegion(
      child: Padding(
        padding: EdgeInsets.only(right: mobile ? 22 : 0),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 640 * px),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: gap,
            children: [
              for (final row in keyRows)
                Row(
                  spacing: gap,
                  children: [
                    for (final id in row)
                      Expanded(
                        child: _Keycap(
                          id: id,
                          safeOnUp: _safeOnUpKeys.contains(id),
                          latched:
                              (id == KeyId.ctrl && widget.modifiers.ctrl) || (id == KeyId.alt && widget.modifiers.alt),
                          down: _down == id,
                          disabled: widget.disabled,
                          onDown: () => _pointerDown(id),
                          onHoldVisual: () => _holdVisual(id),
                          onUp: _pointerUp,
                          onTap: () => _press(id),
                        ),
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

/// 一顆鍵帽（`.keycap`）：等寬字的名稱或圖示；按著時淡灰底、深一點的框（`:active`），滑鼠移上去框變深。
class _Keycap extends StatefulWidget {
  const _Keycap({
    required this.id,
    required this.safeOnUp,
    required this.latched,
    required this.down,
    required this.disabled,
    required this.onDown,
    required this.onHoldVisual,
    required this.onUp,
    required this.onTap,
  });

  final KeyId id;
  final bool safeOnUp;
  final bool latched;
  final bool down;
  final bool disabled;
  final VoidCallback onDown;
  final VoidCallback onHoldVisual;
  final VoidCallback onUp;

  /// 無障礙的點按，或高風險鍵經手勢競技場確認後的放開觸發。
  final VoidCallback onTap;

  @override
  State<_Keycap> createState() => _KeycapState();
}

class _KeycapState extends State<_Keycap> {
  var _over = false;
  Offset? _downAt;
  var _cancelled = false;

  void _cancelSafe() {
    _downAt = null;
    _cancelled = true;
    widget.onUp();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final mobile = UiScale.mobileOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final id = widget.id;
    final active = widget.down && !widget.disabled;
    final hover = _over && !touch && !widget.disabled;
    final color = widget.latched
        ? c.brand
        : active || hover
        ? c.fg
        : id == KeyId.enter
        ? c.brand
        : c.fg2;
    final border = widget.latched
        ? c.brand.withValues(alpha: 0.55)
        : active || hover
        ? c.borderStrong
        : c.border;
    final background = widget.latched
        ? c.brandSoft
        : active
        ? c.muted
        : c.panelBg;
    // 字：手機 12、其餘 12.5（介面縮放），等寬字。
    final font = TapText.mono(mobile ? 11.1429 : 11.6071, color: color);
    Widget icon(TapIcon value, double size) => TapIconView(value, size: size, color: color);
    final Widget label = switch (id) {
      KeyId.esc => Text('Esc', style: font),
      KeyId.backtab => Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 2,
        children: [
          icon(TapIcon.arrowBigUp, 13),
          Text('Tab', style: font),
        ],
      ),
      KeyId.interrupt => Text('^C', style: font),
      KeyId.slash => Text('/', style: font),
      KeyId.pageup => Text('PgUp', style: font),
      KeyId.pagedown => Text('PgDn', style: font),
      KeyId.tab => Text('Tab', style: font),
      KeyId.ctrl => Text('Ctrl', style: font),
      KeyId.alt => Text('Alt', style: font),
      KeyId.up => icon(TapIcon.arrowUp, 16),
      KeyId.down => icon(TapIcon.arrowDown, 16),
      KeyId.left => icon(TapIcon.arrowLeft, 16),
      KeyId.right => icon(TapIcon.arrowRight, 16),
      KeyId.enter => icon(TapIcon.cornerDownLeft, 16),
    };
    final modifier = id == KeyId.ctrl || id == KeyId.alt;
    final cap = Opacity(
      opacity: widget.disabled ? 0.4 : 1,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 100),
        height: touch ? 37.0 : 30 * 13 / 14,
        decoration: BoxDecoration(
          color: background,
          border: Border.all(color: border, width: px),
          borderRadius: BorderRadius.circular(mobile ? TapSizes.radiusSm * 7 / 8 : TapSizes.radiusSm),
        ),
        alignment: Alignment.center,
        child: label,
      ),
    );
    final Widget interactive;
    if (widget.safeOnUp) {
      // 高風險鍵（^C / Esc / 回车）：進手勢競技場且追蹤位移，上滑或超過 8px 立即取消。
      interactive = Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) {
          if (widget.disabled) return;
          if (event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryMouseButton) return;
          _downAt = event.position;
          _cancelled = false;
        },
        onPointerMove: (event) {
          final start = _downAt;
          if (start == null || _cancelled) return;
          if ((event.position - start).distance > _safeCancelDistance) {
            _cancelSafe();
          }
        },
        onPointerCancel: (_) => _cancelSafe(),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) {
            if (widget.disabled || _cancelled) return;
            widget.onHoldVisual();
          },
          onTapUp: (_) {
            final cancelled = _cancelled;
            _downAt = null;
            _cancelled = false;
            widget.onUp();
            if (!widget.disabled && !cancelled) widget.onTap();
          },
          onTapCancel: _cancelSafe,
          child: cap,
        ),
      );
    } else {
      // 方向鍵、翻頁與修飾鍵：按下即送出並支援長按連發，不移動焦點。
      interactive = Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) {
          if (event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryMouseButton) return;
          widget.onDown();
        },
        onPointerUp: (_) => widget.onUp(),
        onPointerCancel: (_) => widget.onUp(),
        child: cap,
      );
    }
    return Semantics(
      container: true,
      button: true,
      enabled: !widget.disabled,
      toggled: modifier ? widget.latched : null,
      label: keyNames[id],
      excludeSemantics: true,
      onTap: widget.disabled ? null : widget.onTap,
      child: MouseRegion(
        cursor: widget.disabled ? SystemMouseCursors.basic : SystemMouseCursors.click,
        onEnter: (_) => setState(() => _over = true),
        onExit: (_) {
          setState(() => _over = false);
          if (widget.safeOnUp) {
            _cancelSafe();
          } else {
            widget.onUp();
          }
        },
        child: interactive,
      ),
    );
  }
}
