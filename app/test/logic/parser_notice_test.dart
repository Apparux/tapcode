// 搬自 web/src/parserApi.test.ts 的「會話欄的提示」：同一批案例、同樣的預期值；另外測忽略後記著的（ParserNotice.tsx 的
// dismiss：同一個 CLI 只記最新的一組、最多 20 組）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/parser_notice.dart';
import 'package:tap_code/logic/settings_nav.dart' show ParserBrief;

ParserBrief brief(String agent, [List<String> names = const []]) => (agent: agent, version: 1, at: 10, unknown: names);

void main() {
  test('會話欄的提示：有未識別的才提示；忽略的那一組不再提示，出現新的種類再提示', () {
    expect(parserNotice(null, const []), isNull);
    expect(parserNotice([brief('claude'), brief('codex')], const []), isNull);
    final first = brief('claude', ['b', 'a']);
    expect(parserNoticeKey(first), 'claude:a|b');
    expect(
      parserNotice([
        first,
        brief('codex', ['x']),
      ], const []),
      (agent: 'claude', count: 2, key: 'claude:a|b'),
    );
    // 忽略 Claude Code 這一組後輪到 Codex；Claude Code 多了一種時再提示。
    expect(
      parserNotice(
        [
          first,
          brief('codex', ['x']),
        ],
        const ['claude:a|b'],
      )?.agent,
      'codex',
    );
    expect(
      parserNotice(
        [
          brief('claude', ['a', 'b', 'c']),
        ],
        const ['claude:a|b'],
      )?.count,
      3,
    );
  });

  test('忽略：同一個 CLI 只記最新的一組，最多 20 組', () {
    final notice = parserNotice(
      [
        brief('claude', ['a', 'b', 'c']),
      ],
      const ['claude:a|b', 'codex:x'],
    )!;
    expect(dismissParserNotice(const ['claude:a|b', 'codex:x'], notice), ['codex:x', 'claude:a|b|c']);
    final many = [for (var index = 0; index < 25; index++) 'cli$index:x'];
    final kept = dismissParserNotice(many, notice);
    expect(kept.length, 20);
    expect(kept.first, 'cli6:x');
    expect(kept.last, 'claude:a|b|c');
  });
}
