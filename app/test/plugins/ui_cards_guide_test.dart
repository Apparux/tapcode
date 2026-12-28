// 執行內核帶給各 Agent 的卡片說明（server/src/harness/ui_cards/guide.md）：範例都畫得出來，列出的元件與參數順序跟解析器
// 認得的一致。說明與元件庫各在一邊，改了其中一邊時由這裡發現。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/plugins/ui_cards/ui_cards.dart';

/// 說明裡換成比較好懂的名稱的參數：寫法是照位置的，名稱只給模型看。
const _aliases = {
  'SectionItem.id': 'value',
  'SectionItem.title': 'trigger',
  'TabItem.id': 'value',
  'TabItem.label': 'trigger',
  'AccordionItem.id': 'value',
  'AccordionItem.title': 'trigger',
  'CodeBlock.code': 'codeString',
  'Col.values': 'data',
  'MetricIndicatorInline.label': 'subtext',
  'Series.name': 'category',
};

void main() {
  // 在測試裡才讀：載入時就讀的話，檔案不在會讓合併在同一個入口的其他測試檔一起沒跑。
  late final String guide;
  setUpAll(() => guide = File('../server/src/harness/ui_cards/guide.md').readAsStringSync());

  test('每个示例都能完整显示', () {
    final blocks = [for (final match in RegExp(r'```openui\n([\s\S]*?)```').allMatches(guide)) match.group(1)!];
    expect(blocks, hasLength(3));
    for (final source in blocks) {
      final result = parseOpenUiCardOnce(source);
      expect(result, isA<UiCardDocument>(), reason: source);
      final document = result as UiCardDocument;
      expect(document.skippedTypes, isEmpty, reason: source);
      expect(document.incomplete, isFalse, reason: source);
    }
  });

  test('列出的组件都受支持，参数顺序与解析器一致', () {
    final section = guide.substring(guide.indexOf('## Components'), guide.indexOf('## Examples'));
    // 每一行開頭的寫法，例如 `Card(children*)`；行內巢狀的（`Tag(…)`、`Col(…)`）一併取出。
    final signatures = <String, List<String>>{};
    for (final line in RegExp(r'^- `([^`]+)`', multiLine: true).allMatches(section)) {
      _collect(line.group(1)!, signatures);
    }
    expect(signatures.length, greaterThan(25));
    for (final MapEntry(key: name, value: params) in signatures.entries) {
      final component = tapOpenUiLibrary.components[name];
      expect(component, isNotNull, reason: name);
      final known = [for (final param in component!.params) param.name];
      for (final (at, param) in params.indexed) {
        // 巢狀的元件、固定的值與要略過的（`null`）不是參數名稱，只核對位置在範圍內。
        expect(at, lessThan(known.length), reason: '$name $known');
        final plain = RegExp(r'^(\w+)\*?$').firstMatch(param)?.group(1);
        if (plain == null || plain == 'null') continue;
        expect(_aliases['$name.$plain'] ?? plain, known[at], reason: '$name 的第 ${at + 1} 個參數');
      }
    }
  });
}

/// 取出 `名稱(參數, …)` 與裡面巢狀的元件；`Action(…)` 與 `@` 開頭的是動作，不是元件。
void _collect(String text, Map<String, List<String>> into) {
  for (final match in RegExp(r'(?<![@\w])([A-Z]\w*)\(').allMatches(text)) {
    final name = match.group(1)!;
    if (name == 'Action') continue;
    final params = <String>[];
    var depth = 0;
    var start = match.end;
    for (var at = match.end; at < text.length; at++) {
      final char = text[at];
      if ('([{'.contains(char)) depth++;
      if (depth == 0 && (char == ',' || char == ')')) {
        final param = text.substring(start, at).trim();
        if (param.isNotEmpty) params.add(param);
        start = at + 1;
        if (char == ')') break;
      }
      if (')]}'.contains(char)) depth--;
    }
    into[name] = params;
  }
}
