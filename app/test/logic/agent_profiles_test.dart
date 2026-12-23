// 搬自 web/src/agentProfiles.test.ts：同一批案例、同樣的預期值（新會話首頁用到的 hasStartOptions、effortChoices、
// modeChoices、modelSuggestions、profileDefaults、profileParts、pickProfile，與設定 → Agent 的「多组配置」用的
// connectionFields、secretName、modelFields、agentSwitches、profileFacts、argsProvider、withProvider）。另外加上
// web/src/AgentNative.tsx 的 currentValue、shadowedBy。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart' show Session;
import 'package:tap_code/logic/agent_profiles.dart';

/// 網頁端的 Agent：配置照後端 /info 的寫法。
final claude = <String, dynamic>{
  'id': 'claude',
  'available': true,
  'executable': '/usr/bin/claude',
  'defaultProfile': 'relay',
  'profiles': [
    {'id': 'default', 'name': '默认'},
    {
      'id': 'relay',
      'name': '中转站',
      'env': ['ANTHROPIC_BASE_URL', 'ANTHROPIC_AUTH_TOKEN'],
      'args': ['--add-dir', '/data'],
      'model': 'opus',
      'effort': 'max',
      'mode': 'plan',
    },
  ],
};

List<String> values(List<({String value, String label})> items) => [for (final item in items) item.value];

void main() {
  group('配置', () {
    test('只有 Claude Code、Codex 有模型、强度与审批模式；各自的选项', () {
      expect([hasStartOptions('claude'), hasStartOptions('codex'), hasStartOptions('gemini')], [true, true, false]);
      expect(values(effortChoices('claude')), contains('max'));
      expect(values(effortChoices('codex')), contains('minimal'));
      expect(values(modeChoices('claude')), ['manual', 'acceptEdits', 'plan', 'auto', 'dontAsk']);
      // Codex：照它 /permissions 的順序，不含 Full access。
      expect(values(modeChoices('codex')), ['auto', 'auto-review', 'read-only']);
      expect(modeChoices('codex')[0].label, 'Ask for approval');
      expect(values(modelSuggestions('claude')), contains('opus'));
      expect(
        modelSuggestions('codex', [(value: 'default', label: '默认模型'), (value: 'gpt-6.1-sol', label: 'GPT-6.1-Sol')]),
        [(value: 'gpt-6.1-sol', label: 'GPT-6.1-Sol')],
      );
    });

    test('摘要写环境变量的名称、启动参数与默认的模型、强度、审批模式', () {
      final relay = agentProfiles(claude)[1];
      expect(profileDefaults('claude', relay), ['Opus', 'Max', 'Plan mode']);
      expect(profileParts('claude', relay), [
        'ANTHROPIC_BASE_URL、ANTHROPIC_AUTH_TOKEN',
        '--add-dir /data',
        'Opus',
        'Max',
        'Plan mode',
      ]);
      // 环境变量多了只写几个；什么都没设时没有摘要。
      expect(profileParts('claude', const ProfileSummary(id: 'x', name: 'x', env: ['A', 'B', 'C'])), ['3 个环境变量']);
      expect(profileParts('claude', agentProfiles(claude)[0]), isEmpty);
    });

    test('没指定或找不到时用标着默认的那一组', () {
      expect(pickProfile(claude)?.name, '中转站');
      expect(pickProfile(claude, 'default')?.name, '默认');
      expect(pickProfile(claude, 'gone')?.name, '中转站');
      expect(pickProfile(null), isNull);
    });

    test('連線欄位：Claude Code、Codex 有地址、密鑰、代理，其他 CLI 只有代理', () {
      expect([for (final field in connectionFields('claude')) field.id], ['url', 'key', 'proxy']);
      // 密鑰可以換成另外幾種變數，第一個是預設的（Auth Token）；長期令牌寫明是 claude setup-token 生成的。
      expect(
        [for (final item in connectionFields('claude')[1].names) item.name],
        ['ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_API_KEY', 'CLAUDE_CODE_OAUTH_TOKEN'],
      );
      expect(
        [for (final item in connectionFields('claude')[1].names) item.label],
        ['Auth Token', 'API Key', '长期令牌（claude setup-token）'],
      );
      expect(
        [
          for (final field in connectionFields('codex'))
            for (final item in field.names) item.name,
        ],
        ['OPENAI_BASE_URL', 'OPENAI_API_KEY', 'HTTPS_PROXY'],
      );
      expect([for (final field in connectionFields('cli-1a2b')) field.id], ['proxy']);
    });

    test('看起來是密鑰的變數名稱（跟後端一樣）值預設遮起來', () {
      for (final name in [
        'ANTHROPIC_AUTH_TOKEN',
        'OPENAI_API_KEY',
        'api_key',
        'GITHUB_TOKEN',
        'MY_SECRET',
        'DEEPSEEK_KEY',
        'DB_PASSWORD',
        'GITHUB_PAT',
      ]) {
        expect(secretName(name), isTrue, reason: name);
      }
      for (final name in ['ANTHROPIC_BASE_URL', 'HTTPS_PROXY', 'TAP_TEST_MODE', 'KEYBOARD']) {
        expect(secretName(name), isFalse, reason: name);
      }
    });

    test('Claude Code 才有模型對應與開關', () {
      expect(
        [for (final field in modelFields('claude')) field.names.first.name],
        [
          'ANTHROPIC_DEFAULT_OPUS_MODEL',
          'ANTHROPIC_DEFAULT_SONNET_MODEL',
          'ANTHROPIC_DEFAULT_HAIKU_MODEL',
          'ANTHROPIC_DEFAULT_FABLE_MODEL',
          'CLAUDE_CODE_SUBAGENT_MODEL',
        ],
      );
      expect(
        [for (final item in agentSwitches('claude')) item.name],
        ['CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC', 'CLAUDE_CODE_ATTRIBUTION_HEADER'],
      );
      expect(modelFields('codex'), isEmpty);
      expect(agentSwitches('cli-1a2b'), isEmpty);
    });

    test('卡片只列這一組改了的，變數照實寫值', () {
      final facts = profileFacts(
        'claude',
        ProfileSummary.fromJson({
          'id': 'relay',
          'name': '中转站',
          'endpoint': 'relay.example',
          'key': '••••1234',
          'model': 'opus',
          'vars': [
            {'name': 'ANTHROPIC_BASE_URL', 'value': 'https://relay.example/v1', 'secret': false},
            {'name': 'ANTHROPIC_AUTH_TOKEN', 'value': '••••1234', 'secret': true},
            {'name': 'ANTHROPIC_DEFAULT_OPUS_MODEL', 'value': 'glm-4.6', 'secret': false},
            {'name': 'CLAUDE_CODE_ATTRIBUTION_HEADER', 'value': '0', 'secret': false},
            {'name': 'TAP_TEST_MODE', 'value': 'relay', 'secret': false},
          ],
        }),
      );
      expect(facts, [
        ('地址', 'relay.example'),
        ('密钥', '••••1234'),
        ('模型对应', 'Opus glm-4.6'),
        ('选项', '归属标识关'),
        ('新会话', 'Opus'),
        ('变量', 'TAP_TEST_MODE=relay'),
      ]);
      // 什麼都沒改的一組沒有東西可列（卡片寫「没有改动」）。
      expect(profileFacts('claude', const ProfileSummary(id: 'default', name: '默认')), isEmpty);
      // 變數多了只寫名稱。
      final many = profileFacts(
        'cli-1a2b',
        ProfileSummary(
          id: 'x',
          name: 'x',
          vars: [
            for (final name in ['A', 'B', 'C', 'D']) (name: name, value: '1', secret: false),
          ],
        ),
      );
      expect(many, [('变量', '4 个：A、B、C、D')]);
    });

    test('Codex 的供應者寫在啟動參數裡，換一個或拿掉', () {
      const args = '--search\n-c model_provider="magpie"';
      expect(argsProvider(args), 'magpie');
      expect(argsProvider('-c model_provider=backup'), 'backup');
      expect(argsProvider('--config=model_provider="x"'), 'x');
      expect(argsProvider('--search'), isNull);
      expect(withProvider(args, 'backup'), '--search\n-c model_provider="backup"');
      expect(withProvider(args, null), '--search');
      expect(withProvider('', 'openai'), '-c model_provider="openai"');
    });

    test('CLI 自己的設定：整理過的某一項、會蓋過配置的變數（只有 Claude Code）', () {
      final current = <String, dynamic>{
        'items': [
          {'id': 'model', 'label': '模型', 'value': 'opus'},
        ],
        'env': [
          {'name': 'ANTHROPIC_BASE_URL', 'value': 'https://settings.example.com', 'secret': false},
        ],
      };
      expect(currentValue(current, 'model'), 'opus');
      expect(currentValue(current, 'effort'), isNull);
      expect(currentValue(null, 'model'), isNull);
      expect(shadowedBy(current, 'claude', ['ANTHROPIC_BASE_URL ', 'HTTPS_PROXY']), ['ANTHROPIC_BASE_URL ']);
      expect(shadowedBy(current, 'codex', ['ANTHROPIC_BASE_URL']), isEmpty);
      expect(shadowedBy(null, 'claude', ['ANTHROPIC_BASE_URL']), isEmpty);
    });
  });

  group('使用此配置', () {
    Session session(
      String id, {
      String agent = 'claude',
      String status = 'running',
      String? profile = 'relay',
      String? parent,
      int? hiddenAt,
    }) => Session.fromJson({
      'id': id,
      'projectId': 'p1',
      'title': id,
      'agent': agent,
      'createdAt': 1,
      'status': status,
      'profile': ?profile,
      'parent': ?parent,
      'hiddenAt': ?hiddenAt,
    });

    test('一起切换的会话：这个 CLI 正在运行的，不含附属终端、藏起来的与已经用这一组的', () {
      final list = [
        session('a'),
        session('b', profile: null),
        session('c', profile: 'deepseek'),
        session('d', agent: 'codex'),
        session('e', status: 'exited'),
        session('f', parent: 'a'),
        session('g', hiddenAt: 5),
      ];
      expect([for (final item in profileSwitchTargets(list, 'claude', 'deepseek')) item.id], ['a', 'b']);
    });

    test('一键切换的结果（后端一次传回）：排定、设置相同、略过', () {
      expect(
        profileApplyResults({
          'sessions': [
            {'id': 'a', 'result': 'scheduled'},
            {'id': 'b', 'result': 'same'},
            {'id': 'c', 'result': 'skipped'},
            'not a map',
          ],
        }),
        {'a': ProfileApplyResult.scheduled, 'b': ProfileApplyResult.same, 'c': ProfileApplyResult.skipped},
      );
      expect(profileApplyResults({}), isEmpty);
    });

    test('接不回原来对话的 CLI（加进来的自订 CLI、终端）不列入', () {
      expect(profileSwitchTargets([session('t', agent: 'my-tool')], 'my-tool', 'p'), isEmpty);
      expect(profileSwitchTargets([session('s', agent: 'shell')], 'shell', 'p'), isEmpty);
      expect(
        [
          for (final item in profileSwitchTargets([session('x', agent: 'codex')], 'codex', 'p')) item.id,
        ],
        ['x'],
      );
    });
  });
}
