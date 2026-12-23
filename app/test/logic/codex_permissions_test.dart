// 搬自 web/src/cli/codex/permissions.test.ts（同樣的資料與預期值；withoutRule 在這裡叫 withoutPrefixRule）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/codex_permissions.dart';

// Codex 0.166 選「不再询问」時寫的（這台實際有的一行），加上手寫的幾種。
const file = '''prefix_rule(pattern=["tailscale", "status"], decision="allow")
prefix_rule(pattern=["npm", "run", "test"], decision="allow")
# 手寫的註解
prefix_rule(pattern=["git", ["status", "diff"]], decision="prompt")
network_rule(host="api.github.com", protocol="https", decision="allow", justification="gh")
prefix_rule(
    pattern=["rm"],
    decision="forbidden",
)
''';

void main() {
  group('Codex 批准過的命令', () {
    test('一行一條讀出命令的開頭與決定，可以互換的寫成 a | b', () {
      final (:rules, :others) = prefixRules(file);
      expect(
        [for (final rule in rules) (rule.prefix, rule.decision)],
        [('tailscale status', 'allow'), ('npm run test', 'allow'), ('git status | diff', 'prompt')],
      );
      // network_rule 與跨行的 prefix_rule 到原文裡看。
      expect(others, 2);
    });

    test('沒寫 decision 是允許，讀不懂的不算', () {
      final rule = prefixRule('prefix_rule(pattern=["ls"])');
      expect((rule?.prefix, rule?.decision), ('ls', 'allow'));
      expect(prefixRule('prefix_rule(pattern=["ls"'), isNull);
      expect(prefixRule("prefix_rule(pattern=['ls'])"), isNull);
      expect(prefixRule('prefix_rule(pattern=[])'), isNull);
    });

    test('拿掉一條照那一行的文字找，其他行原樣', () {
      final next = withoutPrefixRule(file, 'prefix_rule(pattern=["npm", "run", "test"], decision="allow")');
      expect(next, isNot(contains('"npm"')));
      expect(next, contains('tailscale'));
      expect(next.split('\n').length, file.split('\n').length - 1);
      expect(withoutPrefixRule(file, 'prefix_rule(pattern=["nope"])'), file);
    });
  });
}
