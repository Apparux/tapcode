// 總覽的值放不下時怎麼換行（lib/ui/agent_pages.dart 的 breakAnywhere，網頁端 `.agent-entry-value` 的 overflow-wrap: anywhere）：
// 先在「、」、空白這類地方換行，一個詞整列都放不下時才從中間斷，不在「/」後面斷。以前每個字之間都能斷，管理会话的「项目里的
// 设置文件」寫成「….json、CLA」「UDE.md」，正確做法是在「、」後面換行。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/agent_pages.dart' show breakAnywhere;

TextPainter _lay(String text, double width) => TextPainter(
  text: TextSpan(text: breakAnywhere(text), style: TapText.sans(12.0714, height: 17.5036)),
  textDirection: TextDirection.ltr,
  textAlign: TextAlign.right,
)..layout(maxWidth: width);

/// [word] 在排好的字裡占了幾行。
int _lines(TextPainter painter, String text, String word) {
  final at = breakAnywhere(text).indexOf(word);
  final boxes = painter.getBoxesForSelection(TextSelection(baseOffset: at, extentOffset: at + word.length));
  return boxes.map((box) => box.top.round()).toSet().length;
}

void main() {
  test('只在「/」後面接一個不斷行的字元，其他照原樣', () {
    expect(breakAnywhere('env MAGPIE_API_KEY'), 'env MAGPIE_API_KEY');
    expect(breakAnywhere('.claude/settings.json'), '.claude/\u2060settings.json');
    // 「//」中間本來就不斷（ICU 不在「/」前面斷），只在最後一個「/」後面接。
    expect(breakAnywhere('https://example.com/a'), 'https://\u2060example.com/\u2060a');
    expect(breakAnywhere('a / b'), 'a / b');
  });

  testWidgets('「、」後面放得下的詞整個換到下一行，不從中間切開', (tester) async {
    const value = '.claude/settings.local.json、CLAUDE.md';
    final whole = _lay(value, double.infinity);
    for (var width = 120.0; width < whole.width; width += 2) {
      final painter = _lay(value, width);
      expect(_lines(painter, value, 'CLAUDE.md'), 1, reason: '寬 $width');
      painter.dispose();
    }
    whole.dispose();
  });

  testWidgets('一個詞一整列都放不下（很長的路徑）才從中間斷，不在「/」後面斷', (tester) async {
    const value = '.claude/settings.local.json';
    final painter = _lay(value, 110);
    expect(painter.computeLineMetrics().length, greaterThan(1));
    // 第一行塞滿到放不下為止（ICU 會在「.claude/」後面換行，瀏覽器不會）。
    final first = painter.getLineBoundary(const TextPosition(offset: 0));
    expect(breakAnywhere(value).substring(first.start, first.end).replaceAll('\u2060', ''), isNot('.claude/'));
    expect(first.end, greaterThan('.claude/\u2060'.length));
    painter.dispose();
  });
}
