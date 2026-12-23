// 程式碼編輯器的上色結果（logic/code_tokens.dart）：插件切好的幾段換成有顏色的幾段，打字時照改動平移。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/code_tokens.dart';
import 'package:tap_code/plugins/code_highlight/highlight.dart';

List<(int, int, HlKind?)> spans(CodeTokens tokens, [int from = 0, int to = 1 << 30]) => [
  for (final token in tokens.within(from, to)) (token.start, token.end, token.kind),
];

void main() {
  test('照 JSON 的規則上色：鍵、字串、數字、true', () {
    final runs = highlightRuns('{"a": "x", "n": 1, "on": true}', 'json')!;
    final tokens = CodeTokens.fromRuns(runs);
    expect(spans(tokens), [
      (1, 4, HlKind.attr),
      (6, 9, HlKind.string),
      (11, 14, HlKind.attr),
      (16, 17, HlKind.number),
      (19, 23, HlKind.attr),
      (25, 29, HlKind.keyword),
    ]);
    expect(tokens.kindAt(7), HlKind.string);
    expect(tokens.kindAt(0), isNull);
    // 切在範圍裡。
    expect(spans(tokens, 7, 12), [(7, 9, HlKind.string), (11, 12, HlKind.attr)]);
  });

  test('照改動平移：前面的不動、後面的挪、改在一段裡面的跟著長、開頭被刪掉的接在新字後面', () {
    final tokens = CodeTokens.fromRuns([
      (text: 'ab', kind: null, italic: false, bold: false),
      (text: '"str"', kind: HlKind.string, italic: false, bold: false),
      (text: ' ', kind: null, italic: false, bold: false),
      (text: '12', kind: HlKind.number, italic: false, bold: false),
    ]);
    expect(spans(tokens), [(2, 7, HlKind.string), (8, 10, HlKind.number)]);
    // 在字串裡打兩個字。
    expect(spans(tokens.shifted(4, 0, 2)), [(2, 9, HlKind.string), (10, 12, HlKind.number)]);
    // 在字串後面打字：新打的字不上色。
    expect(spans(tokens.shifted(7, 0, 1)), [(2, 7, HlKind.string), (9, 11, HlKind.number)]);
    // 刪掉字串的開頭到數字的一半。
    expect(spans(tokens.shifted(0, 9, 0)), [(0, 1, HlKind.number)]);
    // 整段刪掉。
    expect(spans(tokens.shifted(8, 2, 0)), [(2, 7, HlKind.string)]);
  });
}
