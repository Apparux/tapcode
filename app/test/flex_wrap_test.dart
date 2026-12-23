// CSS 的 flex-wrap（ui/flex_wrap.dart）與照網頁端行高佔高的字（ui/css_lines.dart）：數字照網頁端量的設定日志頁上面那一排
// （手機 362 寬、電腦 526 寬）與主題頁的「深浅」（手機 338 寬換行、電腦 500 寬同一行兩端對齊）。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/css_lines.dart';
import 'package:tap_code/ui/flex_wrap.dart';

import 'flutter_test_config.dart' show testSans;

Future<List<Rect>> _layout(WidgetTester tester, double width, Widget wrap, int count) async {
  await tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(width: width, child: wrap),
      ),
    ),
  );
  return [for (var index = 0; index < count; index++) tester.getRect(find.byKey(ValueKey(index)))];
}

Widget _box(int key, double width, double height) => SizedBox(key: ValueKey(key), width: width, height: height);

void main() {
  testWidgets('手機的日志工具列：搜尋欄（180 起、撐滿）與來源一行，勾選與靠右的「复制」一行', (tester) async {
    final rects = await _layout(
      tester,
      362,
      FlexWrap(
        spacing: 10,
        runSpacing: 8,
        children: [
          FlexItem(basis: 180, grow: 1, child: _box(0, double.infinity, 29.7)),
          _box(1, 141.2, 30),
          _box(2, 110, 19),
          FlexItem(pushRight: true, child: _box(3, 67, 34)),
        ],
      ),
      4,
    );
    // 網頁端：搜尋 [20,90.8 210.8×29.7]、來源 [240.8,90.7]、勾選 [20,136.2]、「复制」[315,128.7 67×34]（減去 20、90.7）。
    expect(rects[0].width, moreOrLessEquals(210.8, epsilon: 0.01));
    expect(rects[1].left, moreOrLessEquals(220.8, epsilon: 0.01));
    expect(rects[2].topLeft, const Offset(0, 38 + 7.5));
    expect(rects[3].topLeft, const Offset(295, 38));
    expect(tester.getSize(find.byType(FlexWrap)).height, 72);
  });

  testWidgets('電腦的日志工具列：勾選放得進第一行，「复制」自己一行靠右', (tester) async {
    final rects = await _layout(
      tester,
      526,
      FlexWrap(
        spacing: 10,
        runSpacing: 8,
        children: [
          FlexItem(basis: 180, grow: 1, child: _box(0, double.infinity, 32)),
          _box(1, 152, 32),
          _box(2, 117, 19),
          FlexItem(pushRight: true, child: _box(3, 69, 28)),
        ],
      ),
      4,
    );
    // 網頁端：搜尋 237 寬、來源 722（減去 475 是 247）、勾選 884（409）上下置中、「复制」[932,239]（457、40）。
    expect(rects[0].width, moreOrLessEquals(237, epsilon: 0.01));
    expect(rects[1].left, moreOrLessEquals(247, epsilon: 0.01));
    expect(rects[2].topLeft, const Offset(409, 6.5));
    expect(rects[3].topLeft, const Offset(457, 40));
  });

  testWidgets('兩端對齊：放得下時第二項靠右，放不下時換到下一行靠左', (tester) async {
    Widget variant() =>
        FlexWrap(spacing: 16, runSpacing: 8, spaceBetween: true, children: [_box(0, 192, 40.3), _box(1, 230, 32)]);
    var rects = await _layout(tester, 500, variant(), 2);
    expect(rects[1].left, 270);
    expect(rects[1].top, moreOrLessEquals(4.15, epsilon: 0.001));
    rects = await _layout(tester, 338, variant(), 2);
    expect(rects[1].left, 0);
    expect(rects[1].top, moreOrLessEquals(48.3, epsilon: 0.001));
  });

  testWidgets('照網頁端的行高佔高：一行 18.5714、兩行 37.1428（Flutter 自己排是 19、38）', (tester) async {
    Future<double> heightOf(String text, double width) async {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: CssLines(
                lineHeight: 18.5714,
                child: Text(
                  text,
                  style: const TextStyle(fontFamily: testSans, fontSize: 11.6071, height: 18.5714 / 11.6071),
                ),
              ),
            ),
          ),
        ),
      );
      return tester.getSize(find.byType(CssLines)).height;
    }

    expect(await heightOf('侧栏、标题、输入卡与菜单。', 362), moreOrLessEquals(18.5714, epsilon: 0.001));
    // 窄的時候換成幾行：佔的高是行數乘 18.5714（不是 19 的倍數）。
    final wrapped = await heightOf('侧栏、标题、输入卡与菜单。中文跟着系统的中文字体。', 120);
    final lines = (wrapped / 18.5714).round();
    expect(lines, greaterThanOrEqualTo(2));
    expect(wrapped, moreOrLessEquals(lines * 18.5714, epsilon: 0.01));
  });
}
