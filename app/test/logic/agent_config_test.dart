// 搬自 web/src/agentConfig.test.ts（總覽每一列寫的）、agentNative.test.ts 的「認證照 Claude Code 的順序讀」與「config.toml
// 最上層的鍵」（parseEnv 的案例在 agent_launch_test.dart）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/claude_config.dart';
import 'package:tap_code/cli/claude_permissions.dart';
import 'package:tap_code/cli/codex_config.dart';
import 'package:tap_code/logic/agent_native.dart';

void main() {
  group('總覽每一列寫的', () {
    test('Claude Code：認證、模型、權限、環境變數、其他', () {
      final summary = claudeSummary({
        'model': 'opus',
        'effortLevel': 'high',
        'alwaysThinkingEnabled': true,
        'env': {
          'CLAUDE_CODE_OAUTH_TOKEN': 'oat',
          'HTTPS_PROXY': 'http://127.0.0.1:7890',
          'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1',
          'DISABLE_TELEMETRY': '1',
          'ANTHROPIC_DEFAULT_HAIKU_MODEL': 'glm-4.6-air',
        },
        'permissions': {
          'defaultMode': 'acceptEdits',
          'allow': ['A', 'B'],
          'deny': ['C'],
        },
        'language': '中文',
        'autoUpdatesChannel': 'stable',
      });
      expect(summary, (
        connection: '长期令牌 · 官方 · 代理 127.0.0.1:7890',
        model: 'opus · High · 总是思考 · 对应 1 个',
        permissions: '自动接受编辑 · 允许 2 · 拒绝 1',
        // 有自己那一頁的（令牌、代理、少發請求、模型對應）不算。
        env: '1 个',
        other: '中文 · 稳定版 · 少发请求',
      ));
      // 什麼都沒設：照預設的說。
      expect(claudeSummary({}), (connection: '登录的账号 · 官方', model: '默认', permissions: '每次询问', env: '未设置', other: '默认'));
      // Auth Token 接中轉站：寫主機。
      expect(
        claudeSummary({
          'env': {'ANTHROPIC_AUTH_TOKEN': 'k', 'ANTHROPIC_BASE_URL': 'https://user:pw@relay.example/v1'},
        }).connection,
        'Auth Token · relay.example',
      );
    });

    test('權限規則的個數只寫有的', () {
      expect(
        ruleCounts({
          'permissions': {
            'ask': ['x'],
          },
        }),
        '询问 1',
      );
      expect(ruleCounts({}), '');
    });

    test('Codex：供應者照清單寫名稱，沒設是官方', () {
      final current = <String, dynamic>{
        'providers': [
          {'id': 'magpie', 'name': 'Magpie', 'host': 'magpie.example', 'active': true},
        ],
      };
      const text =
          'model = "gpt-6.1-sol"\nmodel_provider = "magpie"\nmodel_reasoning_effort = "high"\napproval_policy = "never"\n';
      expect(codexSummary(text, current), (
        provider: 'Magpie · magpie.example',
        model: 'gpt-6.1-sol · High',
        approval: '从不询问',
      ));
      expect(codexSummary('', current), (provider: 'OpenAI（官方）', model: '默认', approval: '默认'));
    });
  });

  test('認證照 Claude Code 的順序讀，換一種只留它', () {
    final settings = <String, dynamic>{
      'env': {'CLAUDE_CODE_OAUTH_TOKEN': 'oat-1', 'ANTHROPIC_AUTH_TOKEN': 'relay-1', 'X': '1'},
    };
    // Auth Token 排在長期令牌前面。
    expect(claudeAuth(settings), (mode: ClaudeAuth.token, value: 'relay-1'));
    expect(claudeAuth({}), (mode: ClaudeAuth.login, value: ''));
    expect(withClaudeAuth(settings, ClaudeAuth.oauth, 'oat-2'), {
      'env': {'CLAUDE_CODE_OAUTH_TOKEN': 'oat-2', 'X': '1'},
    });
    expect(withClaudeAuth(settings, ClaudeAuth.login, ''), {
      'env': {'X': '1'},
    });
    expect(withClaudeAuth({}, ClaudeAuth.helper, '~/bin/key.sh'), {'apiKeyHelper': '~/bin/key.sh'});
  });

  test('其他環境變數：有自己那一頁的不列，不是字串的寫成 JSON', () {
    expect(
      otherEnv({
        'env': {'ANTHROPIC_BASE_URL': 'https://relay.example', 'DISABLE_TELEMETRY': '1', 'MAX_TOKENS': 32000},
      }),
      [('DISABLE_TELEMETRY', '1'), ('MAX_TOKENS', '32000')],
    );
    expect(otherEnv({'env': 'x'}), isEmpty);
  });

  group('config.toml 最上層的鍵', () {
    final text = [
      '# 我的設定',
      'model = "gpt-6.1-sol"',
      'model_provider = "magpie" # 中轉',
      '',
      '[model_providers.magpie]',
      'name = "Magpie"',
      'model = "not-top-level"',
      '',
    ].join('\n');

    test('只讀最上層的', () {
      expect(tomlTop(text, 'model'), 'gpt-6.1-sol');
      expect(tomlTop(text, 'model_provider'), 'magpie');
      expect(tomlTop(text, 'name'), '');
      expect(tomlTop("effort = 'high'\nnetwork = true", 'network'), 'true');
    });

    test('換掉、加在表格之前、拿掉，其他的行都不動', () {
      final changed = withTomlTop(text, 'model', 'gpt-6-luna');
      expect(changed.split('\n')[1], 'model = "gpt-6-luna"');
      expect(changed.split('\n')[6], 'model = "not-top-level"');
      final added = withTomlTop(text, 'approval_policy', 'never');
      expect(added.split('\n').sublist(0, 5), [
        '# 我的設定',
        'model = "gpt-6.1-sol"',
        'model_provider = "magpie" # 中轉',
        'approval_policy = "never"',
        '',
      ]);
      final removed = withTomlTop(text, 'model_provider', null);
      expect(removed.split('\n').any((line) => line.startsWith('model_provider =')), isFalse);
      expect(removed, contains('[model_providers.magpie]'));
      expect(withTomlTop('', 'model', 'gpt'), 'model = "gpt"\n');
      expect(withTomlTop('[tui]\nx = 1\n', 'model', 'gpt'), 'model = "gpt"\n[tui]\nx = 1\n');
    });
  });
}
