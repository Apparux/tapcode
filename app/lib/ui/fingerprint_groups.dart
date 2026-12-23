// 伺服器指紋的八組格子：兩端同樣編號 1–8、等寬字型，
// 窄螢幕只在組間換行、不截斷中段。附近核對頁（lib/pages/nearby_connect.dart，可點選、標出確認進度）與設定「连接方式」的
// 「显示服务器指纹」（lib/pages/settings/connection_page.dart，只顯示）共用，兩邊看到的排法一樣，方便逐組對照。
import 'package:flutter/widgets.dart';

import '../logic/nearby_fingerprint.dart' show fingerprintGroupCount;
import '../theme/theme.dart';
import 'controls.dart' show mix;
import 'form.dart' show cssPx;
import 'icon.dart';
import 'key_focus.dart';

const _transparent = Color(0x00000000);

/// 八組排成格子：寬度夠時一列 4 組，否則一列 2 組（每組是不可拆開的整體，只在組間換行）。
class FingerprintGroupGrid extends StatelessWidget {
  const FingerprintGroupGrid({super.key, required this.tile, this.count = fingerprintGroupCount});

  final int count;

  /// 第 [index] 組（0 起算）的格子。
  final Widget Function(int index) tile;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final gap = 8 * k;
        final columns = constraints.maxWidth >= 460 * k ? 4 : 2;
        final width = (constraints.maxWidth - gap * (columns - 1)) / columns;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [for (var i = 0; i < count; i++) SizedBox(width: width, child: tile(i))],
        );
      },
    );
  }
}

/// 一組指紋：左上是組號，下面是 8 個等寬的大寫十六進位字元。[onTap] 是 null 時只顯示（讀屏不當成按鈕）。
class FingerprintGroupTile extends StatelessWidget {
  const FingerprintGroupTile({
    super.key,
    required this.index,
    required this.value,
    this.focused = false,
    this.confirmed = false,
    this.status,
    this.onTap,
  });

  final int index;
  final String value;
  final bool focused;
  final bool confirmed;

  /// 讀屏念在組號與指紋後面的狀態（「已确认」「当前核对」）；只顯示時不給。
  final String? status;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    // 照專案慣例與透明色混色（避免 OKLCH 與接近白的背景混合造成偏粉紅或偏青）。
    final borderColor = focused
        ? c.brand
        : confirmed
        ? mix(c.success, 0.38, _transparent)
        : c.border;
    final bgColor = focused
        ? c.brandSoft
        : confirmed
        ? mix(c.success, 0.12, _transparent)
        : c.surface;
    final tile = Container(
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
      decoration: BoxDecoration(
        color: bgColor,
        border: Border.all(color: borderColor, width: focused ? 1.5 * k : k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4 * k,
        children: [
          Row(
            children: [
              Text(
                '${index + 1}',
                style: TapText.mono(
                  11.1429,
                  height: 16.0,
                  weight: FontWeight.w600,
                  color: focused
                      ? c.brand
                      : confirmed
                      ? c.success
                      : c.mutedFg,
                ),
              ),
              const Spacer(),
              if (confirmed) TapIconView(TapIcon.check, size: 13 * k, color: c.success),
            ],
          ),
          Text(
            value,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.visible,
            style: TapText.mono(
              12.5357,
              height: 18.8036,
              weight: FontWeight.w600,
              color: c.fg,
            ).copyWith(letterSpacing: 0.6, fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ],
      ),
    );
    final label = ['第 ${index + 1} 组', value, ?status].join(' ');
    final tap = onTap;
    final semantic = Semantics(
      button: tap != null,
      selected: tap != null && focused,
      label: label,
      onTap: tap,
      excludeSemantics: true,
      child: tap == null ? tile : GestureDetector(behavior: HitTestBehavior.opaque, onTap: tap, child: tile),
    );
    return tap == null ? semantic : FocusTap(onTap: tap, radius: TapSizes.radiusSm * k, unit: k, child: semantic);
  }
}
