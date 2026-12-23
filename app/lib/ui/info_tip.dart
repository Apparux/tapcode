// 小圓圈驚嘆號：補充說明平常收著，滑鼠移上去（手機上點擊）才顯示，移開（點別的地方）就收起。說明放在
// [InfoTipAnchor] 那一塊的正下方 2、跟它一樣寬，浮在下面的內容上（網頁端以最近一個 position 不是 static 的祖先為準，
// 額度小框裡是標題那一列）。對應 web/src/InfoTip.tsx 與 infoTip.css。
//
// 手機上點擊後停著，點別的地方才收起；再點一次「i」照樣開著（網頁端是 iOS 的 :hover 停在點過的那個元素上）。
// 滑鼠點擊不會停住：移開就收起，跟網頁端一樣。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import '../theme/theme_paint.dart';
import 'float_portal.dart';
import 'form.dart' show cssPx;
import 'icon.dart';
import 'theme_surface.dart';

/// 淡入淡出（`.info-tip-text` 的 opacity、visibility TapMotion.fast）。
Duration get _fadeTime => TapMotion.fast;

/// 說明以哪一塊為準：裡面的 [InfoTip] 打開時，說明畫在這一塊的正下方 2、跟它一樣寬。
class InfoTipAnchor extends StatefulWidget {
  const InfoTipAnchor({super.key, required this.child});

  final Widget child;

  @override
  State<InfoTipAnchor> createState() => _InfoTipAnchorState();
}

class _InfoTipAnchorState extends State<InfoTipAnchor> with SingleTickerProviderStateMixin {
  final _portal = FloatPortalController();
  late final _fade = AnimationController(vsync: this, duration: _fadeTime)
    ..addStatusListener((status) {
      // 淡出做完才拿掉（網頁端的 visibility 跟著 opacity 一起過場）。
      if (status == AnimationStatus.dismissed && _portal.isShowing) setState(_portal.hide);
    });
  var _text = '';

  /// 顯示這段說明；null 收起。
  void _show(String? text) {
    if (!mounted) return;
    final still = MediaQuery.disableAnimationsOf(context);
    if (text == null) {
      still ? _fade.value = 0 : _fade.reverse();
      return;
    }
    setState(() {
      _text = text;
      if (!_portal.isShowing) _portal.show();
    });
    still ? _fade.value = 1 : _fade.forward();
  }

  @override
  void dispose() {
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _InfoTipScope(
    anchor: this,
    child: FloatPortal.layoutBuilder(
      controller: _portal,
      onPop: () => _show(null),
      overlayChildBuilder: _tip,
      child: widget.child,
    ),
  );

  Widget _tip(BuildContext context, OverlayChildLayoutInfo info) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    // 間隔、內距、框線、圓角是網頁端寫死的 CSS 像素（電腦上乘 desktopPx）；字級跟著介面大小。
    final k = cssPx(context);
    return Positioned(
      left: anchor.left,
      top: anchor.bottom + 2 * k,
      width: anchor.width,
      // 說明本身點不到（pointer-events: none）：點在說明上等於點在底下的內容上（小框不會因此收起）。
      child: IgnorePointer(
        child: FadeTransition(
          opacity: _fade,
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
            // 底照 --panel-bg（主題包可以是漸層、圖檔或半透明；`.info-tip-text` 沒有毛玻璃）。
            decoration: surfaceDecoration(
              context,
              paint: ThemePaints.of(context).panel,
              color: c.panelBg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              boxShadow: theme.shadows.shadowFloat,
              inset: theme.shadows.floatInset,
            ),
            child: Text(_text, style: TapText.sans(11.1429, height: 17.2714, color: c.fg2)),
          ),
        ),
      ),
    );
  }
}

class _InfoTipScope extends InheritedWidget {
  const _InfoTipScope({required this.anchor, required super.child});

  final _InfoTipAnchorState anchor;

  @override
  bool updateShouldNotify(_InfoTipScope old) => old.anchor != anchor;
}

/// 「i」（`.info-tip-button`）：18×18 的圓，13 的 CircleAlert（都是 CSS 像素，電腦上乘 desktopPx），平常是說明灰，說明
/// 打開時是前景色。
/// `label` 是無障礙的名稱（網頁端的 aria-label），`text` 是說明。要放在 [InfoTipAnchor] 裡。
class InfoTip extends StatefulWidget {
  const InfoTip({super.key, required this.text, this.label = '说明'});

  final String label;
  final String text;

  @override
  State<InfoTip> createState() => _InfoTipState();
}

class _InfoTipState extends State<InfoTip> {
  /// 滑鼠在上面。
  var _hover = false;

  /// 手指點過：停著，點別的地方才收起。
  var _pinned = false;

  bool get _shown => _hover || _pinned;

  _InfoTipAnchorState? get _anchor => context.getInheritedWidgetOfExactType<_InfoTipScope>()?.anchor;

  void _set({bool? hover, bool? pinned}) {
    final before = _shown;
    setState(() {
      _hover = hover ?? _hover;
      _pinned = pinned ?? _pinned;
    });
    if (_shown != before) _anchor?._show(_shown ? widget.text : null);
  }

  @override
  void didUpdateWidget(InfoTip old) {
    super.didUpdateWidget(old);
    // 說明的字跟著資料變（花費那一句）：開著時換上新的。
    if (old.text != widget.text && _shown) _anchor?._show(widget.text);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return TapRegion(
      onTapOutside: (_) {
        if (_pinned) _set(pinned: false);
      },
      child: MouseRegion(
        cursor: SystemMouseCursors.help,
        onEnter: (event) {
          if (event.kind == PointerDeviceKind.mouse) _set(hover: true);
        },
        onExit: (_) => _set(hover: false),
        // 自己一個節點：不然名稱會跟旁邊標題的字併成一個（「Claude Code 额度\n额度的数据从哪来」）。
        child: Semantics(
          container: true,
          button: true,
          label: widget.label,
          onTap: () => _set(pinned: true),
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) {
              if (details.kind != PointerDeviceKind.mouse) _set(pinned: true);
            },
            child: SizedBox(
              width: 18 * k,
              height: 18 * k,
              child: Center(
                child: TweenAnimationBuilder<Color?>(
                  tween: ColorTween(end: _shown ? c.fg : c.mutedFg),
                  duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : _fadeTime,
                  builder: (context, color, _) =>
                      TapIconView(TapIcon.circleAlert, size: 13 * k, color: color ?? c.mutedFg),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
