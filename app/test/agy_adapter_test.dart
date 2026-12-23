import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/api/stream.dart';
import 'package:tap_code/cli/agy.dart';
import 'package:tap_code/cli/session.dart';
import 'package:tap_code/cli/options.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/agent_kinds.dart';
import 'package:tap_code/logic/composer.dart';
import 'package:tap_code/logic/cross_review.dart' show reviewerFor;
import 'package:tap_code/logic/automations.dart' show automationModesOf;
import 'package:tap_code/logic/dispatch.dart' show freshArgs;
import 'package:tap_code/logic/session_actions.dart';
import 'package:tap_code/logic/session_list.dart' show blankSession;
import 'package:tap_code/logic/transcript.dart' show CliStatus;
import 'package:tap_code/pages/session/session_options.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/ui/icon.dart';

import 'cli_session_test.dart' show FakeDriver;
import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;
import 'reconnect_test.dart' show FakeApi;
import 'session_options_test.dart' show Space;
import 'agent_pages_test.dart' as settings;
import 'new_draft_test.dart' show DraftApi, FakeWorkspace, draft, pick, type;

class AgyDraftApi extends DraftApi {
  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path == '/agents/agy/models') {
      return <String, dynamic>{
        'default': {'model': 'test-model'},
        'models': [
          {
            'id': 'test-model',
            'name': '测试模型',
            'efforts': [
              {'id': 'low'},
              {'id': 'max'},
            ],
          },
        ],
      } as T;
    }
    return super.get<T>(path, wait: wait);
  }
}

const catalog = AgentModels(
  defaults: AgentDefaults(model: 'test-model'),
  models: [
    AgentModel(
      id: 'test-model',
      name: '测试模型',
      efforts: [(id: 'low', description: null), (id: 'max', description: '模型提供的强度')],
    ),
    AgentModel(id: 'another-model', name: '另一模型', efforts: [(id: 'high', description: null)]),
  ],
);

/// `agy models` 的完整標籤（每個強度一個標籤）。
const labels = AgentModels(
  models: [
    AgentModel(id: 'Gemini 4 Neon (High)', name: 'Gemini 4 Neon (High)'),
    AgentModel(id: 'Gemini 4 Neon (XHigh)', name: 'Gemini 4 Neon (XHigh)'),
    AgentModel(id: 'Gemini 4 Neon (Low)', name: 'Gemini 4 Neon (Low)'),
    AgentModel(id: 'Gemini 4 Carbon (High)', name: 'Gemini 4 Carbon (High)'),
    AgentModel(id: 'Gemini 4 Carbon (Low)', name: 'Gemini 4 Carbon (Low)'),
  ],
);

Session session(List<String> args, [String? conversation = 'thread-one']) => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'agent': 'agy',
  'args': args,
  'createdAt': 1,
  'status': 'exited',
  'agentSessionId': conversation,
});

void main() {
  test('恢復時優先保留原生狀態列最新思考強度', () {
    final last = agy.session!.lastSettings(
      override: const OptionOverride(),
      line: {
        'product': 'antigravity',
        'model': {'display_name': 'Gemini 4 Neon (High)', 'effort': 'high'},
      },
      status: CliStatus(effort: 'low'),
    );
    expect(last.effort, 'high');
  });

  test('Antigravity 登記為可讀紀錄與恢復的官方 agy，使用官方標誌與像素蜜蜂', () {
    expect(cliOf('agy')?.name, 'Antigravity');
    expect(kindOf('agy'), 'agy');
    expect(hasTranscript('agy'), isTrue);
    expect(resumes('agy'), isTrue);
    expect(terminalLike('agy'), isFalse);
    expect(agy.mark.asset, 'assets/brands/antigravity.png');
    expect(Mascot.named(agy.mascot), Mascot.antigravity);
    expect(Mascot.named('crab'), Mascot.crab);
    expect(Mascot.named('codex'), Mascot.codex);
    expect(forkPlan(session([])), isNull);
    expect(canReview('agy'), isFalse);
    expect(reviewerFor('agy', ['agy']), isNull);
    expect(reviewerFor('agy', ['agy', 'codex']), 'codex');
    expect(automationModesOf('agy'), isEmpty);
    expect(canAutomate('agy'), isFalse);
    expect(blankSession(session(['--conversation=thread-one'])), isFalse);
  });

  test('新會話參數依官方旗標，預設不帶參數，標準模式以空值明確覆蓋', () {
    expect(agy.options!.startArgs(const StartOptions()), isEmpty);
    expect(agy.options!.startArgs(const StartOptions(mode: 'manual')), ['--mode=']);
    expect(agy.options!.startArgs(const StartOptions(model: 'test-model', effort: 'max', mode: 'plan')), [
      '--mode',
      'plan',
      '--model',
      'test-model',
      '--effort',
      'max',
    ]);
    expect(agy.options!.fastSupported(catalog, 'test-model'), isFalse);
    expect(agy.options!.fastByDefault(catalog, 'default'), isFalse);
  });

  test('模型與強度依服務清單；未知模型不猜測能力，換模型後清除不支援的強度', () {
    final options = agy.options!;
    expect(options.models(catalog).map((item) => item.value), ['default', 'test-model', 'another-model']);
    expect(options.configured(catalog), contains('测试模型'));
    expect(options.startEfforts(catalog, 'default').map((item) => item.value), ['auto', 'low', 'max']);
    expect(options.startEfforts(null, 'default').map((item) => item.value), ['auto']);
    expect(options.startEfforts(catalog, 'unknown').map((item) => item.value), ['auto']);
    expect(options.keepsEffort(catalog, 'another-model', 'max'), isFalse);
    expect(options.keepsEffort(catalog, 'another-model', 'high'), isTrue);
    expect(options.keepsEffort(null, 'unknown', 'auto'), isTrue);
  });

  test('恢復保留明確對話ID與附加目錄；移除初始提示、舊狀態列與最近會話旗標', () {
    final source = session([
      '--conversation=old-thread',
      '--resume',
      'another-thread',
      '--settings',
      '{"statusLine":{"command":"tap-code-server statusline old-session --agent agy"}}',
      '--add-dir',
      '/work/shared',
      '-c',
      '--model',
      'old-model',
      '--effort=low',
      '--mode',
      'plan',
      '-i',
      '先前提示',
      '--',
      '不應重送的提示',
    ]);
    final plan = recovery(source, const LastSettings(model: 'test-model', effort: 'max', mode: 'manual'));
    expect(plan.args, [
      '--add-dir',
      '/work/shared',
      '--model',
      'test-model',
      '--mode=',
      '--effort',
      'max',
      '--conversation',
      'thread-one',
    ]);
    expect(recovery(session(['--model', 'test-model'], null)).args, ['--model', 'test-model', '--continue']);
    expect(freshArgs(source, 'agy'), [
      '--add-dir',
      '/work/shared',
      '--model',
      'old-model',
      '--effort=low',
      '--mode',
      'plan',
    ]);
    expect(resumeCommand(source), 'agy --conversation thread-one');
    expect(
      recovery(
        session([
          '--settings',
          '{"modelProvider":"gemini","statusLine":{"command":"tap-code-server statusline old-session --agent agy"}}',
        ]),
      ).args,
      ['--settings', '{"modelProvider":"gemini"}', '--conversation', 'thread-one'],
    );
    expect(recovery(session(['--settings', '/tmp/custom.json'])).args, [
      '--settings',
      '/tmp/custom.json',
      '--conversation',
      'thread-one',
    ]);
    expect(recovery(session(['--settings={"statusLine":{"command":"custom-status"}}'])).args, [
      '--settings={"statusLine":{"command":"custom-status"}}',
      '--conversation',
      'thread-one',
    ]);
  });

  test('換模型與強度帶著完整標籤重新連接這個會話，不送 agy 的 /model、/effort（會改共用的預設）', () {
    final adapter = agy.session!;
    final driver = FakeDriver();
    const now = SessionNow(
      list: labels,
      model: 'Gemini 4 Neon (XHigh)',
      name: 'Gemini 4 Neon (XHigh)',
      override: OptionOverride(),
      reconnectModel: true,
    );
    final menu = adapter.models(driver, now);
    expect(menu.other, isNull);
    expect(menu.fallback, isNull);
    expect(menu.note, isNull);
    expect(menu.value, 'Gemini 4 Neon');
    expect(menu.options.map((item) => item.value), ['Gemini 4 Neon', 'Gemini 4 Carbon']);
    // 選目前的家族：不重新連接。換家族：照現在的強度挑標籤，Carbon 沒有極高時用清單裡的第一個。
    menu.select('Gemini 4 Neon');
    menu.select('Gemini 4 Carbon');
    final efforts = adapter.efforts(driver, now);
    expect(efforts.options.map((item) => item.value), ['low', 'high', 'xhigh']);
    efforts.select('xhigh');
    efforts.select('low');
    expect(driver.log, [
      'reconnect model=Gemini 4 Carbon (High) effort=null',
      'reconnect model=Gemini 4 Neon (Low) effort=null',
    ]);
    // 選項列不預先改：失敗、取消時不會留著沒生效的模型。
    expect(driver.overrides.model, isNull);
    expect(driver.log.any((line) => line.contains('/model') || line.contains('/effort')), isFalse);
  });

  test('模型清單還在讀時不退回 /model；確定讀不到、後端太舊時才給終端入口並寫明會改新會話的預設', () {
    final adapter = agy.session!;
    final driver = FakeDriver();
    const loading = SessionNow(
      list: null,
      model: 'Gemini 4 Neon (High)',
      name: 'Gemini 4 Neon (High)',
      override: OptionOverride(),
      reconnectModel: true,
    );
    final reading = adapter.models(driver, loading);
    expect(reading.fallback, isNull);
    expect(reading.other, isNull);
    expect(reading.options, isEmpty);
    expect(reading.note, '正在读取模型列表…');
    // 沒有清單時不猜強度。
    expect(adapter.efforts(driver, loading).options, isEmpty);
    const failed = SessionNow(
      list: null,
      model: 'Gemini 4 Neon (High)',
      name: 'Gemini 4 Neon (High)',
      override: OptionOverride(),
      listFailed: true,
      reconnectModel: true,
    );
    final unreadable = adapter.models(driver, failed);
    expect(unreadable.fallback, isNull);
    expect(unreadable.other, '/model');
    expect(unreadable.otherLabel, contains('同时更改新会话的默认模型'));
    expect(unreadable.note, contains('无法读取模型列表'));
    // 舊的後端：重新連接不認得模型，不提供只換這個會話的選項，寫明原因。
    const legacy = SessionNow(
      list: labels,
      model: 'Gemini 4 Neon (High)',
      name: 'Gemini 4 Neon (High)',
      override: OptionOverride(),
    );
    final old = adapter.models(driver, legacy);
    expect(old.options, isEmpty);
    expect(old.note, contains('不支持仅为本会话切换模型'));
    expect(old.other, '/model');
    expect(adapter.efforts(driver, legacy).options, isEmpty);
    expect(driver.log, isEmpty);
  });

  test('恢復參數跟後端同一套規則，不再產生「含強度標籤＋--effort」', () {
    // 被拒絕過的舊參數：狀態列寫的是共用設定檔的 Carbon，不沿用，照原本要的 Neon。
    expect(
      recovery(
        session(['--model', 'Gemini 4 Neon (High)', '--effort', 'high']),
        const LastSettings(model: 'Gemini 4 Carbon (High)', effort: 'high'),
      ).args,
      ['--model', 'Gemini 4 Neon (High)', '--conversation', 'thread-one'],
    );
    // 狀態列的標籤含強度：不再另帶 --effort。
    expect(
      recovery(
        session(['--model', 'Gemini 4 Neon (High)']),
        const LastSettings(model: 'Gemini 4 Neon (Medium)', effort: 'medium'),
      ).args,
      ['--model', 'Gemini 4 Neon (Medium)', '--conversation', 'thread-one'],
    );
    // 自訂的模型名稱（不含強度）保留 --effort。
    expect(recovery(session(['--model', 'my-model', '--effort', 'high']), const LastSettings(model: 'my-model')).args, [
      '--effort',
      'high',
      '--model',
      'my-model',
      '--conversation',
      'thread-one',
    ]);
  });

  test('會話模式透過 Shift+Tab 切換；模型、強度選了目前這一個時不重新連接', () async {
    final driver = FakeDriver()
      ..lines = ['> ', '? for shortcuts                    Gemini 4 Neon · high']
      ..cycle = [
        '? for shortcuts                    Gemini 4 Neon · high',
        '? for shortcuts       accept-edits · Gemini 4 Neon · high',
        '? for shortcuts               plan · Gemini 4 Neon · high',
      ];
    const now = SessionNow(
      list: catalog,
      model: 'test-model',
      name: '测试模型',
      override: OptionOverride(),
      reconnectModel: true,
    );
    final adapter = agy.session!;
    expect(adapter.modeCommand, isNull);
    expect(adapter.effortCommand, isNull);
    final modes = adapter.modes([], 'manual');
    expect(modes.compact, isFalse);
    expect(modes.options.map((item) => item.value), ['manual', 'accept-edits', 'auto', 'plan']);
    await adapter.setMode(driver, 'plan');
    final menu = adapter.models(driver, now);
    expect(menu.terminal, isFalse);
    expect(menu.fallback, isNull);
    expect(menu.options.map((item) => item.value), ['测试模型', '另一模型']);
    menu.select('测试模型');
    adapter.efforts(driver, now).select('max');
    // 選的是目前的模型：不重新連接。測試模型的 ID 與名稱不同，強度清單以明確名稱匹配，不能猜測別名。
    expect(driver.log, ['keys shift+tab', 'keys shift+tab', 'flash 已切换：Plan mode']);
    expect(driver.overrides.mode, 'plan');
    // 目標模式（auto）不可用時繞一圈停在原處並提示，不跳轉終端。
    final noAuto = FakeDriver()
      ..lines = ['> ', '? for shortcuts                    Gemini 4 Neon · high']
      ..cycle = [
        '? for shortcuts                    Gemini 4 Neon · high',
        '? for shortcuts       accept-edits · Gemini 4 Neon · high',
        '? for shortcuts               plan · Gemini 4 Neon · high',
      ];
    await adapter.setMode(noAuto, 'auto');
    expect(noAuto.overrides.mode, 'manual');
    expect(noAuto.log.last, contains('不能切到'));
    expect(
      adapter.lastSettings(
        override: const OptionOverride(),
        status: CliStatus(model: 'model-slug', modelName: 'Gemini Test (High)', effort: 'high', permissionMode: 'plan'),
      ),
      const LastSettings(model: 'Gemini Test (High)', effort: 'high', mode: 'plan'),
    );
  });

  test('恢復模型只使用狀態列或紀錄明確名稱，不把原生slug當成--model參數', () {
    final adapter = agy.session!;
    final status = CliStatus(model: 'gemini-internal-slug');
    expect(adapter.lastSettings(override: const OptionOverride(), status: status).model, isNull);
    expect(
      adapter
          .lastSettings(
            override: const OptionOverride(),
            status: CliStatus(permissionMode: 'plan'),
            line: {'product': 'antigravity'},
          )
          .mode,
      'manual',
    );
    expect(
      adapter
          .lastSettings(
            override: const OptionOverride(),
            status: CliStatus(permissionMode: 'plan'),
            line: {'product': 'antigravity', 'cycle_mode': 'accept-edits'},
          )
          .mode,
      'accept-edits',
    );
    expect(agy.profile!.efforts, contains('xhigh'));

    expect(
      adapter
          .lastSettings(
            override: const OptionOverride(),
            status: status,
            line: {
              'product': 'antigravity',
              'model': {'id': 'Gemini Test (Medium)', 'display_name': 'Gemini Test (High)'},
            },
          )
          .model,
      'Gemini Test (High)',
    );
    expect(
      adapter
          .lastSettings(
            override: const OptionOverride(),
            status: status,
            line: {
              'product': 'antigravity',
              'model': {'id': 'Gemini Test (Medium)'},
            },
          )
          .model,
      'Gemini Test (Medium)',
    );
    expect(
      adapter
          .lastSettings(
            override: const OptionOverride(),
            status: status,
            line: {
              'product': 'other',
              'model': {'id': 'unrelated'},
            },
          )
          .model,
      isNull,
    );
    expect(
      adapter
          .lastSettings(
            override: const OptionOverride(model: 'Explicit model'),
            status: status,
            line: {
              'product': 'antigravity',
              'model': {'id': 'Gemini Test (Medium)'},
            },
          )
          .model,
      'Explicit model',
    );
    final last = adapter.lastSettings(override: const OptionOverride(), status: status);
    expect(recovery(session(['--model', 'Gemini Test (High)']), last).args, [
      '--model',
      'Gemini Test (High)',
      '--conversation',
      'thread-one',
    ]);
  });

  test('模型命令在對話開原生選單，其餘完整互動面板保留終端入口', () {
    for (final command in ['/model', '/permissions', '/effort', '/plugin', '/mcp', '/skills', '/artifact']) {
      expect(agy.commands.any((item) => item.command == command && item.interactive), isTrue);
      expect(opensTerminal(agy.commands, command, enter: true), isTrue);
      expect(isMenuCommand('agy', command, panel: true), command == '/model');
    }
  });

  testWidgets('審批模式在對話頁彈出四種執行模式選單，不送出 /permissions', (tester) async {
    await phone(tester);
    final fake = FakeApi()..answer = (_, _) => {'models': []};
    final space = Space(fake);
    final terminal = SessionTerminal();
    final stream = SessionStream(address: 'http://fake', token: 'test', session: 's1', onChanged: () {})..close();
    final sent = <String>[];
    final options = SessionOptions(
      space: space,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (command) async {
        sent.add(command);
        return true;
      },
      onNotice: (_) {},
      onFlash: (_) {},
      onSettle: () {},
    );
    addTearDown(() {
      options.dispose();
      terminal.dispose();
      space.dispose();
    });
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => Column(
            children: [
              options.modeChip(
                context,
                (mode: 'manual', model: '测试模型', effort: 'high', fast: false),
                args: [],
                disabled: false,
              )!,
              options.modelPair(context, (
                mode: 'manual',
                model: '测试模型',
                effort: 'high',
                fast: false,
              ), disabled: false)!,
            ],
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.bySemanticsLabel('审批模式：Default'));
    await tester.pumpAndSettle();
    expect(find.text('Auto mode'), findsOneWidget);
    expect(find.text('Accept edits'), findsOneWidget);
    expect(find.text('Plan mode'), findsOneWidget);
    expect(sent, isEmpty);
    expect(tester.takeException(), isNull);
  });
  testWidgets('新會話可選 Antigravity、模型與計畫模式，送出旗標及第一句話至原有接口', (tester) async {
    await phone(tester);
    final api = AgyDraftApi();
    final workspace = FakeWorkspace(api: api);
    workspace.space.agents = [
      {'id': 'agy', 'name': 'Antigravity', 'available': true},
      {'id': 'shell', 'name': '终端', 'available': true},
    ];
    final text = TextEditingController();
    addTearDown(() {
      text.dispose();
      workspace.dispose();
    });
    await tester.pumpWidget(wrap(draft(workspace, text, agent: 'agy', plugins: []), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('CLI：Antigravity'), findsOneWidget);
    await pick(tester, '审批模式：默认', 'Plan mode');
    await pick(tester, '模型：默认模型', '测试模型');
    await type(tester, '检查当前项目');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pump(const Duration(seconds: 1));
    expect(api.launches.single['agent'], 'agy');
    expect(api.launches.single['args'], ['--mode', 'plan', '--model', 'test-model']);
    expect(api.requests.where((r) => r.$1 == 'POST' && r.$2.endsWith('/queue')).single.$3, {'text': '检查当前项目'});
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Antigravity 設定保存原生 JSON 型別與未知鍵，明確標準模式可撤銷', (tester) async {
    final file = settings.FakeFile(
      '~/.gemini/antigravity-cli/settings.json',
      '{"custom":{"preserve":true},"agentMode":"plan"}',
    );
    final doc = await settings.pumpPage(tester, 'agy', 'permissions', file);
    await settings.choose(tester, '启动模式', 'Default mode');
    expect(file.json['agentMode'], '');
    expect(file.json['custom'], {'preserve': true});
    doc.undo();
    await settings.settle(tester);
    expect(file.json['agentMode'], 'plan');
    await settings.pumpPage(tester, 'agy', 'other', file);
    await settings.choose(tester, '终端通知', '开启');
    expect(file.json['notifications'], isTrue);
    expect(file.json['custom'], {'preserve': true});
  });
}
