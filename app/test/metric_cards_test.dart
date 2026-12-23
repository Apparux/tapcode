// Bento 數據視覺化共用元件（lib/ui/metric_cards.dart）：KPI 卡的大號數字與單位、Sparkline 的邊界資料、多色細隙分段條的
// 留白比例與最小寬度、2×2 圖例的排法與點選、微膠囊；顏色一律從主題衍生（淺色、深色都畫得出來）。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/metric_cards.dart';

import 'flutter_test_config.dart' show testSans;

Widget _wrap(Widget child, {Brightness brightness = Brightness.light, double width = 300}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => TapThemeScope(brightness: brightness, child: child!),
  home: Builder(
    builder: (context) => ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: Align(
        alignment: Alignment.topLeft,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: SizedBox(width: width, child: child),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('KPI 卡：圖示與標籤、大號數字接退級的單位、右上小字、副標，底下貼邊的 Sparkline', (tester) async {
    await tester.pumpWidget(
      _wrap(
        const KpiSparkCard(
          label: 'CPU',
          value: '36',
          unit: '%',
          trailing: '4 核',
          note: '近 24 次取样',
          series: [10, 30, 20, 36],
          maxValue: 100,
        ),
      ),
    );
    expect(find.text('CPU'), findsOneWidget);
    expect(find.text('36%'), findsOneWidget);
    expect(find.text('4 核'), findsOneWidget);
    expect(find.text('近 24 次取样'), findsOneWidget);
    expect(find.byType(Sparkline), findsOneWidget);
    // Sparkline 貼著卡片底邊（只隔 1 的框線）。
    final card = tester.getRect(find.byType(BentoCard));
    final spark = tester.getRect(find.byType(Sparkline));
    expect(card.bottom - spark.bottom, moreOrLessEquals(1, epsilon: 0.01));
    expect(spark.width, moreOrLessEquals(card.width - 2, epsilon: 0.01));
  });

  testWidgets('Sparkline：一筆、全是 0、含非數字都畫得出來，不丟例外', (tester) async {
    for (final values in <List<double>>[
      [5],
      [0, 0, 0],
      [double.nan, 3, double.infinity, 1],
    ]) {
      await tester.pumpWidget(_wrap(Sparkline(values: values, color: const Color(0xff6366f1))));
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('分段條：給了總量時右邊留白，各段之間有細隙；很小的一段至少看得到', (tester) async {
    await tester.pumpWidget(
      _wrap(
        const SegmentedBar(
          total: 1000,
          gap: 2,
          segments: [
            BarSegment(key: 'a', value: 100, color: Color(0xff6366f1)),
            BarSegment(key: 'b', value: 1, color: Color(0xff22c55e)),
            BarSegment(key: 'zero', value: 0, color: Color(0xffef4444)),
          ],
        ),
        width: 200,
      ),
    );
    final slices = tester.widgetList<SizedBox>(
      find.descendant(of: find.byType(SegmentedBar), matching: find.byType(SizedBox)),
    );
    final widths = [
      for (final box in slices)
        if (box.height == double.infinity) box.width!,
    ];
    // 是 0 的一段不畫；畫出來的兩段加上一條細隙只佔約 10%。
    expect(widths, hasLength(2));
    expect(widths[1], greaterThanOrEqualTo(2.5));
    expect(widths[0] + widths[1] + 2, lessThan(200 * 0.13));
  });

  testWidgets('2×2 圖例：兩項一列，點一項回報它的鍵', (tester) async {
    final tapped = <String>[];
    await tester.pumpWidget(
      _wrap(
        LegendGrid(
          onTap: tapped.add,
          items: const [
            LegendItem(key: 'a', label: '工具输出', value: '85k', color: Color(0xff6366f1)),
            LegendItem(key: 'b', label: '工具定义', value: '22k', color: Color(0xfff59e0b)),
            LegendItem(key: 'c', label: '工具调用', value: '21k', color: Color(0xffef4444)),
          ],
        ),
      ),
    );
    final a = tester.getRect(find.text('工具输出'));
    final b = tester.getRect(find.text('工具定义'));
    final c = tester.getRect(find.text('工具调用'));
    expect(b.top, moreOrLessEquals(a.top, epsilon: 0.5));
    expect(b.left, greaterThan(a.right));
    expect(c.top, greaterThan(a.bottom));
    expect(c.left, moreOrLessEquals(a.left, epsilon: 0.5));
    await tester.tap(find.bySemanticsLabel('工具定义 22k'));
    expect(tapped, ['b']);
  });

  for (final brightness in Brightness.values) {
    testWidgets('微膠囊與迷你進度條照主題上色（${brightness.name}）', (tester) async {
      await tester.pumpWidget(
        _wrap(
          const Row(
            children: [
              MetricPill(text: '进行中', tone: MetricTone.brand),
              MetricPill(text: '领先 2', tone: MetricTone.success, compact: true),
              MetricPill(text: '已重置', tone: MetricTone.warning, dot: true),
              MiniProgress(share: 0.5),
            ],
          ),
          brightness: brightness,
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('进行中'), findsOneWidget);
      final c = TapTheme.colorsOf(tester.element(find.byType(MiniProgress)));
      final fill = tester.widget<Container>(
        find.descendant(of: find.byType(MiniProgress), matching: find.byType(Container)).last,
      );
      expect((fill.decoration! as BoxDecoration).color, c.success);
    });
  }
}
