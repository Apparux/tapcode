// 橫條清單（版面照用量統計的 UsageLine、UsageMeter）：
// - [RankedBarList]：比較大小，名稱、橫條、數值三欄，由大到小、同一個比例尺；窄寬時條移到名稱下一行。
// - [MeterList]：比例對上限（進度、額度），條是「值／上限」，右邊寫「7/10」之類的文字。
// - [StackedBar]：2–3 段有序色階的橫條（審查的必修、應修、可選；排隊與執行），段間 2px 底色縫。
// 標記規格（4 節）：條最粗 24、資料端 4 圓角、基線端方角；文字一律用文字色。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../theme/theme.dart';
import '../form.dart' show cssPx;

/// 名稱欄的字（12.07×500，照 UsageLine）。
TextStyle _nameStyle(TapColors c) => TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg);

/// 數值欄的字（11.61×500、等寬數字、次級字色）。
TextStyle _valueStyle(TapColors c) => TapText.sans(
  11.6071,
  height: 17.4107,
  weight: FontWeight.w500,
  color: c.fg2,
).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);

/// 一條橫條：軌道（沒給時不畫）＋填色，資料端 4 圓角、基線端方角。
class BarFill extends StatelessWidget {
  const BarFill({super.key, required this.share, required this.color, this.track, this.height = 8});

  /// 0–1；大於 0 時至少 2px。
  final double share;
  final Color color;
  final Color? track;
  final double height;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final fill = share.clamp(0.0, 1.0);
    return Container(
      height: height * k,
      decoration: BoxDecoration(color: track, borderRadius: BorderRadius.circular(4 * k)),
      clipBehavior: track == null ? Clip.none : Clip.antiAlias,
      alignment: Alignment.centerLeft,
      child: fill <= 0
          ? null
          : LayoutBuilder(
              builder: (context, box) => Container(
                width: math.max(2 * k, box.maxWidth * fill),
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.horizontal(right: Radius.circular(4 * k)),
                ),
              ),
            ),
    );
  }
}

/// 名稱、條、數值一列；主區窄（< [narrow]）時條移到名稱下一行。
class _BarRow extends StatelessWidget {
  const _BarRow({required this.name, required this.bar, required this.value, this.leading});

  final String name;
  final Widget bar;
  final String value;
  final Widget? leading;

  /// 名稱欄的寬（寬版面）。
  static const nameWidth = 132.0;

  static const narrow = 360.0;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final label = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 6 * k,
      children: [
        ?leading,
        Flexible(
          child: Text(name, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: _nameStyle(c)),
        ),
      ],
    );
    final valueText = Text(value, maxLines: 1, softWrap: false, textAlign: TextAlign.right, style: _valueStyle(c));
    return LayoutBuilder(
      builder: (context, box) {
        if (box.maxWidth < narrow * k) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 4 * k,
            children: [
              Row(
                children: [
                  Expanded(child: label),
                  SizedBox(width: 8 * k),
                  valueText,
                ],
              ),
              bar,
            ],
          );
        }
        return Row(
          spacing: 10 * k,
          children: [
            SizedBox(width: nameWidth * k, child: label),
            Expanded(child: bar),
            ConstrainedBox(
              constraints: BoxConstraints(minWidth: 44 * k),
              child: valueText,
            ),
          ],
        );
      },
    );
  }
}

/// 比較大小的一項。
typedef RankedBar = ({String name, double value, String text, Color? mark});

/// 比較大小：照值由大到小排、同一個比例尺；[color] 是條的顏色（單一色相），[RankedBar.mark] 是名稱前的類別色方塊
/// （CLI 這類以實體為主題的才給）。
class RankedBarList extends StatelessWidget {
  const RankedBarList({super.key, required this.items, required this.color, this.sort = true, this.max});

  final List<RankedBar> items;
  final Color color;
  final bool sort;

  /// 比例尺的上限：兩份清單並排比同一種單位時給一樣的；沒給時照這一份最大的值。
  final double? max;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final list = [...items];
    if (sort) list.sort((a, b) => b.value.compareTo(a.value));
    final most = max ?? list.fold<double>(0, (top, item) => math.max(top, item.value));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        for (final item in list)
          Semantics(
            label: '${item.name}：${item.text}',
            excludeSemantics: true,
            child: _BarRow(
              name: item.name,
              value: item.text,
              leading: item.mark == null
                  ? null
                  : Container(
                      width: 8 * k,
                      height: 8 * k,
                      decoration: BoxDecoration(color: item.mark, borderRadius: BorderRadius.circular(2 * k)),
                    ),
              bar: BarFill(share: most <= 0 ? 0 : item.value / most, color: color),
            ),
          ),
      ],
    );
  }
}

/// 比例對上限的一項：[share] 0–1（null 是沒有資料，只畫軌道）；[text] 寫在右邊；[note] 是底下一行說明灰小字；[icon] 給狀態
/// （例如額度用完），一律附文字。
typedef MeterItem = ({String name, double? share, String text, Color color, String? note, Widget? icon});

class MeterList extends StatelessWidget {
  const MeterList({super.key, required this.items, required this.track});

  final List<MeterItem> items;
  final Color track;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 9 * k,
      children: [
        for (final item in items)
          Semantics(
            label: [item.name, item.text, ?item.note].join('，'),
            excludeSemantics: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 2 * k,
              children: [
                _BarRow(
                  name: item.name,
                  value: item.text,
                  leading: item.icon,
                  bar: BarFill(share: item.share ?? 0, color: item.color, track: track),
                ),
                if (item.note != null)
                  Text(
                    item.note!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 一段：值、顏色與名稱（提示與讀屏用）。
typedef StackedPart = ({double value, Color color, String label});

/// 2–3 段有序色階的橫條：段間 2px 底色縫，整條最右端 4 圓角；[total] 是比例尺的上限（同一張圖的每條用同一個）。
class StackedBar extends StatelessWidget {
  const StackedBar({super.key, required this.parts, required this.total, this.height = 12});

  final List<StackedPart> parts;
  final double total;
  final double height;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final shown = [
      for (final part in parts)
        if (part.value > 0) part,
    ];
    return Semantics(
      label: [for (final part in shown) '${part.label} ${_number(part.value)}'].join('，'),
      excludeSemantics: true,
      child: LayoutBuilder(
        builder: (context, box) {
          final gaps = math.max(0, shown.length - 1) * 2 * k;
          final room = math.max(0.0, box.maxWidth - gaps);
          return Row(
            children: [
              for (final (index, part) in shown.indexed) ...[
                if (index > 0) SizedBox(width: 2 * k),
                Container(
                  width: math.max(2 * k, total <= 0 ? 0 : part.value / total * room),
                  height: height * k,
                  decoration: BoxDecoration(
                    color: part.color,
                    borderRadius: index == shown.length - 1
                        ? BorderRadius.horizontal(right: Radius.circular(4 * k))
                        : null,
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

String _number(double value) => value == value.roundToDouble() ? value.round().toString() : value.toStringAsFixed(1);
