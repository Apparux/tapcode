// 深色全螢幕（圖片標注、掃碼）共用的顏色與按鈕：跟看圖一樣不分主題。對應 web/src/markup.css 的 dialog.markup、
// .markup-plain、.markup-done、.markup-danger、.markup-error；網頁端寫死的 oklch 照 CSS 換成 sRGB。
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'form.dart' show cssPx;
import 'key_focus.dart';

/// 深色全螢幕：系統狀態列的時間、電量換成淺色字（跟看圖一樣，避免黑字畫在黑底上看不見）。
class DarkScreen extends StatelessWidget {
  const DarkScreen({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      AnnotatedRegion<SystemUiOverlayStyle>(value: systemOverlayStyle(dark: true), child: child);
}

/// 底：暖炭深色 `#141413`。
const darkBackdrop = Color(0xff141413);

/// 字：#fafafa。
const darkInk = Color(0xfffafafa);

/// 淡一點的字（`.markup-plain`）：rgb(255 255 255 / 0.86)。
const darkInkSoft = Color(0xdbffffff);

/// 「完成」的字：暖炭深字 `#141413`。
const darkDoneInk = Color(0xff141413);

/// 提示的紅底（`.markup-error`）：oklch(0.5 0.19 25 / 0.92)。
const darkErrorBg = Color(0xebb71824);

/// 「放弃」的紅底（`.markup-danger`）：oklch(0.58 0.2 25)。
const darkDanger = Color(0xffd73337);

/// 浮起的面（`.markup-confirm > div`、`.markup-type`）：暖炭面 `#1d1d1b`。
const darkSurface = Color(0xff1d1d1b);

/// 深色全螢幕上的文字按鈕（`.markup-plain`）：34 高、左右 14、膠囊形，淡白字；按著時底色淡白。
class PlainButton extends StatefulWidget {
  const PlainButton({super.key, required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  State<PlainButton> createState() => _PlainButtonState();
}

class _PlainButtonState extends State<PlainButton> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final enabled = widget.onTap != null;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusPill,
      unit: k,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: widget.label,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapUp: enabled ? (_) => setState(() => _down = false) : null,
          onTapCancel: enabled ? () => setState(() => _down = false) : null,
          onTap: widget.onTap,
          child: AnimatedOpacity(
            opacity: enabled ? 1 : 0.4,
            duration: TapMotion.fast,
            child: Container(
              height: 34 * k,
              padding: EdgeInsets.symmetric(horizontal: 14 * k),
              decoration: ShapeDecoration(
                color: _down ? const Color(0x17ffffff) : const Color(0x00ffffff),
                shape: pillShape,
              ),
              // 寬度照字（Container 給了 alignment 會撐滿外層）。
              child: Center(
                widthFactor: 1,
                child: Text(widget.label, style: TapText.sans(13, height: 19.5, color: darkInkSoft)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 深色全螢幕上的主要按鈕（`.markup-done`）：34 高、左右 14、膠囊形，白底深字、600；[icon] 在字前面隔 6。
class DoneButton extends StatelessWidget {
  const DoneButton({super.key, required this.label, required this.onTap, this.icon, this.busy = false});

  final String label;
  final VoidCallback? onTap;
  final Widget? icon;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final enabled = onTap != null;
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusPill,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedOpacity(
            opacity: enabled ? 1 : 0.4,
            duration: TapMotion.fast,
            child: Container(
              height: 34 * k,
              padding: EdgeInsets.symmetric(horizontal: 14 * k),
              decoration: ShapeDecoration(color: darkInk, shape: pillShape),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6 * k,
                children: [
                  ?icon,
                  Text(
                    label,
                    style: TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: darkDoneInk),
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

/// 深色全螢幕上的危險按鈕（`.markup-danger`）：34 高、左右 14、膠囊形，紅底白字、600。
class DangerPill extends StatelessWidget {
  const DangerPill({super.key, required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusPill,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            height: 34 * k,
            padding: EdgeInsets.symmetric(horizontal: 14 * k),
            decoration: ShapeDecoration(color: darkDanger, shape: pillShape),
            child: Center(
              widthFactor: 1,
              child: Text(
                label,
                style: TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: const Color(0xffffffff)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
