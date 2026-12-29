// 表格的數字判讀、排序、圖表的欄、CSV 與原文重排（logic/table_data.dart）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/table_data.dart';

TableNumbers? numbers(String header, List<String> cells) => TableColumnData(header, cells).numbers;

/// 照 [sort] 排完之後 [column] 那一欄的字。
List<String> sorted(TableData data, int column, {bool descending = false}) => [
  for (final row in data.order((column: column, descending: descending))) data.columns[column].cells[row],
];

void main() {
  group('数字判读', () {
    test('千分位、百分比、单位、正负号与货币', () {
      for (final (cell, value, family) in <(String, double, String)>[
        ('12', 12, ''),
        ('1,234,567.5', 1234567.5, ''),
        ('+3.2%', 3.2, '%'),
        ('−4', -4, ''),
        ('-0.5', -0.5, ''),
        ('.75', 0.75, ''),
        ('12 ms', 0.012, 's'),
        ('1.5s', 1.5, 's'),
        ('2 分钟', 120, 's'),
        ('3.5 MB', 3.5 * 1024 * 1024, 'B'),
        ('1.8 倍', 1.8, '倍'),
        ('2.4x', 2.4, '倍'),
        ('3 万', 30000, ''),
        ('1.2k', 1200, ''),
        ('3 万次', 30000, '次'),
        ('12k tokens', 12000, 'tokens'),
        (r'$1.2M', 1200000, r'$'),
        ('¥3,000', 3000, '¥'),
        ('120 MB/s', 120 * 1024 * 1024, 'B/s'),
        ('30 次/分钟', 30, '次/min'),
        ('95 分', 95, '分'),
      ]) {
        final number = parseTableNumber(cell);
        expect(number, isNotNull, reason: cell);
        expect(number!.value, closeTo(value, value.abs() * 1e-9 + 1e-12), reason: cell);
        expect(number.family, family, reason: cell);
      }
    });

    test('不确定的一律不当成数字', () {
      for (final cell in const [
        '约 12',
        '~12',
        '<1',
        '≥ 3',
        '3–5',
        '3-5',
        '1.2.3',
        'v1.2',
        '2026-12-28',
        '12/20',
        '12:30',
        '007',
        '1 月',
        '3 号', //
        '第 3', '12 (5%)', '1,23', '12 万 ms', '通过', '12 abc', '1 h 20 min', r'$5 ms', '',
      ]) {
        expect(parseTableNumber(cell), isNull, reason: cell);
      }
    });

    test('整列都认得、同一类单位才是数字列；空白与横线算没有数据', () {
      final mixed = numbers('耗时', const ['800 ms', '1.2 s', '—', '', '0'])!;
      expect(mixed.values, [0.8, 1.2, null, null, 0]);
      expect(mixed.unit, isNull);
      expect(numbers('耗时', const ['12 ms', '约 20 ms']), isNull);
      expect(numbers('大小', const ['12 ms', '3 MB']), isNull);
      expect(numbers('结果', const ['12', '无']), isNull);
      expect(numbers('结果', const ['—', '']), isNull);
    });

    test('单位写在表头时照表头', () {
      final column = numbers('耗时 (ms)', const ['120', '80'])!;
      expect(column.unit, 'ms');
      expect(column.family, 's');
      expect(column.values, [0.12, 0.08]);
      expect(TableScale.of([column]).write(TableScale.of([column]).shown(0.12)), '120 ms');
      // 看不懂的括号照没有单位处理。
      expect(numbers('得分（满分 100）', const ['90', '80'])!.unit, '');
    });

    test('序号、日期与版本不当成数字列', () {
      for (final header in const ['#', '序号', 'ID', '版本', 'Python 版本', '日期', '端口']) {
        expect(numbers(header, const ['1', '2', '3']), isNull, reason: header);
      }
    });
  });

  group('排序', () {
    test('点击依次是升序、降序、还原；点另一列从升序开始', () {
      final first = nextTableSort(null, 1);
      expect(first, (column: 1, descending: false));
      final second = nextTableSort(first, 1);
      expect(second, (column: 1, descending: true));
      expect(nextTableSort(second, 1), isNull);
      expect(nextTableSort(second, 0), (column: 0, descending: false));
    });

    test('数字照数值，单位换算后比；没有数据的不管升降都在最后', () {
      final data = TableData(
        const ['耗时'],
        const [
          ['1.2 s'], ['—'], ['90 ms'], ['800 ms'], [''], //
        ],
      );
      expect(sorted(data, 0), ['90 ms', '800 ms', '1.2 s', '—', '']);
      expect(sorted(data, 0, descending: true), ['1.2 s', '800 ms', '90 ms', '—', '']);
    });

    test('文字里的数字段照数值比', () {
      final data = TableData(
        const ['月份'],
        const [
          ['10 月'], ['2 月'], ['1 月'], ['11 月'], //
        ],
      );
      expect(sorted(data, 0), ['1 月', '2 月', '10 月', '11 月']);
      final versions = TableData(
        const ['版本'],
        const [
          ['3.11'], ['3.9'], ['3.10'], //
        ],
      );
      expect(sorted(versions, 0), ['3.9', '3.10', '3.11']);
    });

    test('数字与文字混合：认得的数字在前，文字在后，空格最后', () {
      final data = TableData(
        const ['结果'],
        const [
          ['超时'], ['1.5 s'], [''], ['300 ms'], ['失败'], //
        ],
      );
      expect(data.columns.single.numbers, isNull);
      expect(sorted(data, 0), ['300 ms', '1.5 s', '失败', '超时', '']);
      expect(sorted(data, 0, descending: true), ['1.5 s', '300 ms', '超时', '失败', '']);
    });

    test('一样大的保持原来的先后；没有排序就是原来的顺序', () {
      final data = TableData(
        const ['名称', '分数'],
        const [
          ['甲', '5'], ['乙', '3'], ['丙', '5'], ['丁', '3'], ['戊', '5'], //
        ],
      );
      expect(data.order((column: 1, descending: false)), [1, 3, 0, 2, 4]);
      expect(data.order((column: 1, descending: true)), [0, 2, 4, 1, 3]);
      expect(data.order(null), [0, 1, 2, 3, 4]);
      // 栏数变少时（内容更新）旧的排序不会出错。
      expect(data.order((column: 9, descending: true)), [0, 1, 2, 3, 4]);
    });

    test('最后的合计留在最后，也不算进图表', () {
      final data = TableData(
        const ['模块', '用例'],
        const [
          ['甲', '5'], ['乙', '30'], ['丙', '12'], ['合计', '47'], ['平均', '15.7'], //
        ],
      );
      expect(data.bodyCount, 3);
      expect(data.order((column: 1, descending: true)), [1, 2, 0, 3, 4]);
      // 中间的「合计」不是最后几列，照一般的列。
      expect(
        TableData(
          const ['模块', '用例'],
          const [
            ['合计', '47'], ['甲', '5'], ['乙', '30'], //
          ],
        ).bodyCount,
        3,
      );
    });
  });

  group('图表的列', () {
    test('第一列是名称；要有两个以上的数字、没有负值', () {
      final data = TableData(
        const ['接口', '耗时', '变化', '说明', '次数'],
        const [
          ['甲', '12 ms', '+3%', '正常', '10'],
          ['乙', '8 ms', '-2%', '正常', '—'],
          ['丙', '20 ms', '0%', '较慢', '—'],
        ],
      );
      expect(data.labelColumn, 0);
      expect(data.chartColumns, [1]);
      expect(data.timeline, isFalse);
    });

    test('第一列只是序号时，名称用第二列', () {
      final data = TableData(
        const ['#', '接口', '耗时'],
        const [
          ['1', '甲', '12 ms'], ['2', '乙', '8 ms'], ['3', '丙', '20 ms'], //
        ],
      );
      expect(data.labelColumn, 1);
      expect(data.chartColumns, [2]);
    });

    test('纯文字的表格没有图表', () {
      expect(
        TableData(
          const ['文件', '用途'],
          const [
            ['a.dart', '入口'], ['b.dart', '工具'], //
          ],
        ).chartColumns,
        isEmpty,
      );
    });

    test('名称像时间序列', () {
      TableData of(List<String> names) => TableData(
        const ['时间', '数值'],
        [
          for (final (index, name) in names.indexed) [name, '$index'],
        ],
      );
      for (final names in const [
        ['1 月', '2 月', '3 月'],
        ['一月', '二月', '十二月'],
        ['1 月份', '2 月份', '3 月份'],
        ['2026-01', '2026-02', '2026-03'],
        ['周一', '周二', '周三'], //
        ['Q1', 'Q2', 'Q3'], ['第 1 周', '第 2 周', '第 3 周'], ['09:00', '10:00', '11:00'], ['2024 年', '2025 年', '2026 年'],
      ]) {
        expect(of(names).timeline, isTrue, reason: names.first);
      }
      expect(of(const ['登录', '搜索', '导出']).timeline, isFalse);
    });

    test('刻度的单位：写法一样照原本的，混着写时挑用得上的那一级', () {
      final same = numbers('大小', const ['1,200 MB', '80 MB'])!;
      final scale = TableScale.of([same]);
      expect(scale.write(scale.shown(same.values.first!)), '1,200 MB');
      final mixed = numbers('耗时', const ['800 ms', '1.2 s'])!;
      final seconds = TableScale.of([mixed]);
      expect(seconds.unit, 's');
      expect(seconds.write(seconds.shown(0.8)), '0.8 s');
      expect(
        TableScale.of([
          numbers('占比', const ['12.5%', '40%'])!,
        ]).write(6.25),
        '6.25%',
      );
      expect(
        TableScale.of([
          numbers('价格', const [r'$1,200', r'$80'])!,
        ]).write(1200),
        r'$1,200',
      );
      expect(
        TableScale.of([
          numbers('次数', const ['3 万次', '800 次'])!,
        ]).write(30000),
        '30,000 次',
      );
      expect(
        TableScale.of([
          numbers('数量', const ['0', '0'])!,
        ]).write(0),
        '0',
      );
    });
  });

  group('复制', () {
    test('CSV 跳脱逗号、引号与换行', () {
      expect(csvField('一般'), '一般');
      expect(csvField('1,234'), '"1,234"');
      expect(csvField('他说"好"'), '"他说""好"""');
      expect(csvField('第一行\n第二行'), '"第一行\n第二行"');
      final data = TableData(
        const ['名称', '说明'],
        const [
          ['甲', 'a,b'],
          ['乙'],
        ],
      );
      expect(data.csv(const [1, 0]), '名称,说明\n乙,\n甲,"a,b"');
    });

    test('Markdown 逐行照抄原文，只换顺序', () {
      const source = ['| 名称 | **分数** |', '|:--|--:|', '| `甲` | 5 |  ', '| 乙 \\| 丙 | 3 |'];
      expect(reorderTableSource(source, const [0, 1]), source.map((line) => line.trimRight()).join('\n'));
      expect(reorderTableSource(source, const [1, 0]), '| 名称 | **分数** |\n|:--|--:|\n| 乙 \\| 丙 | 3 |\n| `甲` | 5 |');
    });
  });
}
