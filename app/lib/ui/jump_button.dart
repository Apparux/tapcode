// 回到最新（`.jump-button`）：對話視圖與團隊頁時間線共用的浮動圓鈕。
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'icon.dart';
import 'key_focus.dart';
import 'theme_part.dart';

/// 回到最新（`.jump-button`）：[size] 見方的圓鈕（預設 34；對話在膠囊那一列裡 32）、17 的向下箭頭；出現時從下面浮上來
/// 一點，捲上去之後有新動態時右上角亮一個品牌色的點。都是固定的 CSS 像素，乘 [px]（滑鼠操作時是 desktopPx）。
class JumpButton extends StatelessWidget {
  const JumpButton({
    super.key,
    required this.shown,
    required this.unread,
    required this.onTap,
    this.size = 34,
    this.px = 1,
    this.label = '回到最新',
    this.unreadLabel = '回到最新（有新内容）',
  });

  final bool shown;
  final bool unread;
  final VoidCallback onTap;
  final double size;
  final double px;
  final String label;
  final String unreadLabel;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final shadows = TapTheme.of(context).shadows;
    return IgnorePointer(
      ignoring: !shown,
      child: AnimatedOpacity(
        duration: TapMotion.normal,
        curve: tapEase,
        opacity: shown ? 1 : 0,
        child: AnimatedSlide(
          duration: TapMotion.normal,
          curve: tapEase,
          offset: shown ? Offset.zero : Offset(0, 6 / size),
          child: FocusTap(
            onTap: onTap,
            radius: TapSizes.radiusPill,
            child: Semantics(
              button: true,
              container: true,
              label: unread ? unreadLabel : label,
              onTap: onTap,
              excludeSemantics: true,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onTap,
                // 主題的掛勾樣式（`[data-part="jump-button"]`）：底、框、圓角、陰影、毛玻璃、箭頭的顏色（currentColor）。
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    ThemePart(
                      part: 'jump-button',
                      builder: (context, part) {
                        final side = size * px;
                        final border = Border.all(color: c.border, width: px);
                        final surface = PartSurface(
                          part,
                          color: c.panelBg,
                          border: border,
                          shape: BoxShape.circle,
                          shadows: shadows.shadowFloat,
                          inset: shadows.floatInset,
                          current: c.fg2,
                          scale: px,
                          box: Size.square(side),
                        );
                        return partBackdrop(
                          part,
                          radius: surface.radius ?? BorderRadius.circular(side / 2),
                          child: Container(
                            width: side,
                            height: side,
                            decoration: part.isEmpty
                                ? BoxDecoration(
                                    color: c.panelBg,
                                    shape: BoxShape.circle,
                                    border: border,
                                    boxShadow: shadows.shadowFloat,
                                  ).withInset(shadows.floatInset)
                                : surface.decoration(context),
                            alignment: Alignment.center,
                            child: TapIconView(
                              TapIcon.arrowDown,
                              size: 17 * px,
                              color: part.textColor(inherited: c.fg2) ?? c.fg2,
                            ),
                          ),
                        );
                      },
                    ),
                    if (unread)
                      Positioned(
                        top: -2 * px,
                        right: -2 * px,
                        child: Container(
                          width: 9 * px,
                          height: 9 * px,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: c.brandFill,
                            boxShadow: [BoxShadow(color: c.bg, spreadRadius: 2 * px)],
                          ),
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
