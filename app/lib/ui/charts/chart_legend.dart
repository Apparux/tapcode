// 圖例與提示框（從用量統計 DailyChart 的圖例抽出）：橫條與面積用 8×8 的方塊，線用
// 10×2 的短線；文字一律用說明灰（不用系列色）。2 個系列以上一律顯示圖例。
import 'package:flutter/widgets.dart';

import '../../theme/theme.dart';
import '../form.dart' show cssPx;

/// 圖例的一項：[line] 時畫短線（折線圖），否則畫方塊。
typedef LegendEntry = ({Color color, String label, bool line});

LegendEntry legendEntry(Color color, String label, {bool line = false}) => (color: color, label: label, line: line);

/// 圖例的記號（方塊或短線），提示框與讀數列也用它標系列。
class LegendMark extends StatelessWidget {
  const LegendMark({super.key, required this.color, this.line = false});

  final Color color;
  final bool line;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return line
        ? Container(
            width: 10 * k,
            height: 2 * k,
            decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(1 * k)),
          )
        : Container(
            width: 8 * k,
            height: 8 * k,
            decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(2 * k)),
          );
  }
}

class ChartLegend extends StatelessWidget {
  const ChartLegend({super.key, required this.entries});

  final List<LegendEntry> entries;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      label: '图例',
      child: Wrap(
        spacing: 12 * k,
        runSpacing: 4 * k,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final entry in entries)
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 5 * k,
              children: [
                LegendMark(color: entry.color, line: entry.line),
                Text(entry.label, style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
              ],
            ),
        ],
      ),
    );
  }
}
