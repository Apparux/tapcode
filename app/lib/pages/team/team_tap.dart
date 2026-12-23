// 團隊頁與新建團隊面板的小按鈕（頂欄圖示、篩選膠囊、模板、休眠時長、CLI 選項、垃圾桶、成員列…）：
// 包 [FocusTap]（Tab 移得到、Enter／空白鍵按下、用鍵盤移到時畫外框），名稱寫在 Semantics 以支援鍵盤與讀屏操作。
// 手機頂欄的圖示鍵給 [minSize] 44，符合觸屏點擊目標 44 的規範。
import 'package:flutter/widgets.dart';

import '../../logic/team.dart' show teamIdleSleepPresets;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/key_focus.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/ui_scale.dart';

class TeamTap extends StatelessWidget {
  const TeamTap({
    super.key,
    required this.label,
    required this.onTap,
    required this.child,
    this.radius = 0,
    this.selected,
    this.minSize,
    this.excludeSemantics = true,
  });

  /// 讀屏念的名稱（照字點的測試也照它找）。
  final String label;

  /// 按下時做的事；null 時按不下、Tab 也移不到。
  final VoidCallback? onTap;
  final Widget child;

  /// 鍵盤外框的圓角（已經乘好的數）。
  final double radius;

  /// 單選的一組（篩選膠囊、模板、時長）裡選中的那一個。
  final bool? selected;

  /// 觸控範圍至少多大（見方；內容置中）。
  final double? minSize;

  /// 裡面的字不另外念（只念 [label]）；成員列這種裡面還有別的按鈕的給 false。
  final bool excludeSemantics;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    var body = child;
    if (minSize case final size?) {
      body = ConstrainedBox(
        constraints: BoxConstraints(minWidth: size, minHeight: size),
        child: Center(widthFactor: 1, heightFactor: 1, child: child),
      );
    }
    return FocusTap(
      onTap: onTap,
      radius: radius,
      unit: k,
      child: Semantics(
        button: true,
        container: true,
        enabled: onTap != null,
        selected: selected,
        label: label,
        excludeSemantics: excludeSemantics,
        child: NoSelectTap(behavior: HitTestBehavior.opaque, onTap: onTap, child: body),
      ),
    );
  }
}

/// 一組單選的小按鈕之一（新建面板的模板、空閒休眠時長、添加成員的 CLI）：選中的品牌色薄染底、品牌色字。[pill] 時是膠囊
/// （模板），不然是小圓角。觸控時至少 36 高（觸屏小按鈕最小高度）。
class TeamChoice extends StatelessWidget {
  const TeamChoice({super.key, required this.label, required this.selected, required this.onTap, this.pill = false});

  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final bool pill;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final radius = pill ? TapSizes.radiusPill : TapSizes.radiusSm * k;
    return TeamTap(
      label: label,
      onTap: onTap,
      selected: selected,
      radius: radius,
      child: Container(
        constraints: BoxConstraints(minHeight: touch ? 36 : 0),
        padding: EdgeInsets.symmetric(horizontal: (pill ? 10 : 9) * k, vertical: (pill ? 5 : 4) * k),
        decoration: BoxDecoration(
          color: selected
              ? c.brandSoft
              : pill
              ? c.surface
              : c.bg,
          border: Border.all(color: selected ? mix(c.brand, 0.35, c.border) : c.border, width: k),
          borderRadius: BorderRadius.circular(radius),
        ),
        // 照字的寬、上下置中（觸控時框比字高）。
        child: Align(
          widthFactor: 1,
          heightFactor: 1,
          child: Text(
            label,
            style: TapText.sans(
              pill ? 11.6 : 11.3,
              height: pill ? 16.5 : null,
              weight: selected ? FontWeight.w600 : (pill ? FontWeight.w400 : FontWeight.w500),
              color: selected ? c.brand : c.fg2,
            ),
          ),
        ),
      ),
    );
  }
}

/// 空閒自動休眠的時長（關閉、5、10、30 分钟）：一組單選的小按鈕。
class TeamIdleSleepPicker extends StatelessWidget {
  const TeamIdleSleepPicker({super.key, required this.note, required this.value, required this.onChanged});

  final String note;
  final int value;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6 * k,
      children: [
        Text('统筹以外的成员空闲时自动休眠', style: TapText.sans(12.5, height: 18.5, color: c.fg)),
        Text(note, style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
        Wrap(
          spacing: 6 * k,
          runSpacing: 6 * k,
          children: [
            for (final preset in teamIdleSleepPresets)
              TeamChoice(
                label: preset.label,
                selected: value == preset.minutes,
                onTap: () => onChanged(preset.minutes),
              ),
          ],
        ),
      ],
    );
  }
}
