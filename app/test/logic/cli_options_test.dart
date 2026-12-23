// 搬自 web/src/cliOptions.test.ts：每一項都搬了，同樣的預期值（新会话頁開始時的 startArgs、fastSupported、
// fastByDefault、options.configured 與 CODEX_START_MODES 在新會話首頁接上時一起搬）。
// 另外加了 AgentModels.fromJson 讀後端回應的一項（網頁端直接用 JSON，沒有這一層），與網頁端適配器裡新会话頁的
// 選項（startModes、startEfforts、keepsEffort、fastNote）照網頁端程式寫的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/claude_options.dart';
import 'package:tap_code/cli/codex_options.dart';
import 'package:tap_code/cli/index.dart';
import 'package:tap_code/logic/option_slider.dart' show OptionItem;

String? claudeConfigured(AgentModels list) => cliOf('claude')!.options!.configured(list);

const list = AgentModels(
  models: [
    AgentModel(
      id: 'gpt-a',
      name: 'GPT-A',
      description: 'newest',
      efforts: [
        (id: 'low', description: null),
        (id: 'ultra', description: 'Delegates'),
        (id: 'odd', description: 'Own words'),
      ],
      defaultEffort: 'low',
    ),
    AgentModel(id: 'gpt-b', name: 'GPT-B', efforts: [(id: 'medium', description: null)], defaultEffort: 'medium'),
  ],
  defaults: AgentDefaults(model: 'gpt-b', modelName: 'GPT-B'),
);

List<String> values(List<OptionItem> items) => items.map((item) => item.value).toList();

void main() {
  group('Codex 開始時的模型與推理強度', () {
    test('默认模型在最前面，說明是 Codex 設定裡的模型', () {
      final options = codexModels(list);
      expect(values(options), ['default', 'gpt-a', 'gpt-b']);
      expect(options[0].description, contains('GPT-B'));
      expect(values(codexModels(null)), ['default']);
    });

    test('推理強度跟著選的模型列，默认照設定、沒設定照模型自己的預設', () {
      expect(values(codexEfforts(list, 'gpt-a')), ['auto', 'low', 'ultra', 'odd']);
      // 認得的強度用中文說明，不認得的用 Codex 自己的。
      expect(codexEfforts(list, 'gpt-a')[3].description, 'Own words');
      expect(codexEfforts(list, 'gpt-a')[0].description, contains('Low'));
      // 默认模型：用設定裡那個模型支援的強度。
      expect(values(codexEfforts(list, 'default')), ['auto', 'medium']);
      // 讀不到清單：只有每個模型都有的三種。
      expect(values(codexEfforts(null, 'default')), ['auto', 'low', 'medium', 'high']);
    });

    test('自訂供應者的模型沒列出支援的強度：照每個模型都有的三種列，不只剩「默认」', () {
      const proxied = AgentModels(
        models: [
          AgentModel(id: 'astra/gpt-6.3-astra', name: 'GPT-6.3-Astra'),
          AgentModel(id: 'gpt-b', name: 'GPT-B', efforts: [(id: 'medium', description: null)]),
        ],
      );
      expect(values(codexEfforts(proxied, 'astra/gpt-6.3-astra')), ['auto', 'low', 'medium', 'high']);
      expect(values(codexEfforts(proxied, 'gpt-b')), ['auto', 'medium']);
      expect(const CodexOptions().keepsEffort(proxied, 'astra/gpt-6.3-astra', 'high'), isTrue);
    });

    test('找會話現在用的模型：照 id（經代理的去掉路由）或顯示的名稱', () {
      const proxied = AgentModels(
        models: [
          AgentModel(id: 'sub2/gpt-6.1-sol', name: 'GPT-6.1 Sol'),
          AgentModel(id: 'sub2/deepseek-v4-pro', name: 'DeepSeek V4 Pro'),
        ],
      );
      // 紀錄裡寫的是沒有路由的 id。
      expect(findCodexModel(proxied, (id: 'gpt-6.1-sol', name: null))?.name, 'GPT-6.1 Sol');
      expect(findCodexModel(proxied, (id: 'sub2/deepseek-v4-pro', name: null))?.name, 'DeepSeek V4 Pro');
      // 選項列照 id 寫的名稱（GPT-6.1-Sol）與清單的寫法（GPT-6.1 Sol）算同一個。
      expect(findCodexModel(proxied, (id: 'other', name: 'GPT-6.1-Sol'))?.id, 'sub2/gpt-6.1-sol');
      expect(findCodexModel(proxied, (id: null, name: 'gpt-9')), isNull);
      expect(findCodexModel(null, (id: 'gpt-6.1-sol', name: null)), isNull);
    });

    test('Codex 權限選單上的名稱對應權限模式', () {
      expect(codexPermissionOf('Full Access'), 'full-access');
      expect(codexPermissionOf('Read Only'), 'read-only');
      expect(codexPermissionOf('Ask for approval'), 'on-request');
      expect(codexPermissionOf('Approve for me'), 'auto-review');
      expect(codexPermissionOf('Agent'), isNull);
    });

    test('會話裡的推理強度滑桿：照現在的模型列，沒有默认，現在那一級照強弱排進去', () {
      expect(values(codexSessionEfforts(list, (id: 'gpt-a', name: null))), ['low', 'ultra', 'odd']);
      // 剛在 /model 換過、紀錄還沒寫：照顯示的名稱找（不分大小寫）。
      expect(values(codexSessionEfforts(list, (id: null, name: 'gpt-b'))), ['medium']);
      // id 對不上（例如經代理）時也照名稱找。
      expect(values(codexSessionEfforts(list, (id: 'proxy-x', name: 'GPT-A'))), ['low', 'ultra', 'odd']);
      // 讀不到清單或找不到模型：每個模型都有的三種，現在用的 xhigh 排在 high 後面。
      expect(values(codexSessionEfforts(null, (id: 'gpt-z', name: null), 'xhigh')), ['low', 'medium', 'high', 'xhigh']);
      expect(values(codexSessionEfforts(null, (id: null, name: null), 'minimal')), [
        'minimal',
        'low',
        'medium',
        'high',
      ]);
      // 名稱照強度的寫法，說明用中文。
      final low = codexSessionEfforts(list, (id: 'gpt-a', name: null)).first;
      expect(low.label, 'Low');
      expect(low.description, contains('快速'));
    });

    test('選了模型就用 -m 帶上', () {
      expect(startArgs('codex', const StartOptions(model: 'gpt-a', effort: 'ultra')), [
        '-m',
        'gpt-a',
        '-c',
        'model_reasoning_effort="ultra"',
      ]);
      expect(startArgs('codex', const StartOptions()), isEmpty);
    });
  });

  test('同一模型經不同供應商路由時，完整 ID 優先，不混用強度上限', () {
    const routed = AgentModels(
      models: [
        AgentModel(id: 'first/gpt-6.2', name: 'First', efforts: [(id: 'high', description: null)]),
        AgentModel(
          id: 'second/gpt-6.2',
          name: 'Second',
          efforts: [(id: 'high', description: null), (id: 'ultra', description: null)],
        ),
      ],
    );
    expect(values(codexSessionEfforts(routed, (id: 'second/gpt-6.2', name: 'First'), 'high')), ['high', 'ultra']);
    expect(values(codexEfforts(routed, 'second/gpt-6.2')), ['auto', 'high', 'ultra']);
  });

  group('速度', () {
    const codex = AgentModels(
      models: [
        AgentModel(
          id: 'sub2/gpt-6.1-sol',
          name: 'GPT-6.1 Sol',
          speeds: [AgentSpeed(id: 'priority', name: 'Fast', description: '1.5x speed, increased usage')],
        ),
        AgentModel(id: 'gpt-6-sol', name: 'GPT-6-Sol', speeds: [], defaultSpeed: 'priority'),
        AgentModel(id: 'deepseek', name: 'DeepSeek'),
      ],
      defaults: AgentDefaults(model: 'gpt-6.1-sol'),
    );

    test('看得出哪個模型能開快速模式，默认模型照設定裡的那個', () {
      expect(fastSupported('codex', codex, 'default'), true);
      expect(fastSupported('codex', codex, 'deepseek'), false);
      expect(fastSupported('codex', codex, 'unknown'), isNull);
      expect(fastSupported('codex', null, 'gpt-6-sol'), isNull);
      const claude = AgentModels(
        models: [
          AgentModel(
            id: 'opus',
            name: 'Opus',
            speeds: [AgentSpeed(id: 'fast', name: 'Fast')],
          ),
          AgentModel(id: 'sonnet', name: 'Sonnet'),
        ],
      );
      expect(fastSupported('claude', claude, 'opus'), true);
      expect(fastSupported('claude', claude, 'sonnet'), false);
      expect(fastSupported('claude', claude, 'opusplan'), isNull);
      // 不帶 --model 時用 settings.json 存的模型（別名或完整名稱）。
      const opus = AgentModel(
        id: 'opus',
        name: 'Opus',
        speeds: [AgentSpeed(id: 'fast', name: 'Fast')],
        resolved: 'claude-opus-5-5',
      );
      expect(
        fastSupported(
          'claude',
          const AgentModels(
            models: [opus],
            defaults: AgentDefaults(model: 'opus'),
          ),
          'default',
        ),
        true,
      );
      expect(
        fastSupported(
          'claude',
          const AgentModels(
            models: [opus],
            defaults: AgentDefaults(model: 'claude-opus-5-5'),
          ),
          'default',
        ),
        true,
      );
    });

    test('不帶 --model 時寫出 Claude Code 設定裡的模型', () {
      const list = AgentModels(
        models: [AgentModel(id: 'opus', name: 'Opus', description: 'Opus 5.5 · Best', resolved: 'claude-opus-5-5')],
        defaults: AgentDefaults(model: 'opus'),
      );
      expect(claudeConfigured(list), '照 Claude Code 的设置：Opus 5.5');
      expect(
        claudeConfigured(
          AgentModels(
            models: list.models,
            defaults: const AgentDefaults(model: 'claude-x'),
          ),
        ),
        '照 Claude Code 的设置：claude-x',
      );
      expect(claudeConfigured(const AgentModels()), isNull);
    });

    test('不指定時照 CLI 的設定，Codex 沒設定時照模型自己的預設', () {
      expect(fastByDefault('claude', const AgentModels(defaults: AgentDefaults(speed: 'fast')), 'default'), true);
      expect(fastByDefault('claude', const AgentModels(), 'opus'), false);
      expect(fastByDefault('codex', codex, 'gpt-6-sol'), true);
      expect(fastByDefault('codex', codex, 'default'), false);
      expect(
        fastByDefault(
          'codex',
          AgentModels(
            models: codex.models,
            defaults: const AgentDefaults(speed: 'standard'),
          ),
          'gpt-6-sol',
        ),
        false,
      );
    });

    test('開始時的速度：Claude Code 用 --fast-mode，Codex 用 service_tier', () {
      expect(startArgs('claude', const StartOptions(speed: 'fast')), ['--fast-mode', 'on']);
      expect(startArgs('claude', const StartOptions(speed: 'standard')), ['--fast-mode', 'off']);
      expect(startArgs('codex', const StartOptions(speed: 'fast')), ['-c', 'service_tier="fast"']);
      expect(startArgs('codex', const StartOptions(speed: 'standard')), ['-c', 'service_tier="default"']);
      expect(startArgs('codex', const StartOptions(speed: 'auto')), isEmpty);
    });

    test('速度的說明翻成中文，不認得的照原文', () {
      expect(speedNote('1.5x speed, increased usage'), '速度约为标准的 1.5 倍，用量更多');
      expect(speedNote('2x speed'), '速度约为标准的 2 倍');
      expect(speedNote('Priority processing'), 'Priority processing');
      expect(speedNote(), isNull);
    });
  });

  group('Claude Code 的模型清單', () {
    test('照它自己的清單與順序，名稱後面是它的說明，最後是 Opus 规划 + Sonnet 执行', () {
      final options = claudeModels(
        const AgentModels(
          models: [
            AgentModel(
              id: 'default',
              name: 'Default (recommended)',
              description: 'Sonnet 5.5 · Efficient for routine tasks',
            ),
            AgentModel(id: 'opus', name: 'Opus', description: 'Opus 5.5 · Best for everyday'),
            AgentModel(id: 'sonnet', name: 'Sonnet', description: 'Sonnet 5.5 · Efficient'),
          ],
        ),
      );
      expect(values(options), ['default', 'opus', 'sonnet', 'opusplan']);
      expect(options[0].label, '默认模型');
      expect(options[0].detail, 'Sonnet 5.5 · Efficient for routine tasks');
      expect(options[3].detail, 'Opus 5.5 规划，Sonnet 5.5 执行');
    });

    test('問不到清單時用內建的別名，說明照舊', () {
      final options = claudeModels(const AgentModels());
      expect(values(options), contains('opus'));
      expect(options.every((item) => item.detail == item.description), true);
    });
  });

  group('Codex 開始時的權限', () {
    test('跟它 /permissions 選單同樣的名稱，Approve for me 帶 --approve-for-me', () {
      expect(startArgs('codex', const StartOptions(mode: 'auto')), [
        '--sandbox',
        'workspace-write',
        '--ask-for-approval',
        'on-request',
      ]);
      expect(startArgs('codex', const StartOptions(mode: 'auto-review')), ['--approve-for-me']);
      expect(startArgs('codex', const StartOptions(mode: 'full-access')), [
        '--sandbox',
        'danger-full-access',
        '--ask-for-approval',
        'never',
      ]);
      String? label(String value) =>
          codexStartModes.where((entry) => entry.item.value == value).firstOrNull?.item.label;
      // 舊的寫法 auto 就是 Codex 的 Ask for approval（workspace-write + on-request）。
      expect(label('auto'), 'Ask for approval');
      expect(label('auto-review'), 'Approve for me');
      expect(codexStartModes.where((entry) => entry.item.value == 'full-access').first.item.danger, isNotNull);
    });
  });

  group('Claude Code 的開始選項', () {
    test('審批模式、模型、思考強度都用啟動參數（思考強度只管這次會話）', () {
      expect(startArgs('claude', const StartOptions(mode: 'plan', model: 'opus', effort: 'max')), [
        '--permission-mode',
        'plan',
        '--model',
        'opus',
        '--effort',
        'max',
      ]);
      expect(startArgs('claude', const StartOptions()), isEmpty);
    });

    test('「默认」照 Claude Code 的設定不帶參數；Manual 明確帶 default，Auto mode 帶 auto', () {
      List<String> mode(String value) => startArgs('claude', StartOptions(mode: value));
      expect(mode('default'), isEmpty);
      expect(mode('manual'), ['--permission-mode', 'default']);
      expect(mode('auto'), ['--permission-mode', 'auto']);
      expect(mode('acceptEdits'), ['--permission-mode', 'acceptEdits']);
    });
  });

  // 網頁端沒有這幾個的測試（寫在適配器的 options 裡）；照網頁端的程式寫的預期值。
  group('新会话頁的選項（網頁端適配器的 options）', () {
    test('Claude Code 的審批模式：默认照 Claude Code 的設定，配置裡設了寫「照配置」；名稱照它自己的英文', () {
      final options = cliOf('claude')!.options!;
      final modes = options.startModes();
      expect(values(modes), ['default', 'manual', 'acceptEdits', 'plan', 'auto']);
      expect([for (final item in modes) item.label], ['默认', 'Manual', 'Accept edits', 'Plan mode', 'Auto mode']);
      expect(modes[0].description, '照 Claude Code 的设置；没设置时新版是 Auto mode');
      expect(modes[1].description, '改文件、执行命令前先问你');
      expect(modes[4].description, '安全的操作自动执行，有风险的会拦下；模型不支持时改用 Manual');
      expect(options.startModes('plan')[0].description, '照配置：Plan mode');
      expect(options.modeName('manual'), 'Manual');
      expect(options.modeName('default', short: true), '默认');
    });

    test('Claude Code 的思考強度：默认照它自己的預設，配置裡設了寫「照配置」；換模型時強度照舊', () {
      final options = cliOf('claude')!.options!;
      final efforts = options.startEfforts(null, 'default');
      expect(values(efforts), ['auto', 'low', 'medium', 'high', 'xhigh', 'max']);
      expect(efforts[0].label, '默认');
      expect(efforts[0].description, '照 Claude Code 的默认（Opus 5.5 是 Medium）');
      expect(efforts[4].label, 'Extra high');
      expect(options.startEfforts(null, 'default', 'max')[0].description, '照配置：Max');
      expect(options.keepsEffort(null, 'haiku', 'max'), true);
      expect(options.fastNote(null, 'opus'), '最多快 2.5 倍，单价更高；仅 Opus');
    });

    test('Codex 的權限與推理強度：默认照 Codex 自己的設定；換了模型、沒有原本那一級時回到默认', () {
      final options = cliOf('codex')!.options!;
      final modes = options.startModes();
      expect(values(modes), ['default', 'auto', 'auto-review', 'full-access', 'read-only']);
      expect(modes[0].description, '照 Codex 自己的设置');
      expect(options.startModes('read-only')[0].description, '照配置：Read only');
      expect(options.modeName('auto'), 'Ask for approval');
      expect(options.modeName('unknown'), 'unknown');
      expect(options.startEfforts(list, 'gpt-a', 'high')[0].description, '照配置：High');
      expect(options.keepsEffort(list, 'gpt-b', 'ultra'), false);
      expect(options.keepsEffort(list, 'gpt-a', 'ultra'), true);
      expect(options.configured(list), isNull);
    });

    test('Codex 快速模式的說明照模型目錄（翻成中文），沒有時用通用的', () {
      const speedy = AgentModels(
        models: [
          AgentModel(
            id: 'gpt-x',
            name: 'GPT-X',
            speeds: [AgentSpeed(id: 'priority', name: 'Fast', description: '1.5x speed, increased usage')],
          ),
        ],
      );
      final options = cliOf('codex')!.options!;
      expect(options.fastNote(speedy, 'gpt-x'), '速度约为标准的 1.5 倍，用量更多');
      expect(options.fastNote(speedy, 'other'), '速度更快，用量更多');
    });
  });

  group('AgentModels.fromJson', () {
    test('讀 GET /agents/<CLI>/models 的回應：沒送的欄位照網頁端是沒有', () {
      final parsed = AgentModels.fromJson({
        'models': [
          {
            'id': 'sub2/gpt-6.1-sol',
            'name': 'GPT-6.1 Sol',
            'description': 'Latest',
            'efforts': [
              {'id': 'low'},
              {'id': 'ultra', 'description': 'Delegates'},
            ],
            'defaultEffort': 'medium',
            'speeds': [
              {'id': 'priority', 'name': 'Fast', 'description': '1.5x speed, increased usage'},
            ],
            'defaultSpeed': 'priority',
          },
          {'id': 'opus', 'name': 'Opus', 'efforts': [], 'resolved': 'claude-opus-5-5'},
        ],
        'default': {'model': 'gpt-6.1-sol', 'modelName': 'GPT-6.1 Sol', 'effort': null, 'speed': 'fast'},
      });
      final first = parsed.models[0];
      expect(first.efforts, [(id: 'low', description: null), (id: 'ultra', description: 'Delegates')]);
      expect(first.defaultEffort, 'medium');
      expect(first.speeds?.single.name, 'Fast');
      expect(first.defaultSpeed, 'priority');
      expect(parsed.models[1].speeds, isNull);
      expect(parsed.models[1].resolved, 'claude-opus-5-5');
      expect(parsed.defaults?.model, 'gpt-6.1-sol');
      expect(parsed.defaults?.effort, isNull);
      expect(parsed.defaults?.speed, 'fast');
      expect(AgentModels.fromJson({'models': []}).defaults, isNull);
    });
  });

  // 網頁端沒有這幾個函式的測試（寫在適配器的 session 裡）；照網頁端的程式寫的預期值。
  group('會話裡的選項（網頁端適配器的 session）', () {
    test('Claude Code 的審批模式：用跳過權限的參數啟動才有 Bypass permissions，現在的模式不在裡面時加上', () {
      expect(values(claudeSessionModes(['--model', 'opus'])), ['default', 'acceptEdits', 'plan', 'auto']);
      final bypass = claudeSessionModes(['--dangerously-skip-permissions']);
      expect(values(bypass).last, 'bypassPermissions');
      expect(bypass.last.label, 'Bypass permissions');
      expect(bypass.last.danger, claudeBypassWarning);
      expect(values(claudeSessionModes([], 'dontAsk')).last, 'dontAsk');
      expect(claudeSessionModes([]).first.description, '改文件、执行命令前先问你');
    });

    test('Claude Code 的思考強度：現在的不在清單裡時放在最前面', () {
      expect(values(claudeSessionEfforts('high')), claudeEfforts);
      expect(values(claudeSessionEfforts('ultracode')).first, 'ultracode');
      expect(claudeSessionEfforts('xhigh')[4].label, 'Extra high');
      // 網頁端沒有強度時是空字串，照樣放在最前面。
      expect(values(claudeSessionEfforts(null)).first, '');
    });

    test('Claude Code 目前的模型對應哪個別名：剛選過的優先，其次看名稱', () {
      final options = claudeModels(null);
      expect(claudeModelAlias('Opus 5.5', options), 'opus');
      expect(claudeModelAlias('Opus 5.5', options, 'opusplan'), 'opusplan');
      expect(claudeModelAlias('Opus 5.5', options, 'unknown'), 'opus');
      expect(claudeModelAlias('GPT-5.5', options), isNull);
    });

    test('Codex 會話現在的模型與換模型時留哪一級推理強度', () {
      expect(codexModelNow(override: 'GPT-6.1 Sol', status: 'gpt-5.5', name: 'GPT-5.5'), (
        id: null,
        name: 'GPT-6.1 Sol',
      ));
      expect(codexModelNow(status: 'gpt-5.5', name: 'GPT-5.5'), (id: 'gpt-5.5', name: 'GPT-5.5'));
      final picked = list.models[0];
      expect(codexKeptEffort(picked, 'ultra'), 'ultra');
      expect(codexKeptEffort(picked, 'xhigh'), 'low');
      expect(codexKeptEffort(picked, null), 'low');
    });
  });
}
