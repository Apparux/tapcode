import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/agy_permissions.dart';

void main() {
  test('讀寫 Antigravity settings.json 的 permissions 規則並自動去重與互斥移動', () {
    var settings = <String, dynamic>{'agentMode': 'auto'};
    settings = agyWithRule(settings, RuleKind.allow, 'git status', asCommandIfBare: true);
    settings = agyWithRule(settings, RuleKind.allow, 'command(cargo test)');
    settings = agyWithRule(settings, RuleKind.deny, 'command(rm -rf)');
    expect(agyRulesOf(settings, RuleKind.allow), ['command(git status)', 'command(cargo test)']);
    expect(agyRulesOf(settings, RuleKind.deny), ['command(rm -rf)']);
    expect(agyRuleCounts(settings), '允许 2 · 拒绝 1');
    expect(agyRuleTotal(settings), 3);
    expect(agyHasDenyRule(settings, 'rm -rf'), isTrue);

    // 同一條規則改為 ask 時，會從 allow 移除並進入 ask，且保留其餘設定鍵。
    settings = agyWithRule(settings, RuleKind.ask, 'command(git status)');
    expect(agyRulesOf(settings, RuleKind.allow), ['command(cargo test)']);
    expect(agyRulesOf(settings, RuleKind.ask), ['command(git status)']);
    expect(settings['agentMode'], 'auto');

    // 移除最後一條規則後不殘留空陣列。
    settings = agyWithoutRule(settings, RuleKind.ask, 'command(git status)');
    expect(agyRulesOf(settings, RuleKind.ask), isEmpty);
    expect((settings['permissions'] as Map).containsKey('ask'), isFalse);
  });

  test('智慧提取單一、子命令、遠端 SSH 與複合鏈式命令的前綴規則', () {
    final cargo = agyCommandRuleSuggestions('cargo test --lib cpa:: -- --nocapture');
    expect(cargo.needsExactOrRegex, isFalse);
    expect(cargo.risky, isFalse);
    expect(cargo.suggestions.first.rules, ['command(cargo test)']);
    expect(cargo.suggestions[1].rules, ['command(cargo)']);

    final npm = agyCommandRuleSuggestions('npm run build --watch');
    expect(npm.suggestions.first.rules, ['command(npm run build)']);
    expect(npm.suggestions[1].rules, ['command(npm run)']);

    final ssh = agyCommandRuleSuggestions("ssh build-01 'cd /srv/projects/demo && cargo fmt'");
    expect(ssh.suggestions.first.rules, ['command(ssh build-01)']);
    expect(ssh.suggestions[1].rules, ['command(ssh)']);

    final gitDir = agyCommandRuleSuggestions('git -C /repo status -s && git -C /repo diff --stat');
    expect(gitDir.suggestions.first.rules, ['command(git -C /repo status)', 'command(git -C /repo diff)']);
    expect(gitDir.suggestions[1].rules, ['command(git)']);

    final wrapped = agyCommandRuleSuggestions('PATH=/opt/flutter/bin:\$PATH env flutter analyze --no-pub');
    expect(wrapped.suggestions.first.rules, ['command(flutter analyze)']);
    expect(wrapped.suggestions[1].rules, ['command(flutter)']);
  });

  test('偵測高風險命令與禁止前綴比對的指令替換語法', () {
    final risky = agyCommandRuleSuggestions('rm -rf /tmp/foo');
    expect(risky.risky, isTrue);
    expect(risky.suggestions.every((s) => s.risky), isTrue);

    final sub = agyCommandRuleSuggestions(r'git log $(whoami)');
    expect(sub.needsExactOrRegex, isTrue);
    expect(sub.suggestions.any((s) => s.rules.any((r) => r.startsWith('command(regex:'))), isTrue);
  });
}
