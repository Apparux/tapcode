// 搬自 web/src/agentNative.test.ts 的「settings.json 的每一項」與「權限規則」（同樣的預期值；認證與 config.toml 的部分做
// 設定 → Agent 時再搬）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/claude_permissions.dart';
import 'package:tap_code/logic/agent_native.dart';

void main() {
  group('settings.json 的每一項', () {
    test('空的當成 {}，讀不懂或不是物件的是 null', () {
      expect(parseSettings(''), <String, dynamic>{});
      expect(parseSettings('{"model":"opus"}'), {'model': 'opus'});
      expect(parseSettings('{'), isNull);
      expect(parseSettings('[1]'), isNull);
    });

    test('寫一個值不動其他的鍵與順序，拿掉後空了的物件也拿掉', () {
      final settings = <String, dynamic>{
        'model': 'opus',
        'env': {'A': '1'},
        'theme': 'dark',
      };
      final added = setPath(settings, ['env', 'ANTHROPIC_BASE_URL'], 'https://relay.example');
      expect(added.keys.toList(), ['model', 'env', 'theme']);
      expect(added['env'], {'A': '1', 'ANTHROPIC_BASE_URL': 'https://relay.example'});
      // 原本的不變。
      expect(settings['env'], {'A': '1'});
      final removed = setPath(setPath(added, ['env', 'A'], null), ['env', 'ANTHROPIC_BASE_URL'], '');
      expect(removed, {'model': 'opus', 'theme': 'dark'});
      expect(setPath({}, ['permissions', 'defaultMode'], 'plan'), {
        'permissions': {'defaultMode': 'plan'},
      });
      expect(getText({'alwaysThinkingEnabled': true}, ['alwaysThinkingEnabled']), 'true');
      expect(settingsText({'model': 'opus'}), '{\n  "model": "opus"\n}\n');
    });
  });

  group('權限規則', () {
    final settings = <String, dynamic>{
      'model': 'opus',
      'permissions': {
        'allow': ['Bash(npm test:*)'],
        'deny': ['Read(./.env)'],
        'defaultMode': 'plan',
      },
    };

    test('照種類讀，不是字串的不算', () {
      expect(rulesOf(settings, RuleKind.allow), ['Bash(npm test:*)']);
      expect(rulesOf(settings, RuleKind.ask), isEmpty);
      expect(
        rulesOf({
          'permissions': {
            'allow': ['A', 3],
          },
        }, RuleKind.allow),
        ['A'],
      );
    });

    test('加一條：已經有的不重複，另外兩種裡的拿掉', () {
      final added = withRule(settings, RuleKind.allow, ' WebFetch(domain:github.com) ');
      expect(rulesOf(added, RuleKind.allow), ['Bash(npm test:*)', 'WebFetch(domain:github.com)']);
      expect(withRule(added, RuleKind.allow, 'Bash(npm test:*)'), added);
      // 從拒絕改成允許。
      final moved = withRule(settings, RuleKind.allow, 'Read(./.env)');
      expect(rulesOf(moved, RuleKind.deny), isEmpty);
      expect(rulesOf(moved, RuleKind.allow), ['Bash(npm test:*)', 'Read(./.env)']);
      expect(getText(moved, ['permissions', 'defaultMode']), 'plan');
    });

    test('拿掉最後一條時清單與 permissions 也拿掉', () {
      final removed = withoutRule(
        withoutRule(settings, RuleKind.allow, 'Bash(npm test:*)'),
        RuleKind.deny,
        'Read(./.env)',
      );
      expect(removed, {
        'model': 'opus',
        'permissions': {'defaultMode': 'plan'},
      });
      expect(
        withoutRule(
          {
            'permissions': {
              'allow': ['A'],
            },
          },
          RuleKind.allow,
          'A',
        ),
        <String, dynamic>{},
      );
    });

    test('額外的目錄', () {
      final added = withDirectory({}, '/data/shared');
      expect(directoriesOf(added), ['/data/shared']);
      expect(withDirectory(added, '/data/shared'), added);
      expect(withoutDirectory(added, '/data/shared'), <String, dynamic>{});
    });
  });
}
