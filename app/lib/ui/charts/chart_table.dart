// 圖表的表格檢視（從用量統計的每日明細 `_DailyTable` 抽出）：第一欄靠左、其他欄
// 靠右，10.68 的字、等寬數字；標題列下面一條框線，列與列之間淡一點的框線。外面由呼叫的一方包「明细」或「以表格查看」。
import 'package:flutter/widgets.dart';

import '../../theme/theme.dart';
import '../form.dart' show cssPx;

/// 表格的一欄：[left] 時靠左（預設只有第一欄靠左）。[flex] 是寬度比例。
typedef ChartColumn = ({String title, bool left, int flex});

ChartColumn chartColumn(String title, {bool left = false, int flex = 1}) => (title: title, left: left, flex: flex);

class ChartTable extends StatelessWidget {
  const ChartTable({super.key, required this.columns, required this.rows, this.semanticsLabel, this.gap = 0});

  final List<ChartColumn> columns;

  /// 每一列的文字，欄數與 [columns] 相同。
  final List<List<String>> rows;

  /// 讀屏念的表格名稱（沒給時不加）。
  final String? semanticsLabel;

  /// 欄與欄之間的空白（第一欄以外的每一欄左邊）；用量統計的每日明細是 0，欄多的表可以給 10。
  final double gap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final style = TapText.sans(
      10.6786,
      height: 16.0179,
      color: c.fg2,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    Widget cell(String text, ChartColumn column, {bool first = false, Color? color}) => Expanded(
      flex: column.flex,
      child: Padding(
        padding: EdgeInsets.only(top: 3 * k, bottom: 3 * k, left: first ? 0 : gap * k),
        child: Text(
          text,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
          textAlign: first || column.left ? TextAlign.left : TextAlign.right,
          style: style.copyWith(color: color),
        ),
      ),
    );
    final table = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: c.border, width: k),
            ),
          ),
          child: Row(
            children: [
              for (final (index, column) in columns.indexed)
                index == 0 ? cell(column.title, column, first: true) : cell(column.title, column, color: c.mutedFg),
            ],
          ),
        ),
        for (final (index, row) in rows.indexed)
          Container(
            decoration: BoxDecoration(
              border: index == 0
                  ? null
                  : Border(
                      top: BorderSide(color: c.border.withValues(alpha: 0.6), width: k),
                    ),
            ),
            child: Row(
              children: [
                for (final (position, column) in columns.indexed)
                  cell(position < row.length ? row[position] : '', column, first: position == 0),
              ],
            ),
          ),
      ],
    );
    return semanticsLabel == null ? table : Semantics(label: semanticsLabel, container: true, child: table);
  }
}
