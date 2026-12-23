// 滑鼠停著時浮出的說明：網頁端元素的 `title`（瀏覽器在游標下面浮出系統的提示）。網頁端沒有對應的元件，提示是瀏覽器照系統的
// 樣子畫的，頁面上量不到；App 照瀏覽器的做法自己畫（先用在標籤列，見 pages/session_tabs.dart）：
// - 只給滑鼠：游標在元件裡停住 [titleTipDelay] 才浮出；還沒浮出之前移動就重新計時，浮出之後在同一個元件裡移動照樣留著、
//   不跟著移（跟瀏覽器一樣）。觸控沒有滑過，不浮出。
// - 位置：左緣對著游標、上緣在游標下面 [titleTipDrop]（游標的高）；右邊放不下往左移，下面放不下翻到游標上面，離視窗邊 8。
// - 移出元件、按下滑鼠的任一鍵、捲動滾輪、按鍵盤時收起；按過之後要移出再移進才會再浮出。
// - 樣子照 macOS 的系統提示：11 號的系統字（跟 NSFont.toolTipsFont 一樣）、浮起面的底、一圈細框、淡陰影、圓角 5，
//   左右 7、上下 3；最寬 300，放不下換行。
// 說明照舊也放在無障礙說明裡（元件自己的 hint），這一層不帶語意。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'ui_scale.dart';

/// 游標停住多久才浮出：照 macOS 系統預設（未設定 NSInitialToolTipDelay 時，NSToolTipManager 的
/// `_toolTipDelay` 為 1.5 秒，macos/Runner/MainFlutterWindow.swift
/// 的 tipStyle）。
const titleTipDelay = Duration(milliseconds: 1500);

/// 提示的上緣在游標下面多少（CSS 像素：滑鼠游標的高）。
const titleTipDrop = 20.0;

class TitleTip extends StatefulWidget {
  const TitleTip({super.key, required this.message, required this.child});

  /// 浮出的說明（網頁端的 `title`）；空的不浮出。
  final String message;
  final Widget child;

  @override
  State<TitleTip> createState() => _TitleTipState();
}

class _TitleTipState extends State<TitleTip> {
  final _portal = OverlayPortalController();
  Timer? _timer;

  /// 游標在這個元件裡的位置（元件自己的座標）：浮出時照它擺，浮出之後不再更新。
  Offset? _at;

  /// 按過滑鼠：移出元件之前不再浮出。
  var _pressed = false;
  var _keys = false;

  @override
  void didUpdateWidget(TitleTip old) {
    super.didUpdateWidget(old);
    if (widget.message.isEmpty && _portal.isShowing) _hide();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _listenKeys(false);
    super.dispose();
  }

  void _hover(PointerEvent event) {
    if (event.kind != PointerDeviceKind.mouse || _portal.isShowing) return;
    _at = event.localPosition;
    _timer?.cancel();
    if (_pressed || widget.message.isEmpty) return;
    _timer = Timer(titleTipDelay, _show);
  }

  void _show() {
    _timer = null;
    if (!mounted || _pressed || widget.message.isEmpty || _at == null) return;
    _listenKeys(true);
    setState(_portal.show);
  }

  void _hide() {
    _timer?.cancel();
    _timer = null;
    _listenKeys(false);
    if (_portal.isShowing && mounted) setState(_portal.hide);
  }

  void _listenKeys(bool on) {
    if (on == _keys) return;
    _keys = on;
    on ? HardwareKeyboard.instance.addHandler(_key) : HardwareKeyboard.instance.removeHandler(_key);
  }

  /// 按鍵盤收起（不攔下這個鍵）。HardwareKeyboard 分派時可以移除處理器（換成新的一份清單）。
  bool _key(KeyEvent event) {
    if (event is KeyDownEvent) _hide();
    return false;
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: _hover,
    onHover: _hover,
    onExit: (_) {
      _pressed = false;
      _at = null;
      _hide();
    },
    child: Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) {
        _pressed = true;
        _hide();
      },
      onPointerSignal: (_) => _hide(),
      child: OverlayPortal.overlayChildLayoutBuilder(
        controller: _portal,
        overlayChildBuilder: _layer,
        child: widget.child,
      ),
    ),
  );

  Widget _layer(BuildContext context, OverlayChildLayoutInfo info) {
    final at = _at;
    if (at == null || widget.message.isEmpty) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final point = MatrixUtils.transformPoint(info.childPaintTransform, at);
    return Positioned.fill(
      child: IgnorePointer(
        child: ExcludeSemantics(
          child: CustomSingleChildLayout(
            delegate: _TipPlace(point: point, drop: titleTipDrop * px, margin: 8 * px),
            child: Container(
              constraints: BoxConstraints(maxWidth: 300 * px),
              padding: EdgeInsets.symmetric(horizontal: 7 * px, vertical: 3 * px),
              decoration: BoxDecoration(
                color: c.panelBg,
                border: Border.all(color: c.border, width: px),
                borderRadius: BorderRadius.circular(5 * px),
                boxShadow: [BoxShadow(color: const Color(0x29000000), offset: Offset(0, 2 * px), blurRadius: 8 * px)],
              ),
              child: Text(
                widget.message,
                style: TapText.sans(11 * px, height: 14 * px, color: c.fg),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 提示擺在哪：左緣對著游標、上緣在游標下面 [drop]；右邊放不下往左移，下面放不下翻到游標上面，離邊 [margin]。
class _TipPlace extends SingleChildLayoutDelegate {
  _TipPlace({required this.point, required this.drop, required this.margin});

  final Offset point;
  final double drop;
  final double margin;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.loose(constraints.biggest).deflate(EdgeInsets.all(margin));

  @override
  Offset getPositionForChild(Size size, Size child) {
    final x = point.dx.clamp(margin, math.max(margin, size.width - margin - child.width)).toDouble();
    final below = point.dy + drop;
    final y = below + child.height <= size.height - margin ? below : math.max(margin, point.dy - margin - child.height);
    return Offset(x, y);
  }

  @override
  bool shouldRelayout(_TipPlace old) => old.point != point || old.drop != drop || old.margin != margin;
}
