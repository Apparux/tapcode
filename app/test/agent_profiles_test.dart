// 設定 → Agent → 某個 CLI → 多组配置（lib/pages/settings/agent_profiles_page.dart）與編輯配置的那一頁
// （lib/pages/settings/profile_sheet.dart，改了就存）：截圖跟網頁端量的比（app/tool/spec/agent-sub1.mjs 的 cards、edit
// 情境，同一份假資料）；點了發生什麼（測試、保存、新增、設為預設、刪除）照假的後端收到的請求比。金鑰都是假的值。
import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart' show Session;
import 'package:tap_code/logic/agent_profiles.dart' show pickProfile;
import 'package:tap_code/logic/team.dart' show TeamSummary;
import 'package:tap_code/pages/settings/agent_detail.dart';
import 'package:tap_code/pages/settings/agent_profiles_page.dart' show ProfileCard;
import 'package:tap_code/pages/settings/parts.dart' show IconSquare;
import 'package:tap_code/pages/settings/profile_sheet.dart';
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'agent_pages_test.dart' show LevelHost;
import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show wrap;
import 'pages_fakes.dart' show phone1x;
import 'settings_test.dart' show FakeApi, FakeWorkspace;

/// 三組：默认、中转站（預設的那一組）、DeepSeek。
final _summaries = <Map<String, Object?>>[
  {'id': 'default', 'name': '默认', 'env': [], 'args': []},
  {
    'id': 'relay',
    'name': '中转站',
    'env': [
      'ANTHROPIC_BASE_URL',
      'ANTHROPIC_AUTH_TOKEN',
      'HTTPS_PROXY',
      'ANTHROPIC_DEFAULT_OPUS_MODEL',
      'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC',
      'MY_FLAG',
    ],
    'args': ['--add-dir', '/data'],
    'model': 'opus',
    'effort': 'high',
    'mode': 'plan',
    'endpoint': 'relay.example.com',
    'key': '…0000',
    'proxy': 'http://127.0.0.1:7890',
    'vars': [
      {'name': 'ANTHROPIC_BASE_URL', 'value': 'https://relay.example.com', 'secret': false},
      {'name': 'ANTHROPIC_AUTH_TOKEN', 'value': '…0000', 'secret': true},
      {'name': 'HTTPS_PROXY', 'value': 'http://127.0.0.1:7890', 'secret': false},
      {'name': 'ANTHROPIC_DEFAULT_OPUS_MODEL', 'value': 'relay-opus', 'secret': false},
      {'name': 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC', 'value': '1', 'secret': false},
      {'name': 'MY_FLAG', 'value': 'on', 'secret': false},
    ],
  },
  {
    'id': 'deepseek',
    'name': 'DeepSeek',
    'env': ['ANTHROPIC_BASE_URL', 'ANTHROPIC_API_KEY'],
    'args': [],
    'endpoint': 'api.deepseek.example',
    'key': '…1111',
    'vars': [
      {'name': 'ANTHROPIC_BASE_URL', 'value': 'https://api.deepseek.example/anthropic', 'secret': false},
      {'name': 'ANTHROPIC_API_KEY', 'value': '…1111', 'secret': true},
    ],
  },
];

const _full = {
  'id': 'relay',
  'name': '中转站',
  'env': [
    {'name': 'ANTHROPIC_BASE_URL', 'value': 'https://relay.example.com'},
    {'name': 'ANTHROPIC_AUTH_TOKEN', 'value': 'sk-test-0000'},
    {'name': 'HTTPS_PROXY', 'value': 'http://127.0.0.1:7890'},
    {'name': 'ANTHROPIC_DEFAULT_OPUS_MODEL', 'value': 'relay-opus'},
    {'name': 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC', 'value': '1'},
    {'name': 'MY_FLAG', 'value': 'on'},
  ],
  'args': ['--add-dir', '/data'],
  'model': 'opus',
  'effort': 'high',
  'mode': 'plan',
};

const _test = {
  'ok': true,
  'text': '连接正常',
  'ms': 1234,
  'endpoint': 'relay.example.com',
  'models': ['relay-opus', 'relay-sonnet', 'relay-haiku'],
  'warning': '要使用的模型 opus 不在清单里',
};

Map<String, Object?> _agent({List<Map<String, Object?>>? profiles, String defaultProfile = 'relay'}) => {
  'id': 'claude',
  'name': 'Claude Code',
  'available': true,
  'executable': '/usr/bin/claude',
  'profiles': profiles ?? _summaries,
  'defaultProfile': defaultProfile,
};

/// 假的後端：配置的接口照下面回，其餘照設定測試的那一份。
class ProfilesApi extends FakeApi {
  /// 新會話預設用哪一組（「使用此配置」改它，重新讀 /info 時照它）。
  var defaultProfile = 'relay';

  /// 「使用此配置」失敗時的原因；[hold] 給了時等它完成才回（測快速連點）。
  String? failDefault;
  Completer<void>? hold;

  /// 一鍵切換（`POST /agents/claude/profiles/{id}/apply`）回的每個會話的結果；[applyHold] 給了時等它完成才回。
  var applied = <Map<String, Object?>>[];
  Completer<void>? applyHold;

  Future<T> _setDefault<T>(String id, Object? body) async {
    requests.add(('PUT', '/agents/claude/profiles/$id/default', body));
    await hold?.future;
    if (failDefault case final reason?) throw ApiError(reason, 500);
    defaultProfile = id;
    return jsonDecode(jsonEncode(_agent(defaultProfile: id))) as T;
  }

  Object? _own(String method, String path, Object? body) {
    switch ((method, path)) {
      case ('GET', '/info'):
        return {
          'backendId': 'b1',
          'host': 'test',
          'agents': [
            _agent(defaultProfile: defaultProfile),
            {'id': 'shell', 'name': '终端', 'available': true, 'executable': '/bin/bash'},
          ],
          'capabilities': {'agentChecks': true, 'agentCurrent': true, 'agentLaunch': true, 'profileApply': true},
        };
      case ('GET', '/agents/claude/current'):
        return {
          'file': {'path': '~/.claude/settings.json', 'exists': true},
          'items': [
            {'id': 'auth', 'label': '认证', 'value': '订阅账号'},
            {'id': 'model', 'label': '模型', 'value': 'opus'},
            {'id': 'effort', 'label': '思考强度', 'value': 'high'},
          ],
          'env': [
            {'name': 'ANTHROPIC_BASE_URL', 'value': 'https://settings.example.com', 'secret': false},
          ],
          'inherited': [],
          'providers': [],
          'profiles': [],
        };
      case ('GET', '/agents/claude/profiles/relay'):
        return _full;
      case ('POST', '/agents/claude/profiles/relay/test') || ('POST', '/agents/claude/test'):
        return _test;
      case ('PUT', '/agents/claude/profiles/relay'):
        return _agent(
          profiles: [
            for (final item in _summaries) item['id'] == 'relay' ? {...item, 'name': (body! as Map)['name']} : item,
          ],
        );
      case ('PUT', '/agents/claude/profiles/p4'):
        return _agent(
          profiles: [
            ..._summaries,
            {'id': 'p4', 'name': (body! as Map)['name'], 'env': [], 'args': []},
          ],
        );
      case ('POST', '/agents/claude/profiles'):
        return {
          'id': 'p4',
          'agent': _agent(
            profiles: [
              ..._summaries,
              {'id': 'p4', 'name': (body! as Map)['name'], 'env': [], 'args': []},
            ],
          ),
        };
      case ('DELETE', '/agents/claude/profiles/relay'):
        return _agent(
          profiles: [
            for (final item in _summaries)
              if (item['id'] != 'relay') item,
          ],
          defaultProfile: 'default',
        );
      case ('GET', '/agents/claude/profiles/deepseek'):
        return {
          'id': 'deepseek',
          'name': 'DeepSeek',
          'env': [
            {'name': 'ANTHROPIC_BASE_URL', 'value': 'https://api.deepseek.example/anthropic'},
            {'name': 'ANTHROPIC_API_KEY', 'value': 'sk-test-1111'},
          ],
          'args': [],
        };
    }
    return null;
  }

  Future<T>? _mine<T>(String method, String path, Object? body) {
    final setDefault = method == 'PUT' ? RegExp(r'^/agents/claude/profiles/([^/]+)/default$').firstMatch(path) : null;
    if (setDefault != null) return _setDefault<T>(setDefault.group(1)!, body);
    final apply = method == 'POST' ? RegExp(r'^/agents/claude/profiles/([^/]+)/apply$').firstMatch(path) : null;
    if (apply != null) {
      requests.add((method, path, body));
      return (applyHold?.future ?? Future<void>.value()).then(
        (_) => jsonDecode(jsonEncode({'sessions': applied})) as T,
      );
    }
    final answer = _own(method, path, body);
    if (answer == null) return null;
    requests.add((method, path, body));
    return Future.value(jsonDecode(jsonEncode(answer)) as T);
  }

  /// 送到某個路徑的請求。
  List<(String, String, Object?)> sent(String method, String path) => [
    for (final request in requests)
      if (request.$1 == method && request.$2 == path) request,
  ];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _mine<T>('GET', path, null) ?? super.get<T>(path);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) =>
      _mine<T>('POST', path, body ?? const {}) ?? super.post<T>(path, body);

  @override
  Future<T> put<T>(String path, [Object? body]) => _mine<T>('PUT', path, body ?? const {}) ?? super.put<T>(path, body);

  @override
  Future<T> delete<T>(String path) => _mine<T>('DELETE', path, null) ?? super.delete<T>(path);
}

class ProfilesWorkspace extends FakeWorkspace {
  ProfilesWorkspace(super.servers);

  final ProfilesApi mine = ProfilesApi();

  @override
  FakeApi get api => mine;
}

class _Opener extends StatefulWidget {
  const _Opener({required this.open});

  final void Function(BuildContext context) open;

  @override
  State<_Opener> createState() => _OpenerState();
}

class _OpenerState extends State<_Opener> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.open(context));
  }

  @override
  Widget build(BuildContext context) => ColoredBox(color: TapTheme.colorsOf(context).sessionBg);
}

/// 打開「多组配置」那一頁（手機：推入的一頁；[desktop] 時照電腦上右邊那一欄，[edit] 給了時接著點那一組的「编辑」）。
Future<ProfilesApi> open(
  WidgetTester tester, {
  Brightness brightness = Brightness.light,
  bool desktop = false,
  String? edit,
  void Function(ProfilesWorkspace workspace)? setup,
}) async {
  final workspace = ProfilesWorkspace(Servers(MemoryStore()));
  setup?.call(workspace);
  final controller = SettingsController(
    workspace: workspace,
    prefs: Prefs.memory(),
    servers: Servers(MemoryStore()),
    touch: !desktop,
  );
  addTearDown(controller.dispose);
  // 先讀到 CLI 清單（/info）再打開。
  await tester.pump();
  final scope = agentScopeOf(controller, 'claude');
  Widget home(Widget child) => SettingsScope(controller: controller, child: child);
  if (desktop) {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans, brightness: brightness),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: brightness, child: child!),
        ),
        home: home(
          Builder(
            builder: (context) => ColoredBox(
              color: TapTheme.colorsOf(context).bg,
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(28),
                child: LevelHost(
                  child: AgentSubpage(scope: scope, page: 'profiles'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (edit != null) {
      await tester.pumpAndSettle();
      final name = _summaries.firstWhere((item) => item['id'] == edit)['name'];
      await tester.tap(find.bySemanticsLabel('编辑配置「$name」'));
    }
  } else {
    await phone1x(tester);
    await tester.pumpWidget(
      wrap(
        home(
          _Opener(
            open: (context) => openLevel(
              context,
              title: '多组配置',
              back: 'Claude Code',
              builder: (_) => AgentSubpage(scope: scope, page: 'profiles'),
            ),
          ),
        ),
        brightness,
      ),
    );
  }
  await tester.pumpAndSettle();
  return workspace.mine;
}

Finder input(String label) => find.descendant(
  of: find.byWidgetPredicate((widget) => widget is ProfileInput && widget.label == label),
  matching: find.byType(EditableText),
);

Future<void> tapLabel(WidgetTester tester, Pattern label) async {
  final target = find.bySemanticsLabel(label).last;
  // 輸入框有焦點時會把自己捲回畫面裡：先失焦再捲到要點的地方。
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pumpAndSettle();
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> tapText(WidgetTester tester, String text) async {
  final target = find.text(text).last;
  // 輸入框有焦點時會把自己捲回畫面裡：先失焦再捲到要點的地方。
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pumpAndSettle();
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

/// 標著「当前使用」的那一張卡片的名稱。
String _current(WidgetTester tester) => tester
    .widget<ProfileCard>(find.byWidgetPredicate((widget) => widget is ProfileCard && widget.isDefault))
    .profile
    .name;

/// 正在運行的會話（[profile] 是開的時候用的那一組）。
Session _session(
  String id,
  String title, {
  String agent = 'claude',
  String profile = 'relay',
  String status = 'running',
}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': title,
  'agent': agent,
  'createdAt': 1,
  'status': status,
  'profile': profile,
});

void main() {
  for (final brightness in lightOnly) {
    testWidgets('多组配置：一組一張卡，寫這一組改了的幾項與被蓋過的變數（${brightness.name}）', (tester) async {
      await open(tester, brightness: brightness);
      expect(find.text('多组配置'), findsOneWidget);
      // 什麼都沒改的一組（名稱是「默认」）。
      expect(find.text('没有改动，照 Claude Code 自己的设置'), findsOneWidget);
      // 正在用的那一組標「当前使用」，寫新會話預設用它。
      expect(find.text('默认'), findsOneWidget);
      expect(find.text('当前使用'), findsOneWidget);
      expect(find.text('新会话默认使用此配置。'), findsOneWidget);
      expect(find.text('relay.example.com'), findsOneWidget);
      expect(find.text('…0000'), findsOneWidget);
      expect(find.text('Opus relay-opus'), findsOneWidget);
      expect(find.text('少发请求开'), findsOneWidget);
      expect(find.text('Opus · High · Plan mode'), findsOneWidget);
      expect(find.text('--add-dir /data'), findsOneWidget);
      expect(find.text('MY_FLAG=on'), findsOneWidget);
      expect(
        find.textContaining('Claude Code 自己的设置里也有 ANTHROPIC_BASE_URL，会用那边的值，这里设的不生效', findRichText: true),
        findsNWidgets(2),
      );
      expect(find.bySemanticsLabel('新增配置'), findsOneWidget);
      expect(find.textContaining('只用一套设置时无需配置。'), findsOneWidget);
      await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_profiles_${brightness.name}.png'));
    });

    testWidgets('編輯配置：照這一組填好每一段，沒填的寫 CLI 現在的值（${brightness.name}）', (tester) async {
      final api = await open(tester, brightness: brightness);
      await tapLabel(tester, '编辑配置「中转站」');
      expect(api.sent('GET', '/agents/claude/profiles/relay'), hasLength(1));
      expect(find.byType(ProfilePage), findsOneWidget);
      // 推入的一頁：左上返回多组配置，沒有「保存」「取消」。
      expect(find.bySemanticsLabel('返回多组配置'), findsOneWidget);
      expect(find.text('保存'), findsNothing);
      expect(tester.widget<EditableText>(input('名称')).controller.text, '中转站');
      expect(tester.widget<EditableText>(input('API 地址')).controller.text, 'https://relay.example.com');
      expect(tester.widget<EditableText>(input('密钥')).controller.text, 'sk-test-0000');
      expect(tester.widget<EditableText>(input('模型')).controller.text, 'opus');
      expect(find.text('settings.json 里也设了 ANTHROPIC_BASE_URL，Claude Code 会用那边的值，这里的不生效'), findsOneWidget);
      // 密鑰用哪個變數、強度、審批模式寫著現在選的。
      expect(find.text('Auth Token'), findsOneWidget);
      expect(find.text('High'), findsOneWidget);
      expect(find.text('Plan mode'), findsOneWidget);
      await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_profile_edit_${brightness.name}.png'));
    });
  }

  testWidgets('編輯配置的最後：其他环境变量、启动参数、删除（正在用的那一組沒有「使用此配置」）', (tester) async {
    await open(tester);
    await tapLabel(tester, '编辑配置「中转站」');
    await tester.ensureVisible(find.bySemanticsLabel('删除'));
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(input('环境变量的名称')).controller.text, 'MY_FLAG');
    expect(tester.widget<EditableText>(input('MY_FLAG 的值')).controller.text, 'on');
    expect(tester.widget<EditableText>(input('启动参数')).controller.text, '--add-dir /data');
    expect(find.bySemanticsLabel('使用此配置'), findsNothing);
    await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_profile_edit_end_light.png'));
  });

  testWidgets('卡片上的「测试」：查這一組的連線，結果寫在卡片上', (tester) async {
    final api = await open(tester);
    await tapLabel(tester, '测试配置「中转站」');
    expect(api.sent('POST', '/agents/claude/profiles/relay/test'), hasLength(1));
    expect(find.text('连接正常 · relay.example.com · 1.2 秒'), findsOneWidget);
    expect(find.text('要使用的模型 opus 不在清单里'), findsOneWidget);
    expect(find.text('可用模型（3）：relay-opus、relay-sonnet、relay-haiku'), findsOneWidget);
  });

  testWidgets('改了就存：打字的離開輸入框時送出整組（沒動的變數照舊），存好可撤銷；返回後卡片換成新的', (tester) async {
    final api = await open(tester);
    await tapLabel(tester, '编辑配置「中转站」');
    await tester.showKeyboard(input('名称'));
    await tester.enterText(input('名称'), '中转站二号');
    await tester.pump();
    // 打字時不存。
    expect(api.sent('PUT', '/agents/claude/profiles/relay'), isEmpty);
    // 換到下一個輸入框：名稱存好。
    await tester.showKeyboard(input('代理'));
    await tester.pumpAndSettle();
    expect(api.sent('PUT', '/agents/claude/profiles/relay'), hasLength(1));
    expect(find.text('已保存'), findsOneWidget);
    await tester.enterText(input('代理'), '');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    final sent = api.sent('PUT', '/agents/claude/profiles/relay');
    expect(sent, hasLength(2));
    expect((sent.first.$3! as Map)['name'], '中转站二号');
    expect(sent.last.$3, {
      'name': '中转站二号',
      'env': [
        {'name': 'ANTHROPIC_BASE_URL', 'value': 'https://relay.example.com'},
        {'name': 'ANTHROPIC_AUTH_TOKEN', 'value': 'sk-test-0000'},
        {'name': 'ANTHROPIC_DEFAULT_OPUS_MODEL', 'value': 'relay-opus'},
        {'name': 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC', 'value': '1'},
        {'name': 'MY_FLAG', 'value': 'on'},
      ],
      'args': ['--add-dir', '/data'],
      'model': 'opus',
      'effort': 'high',
      'mode': 'plan',
    });
    // 撤銷：換回存之前的那一份（代理填回去）。
    await tapLabel(tester, '撤销');
    expect(api.sent('PUT', '/agents/claude/profiles/relay'), hasLength(3));
    expect(tester.widget<EditableText>(input('代理')).controller.text, 'http://127.0.0.1:7890');
    // 回到「多组配置」，卡片的名稱換了。
    await tapLabel(tester, '返回多组配置');
    expect(find.byType(ProfilePage), findsNothing);
    expect(find.text('中转站二号'), findsOneWidget);
  });

  testWidgets('打到一半直接返回：還沒存的也存', (tester) async {
    final api = await open(tester);
    await tapLabel(tester, '编辑配置「中转站」');
    await tester.showKeyboard(input('名称'));
    await tester.enterText(input('名称'), '中转站三号');
    await tester.pump();
    expect(api.sent('PUT', '/agents/claude/profiles/relay'), isEmpty);
    await tester.tap(find.bySemanticsLabel('返回多组配置'));
    await tester.pumpAndSettle();
    expect(api.sent('PUT', '/agents/claude/profiles/relay'), hasLength(1));
    expect((api.sent('PUT', '/agents/claude/profiles/relay').single.$3! as Map)['name'], '中转站三号');
    expect(find.text('中转站三号'), findsOneWidget);
  });

  testWidgets('「测试连接」：用正在填的送去試，不存', (tester) async {
    final api = await open(tester);
    await tapLabel(tester, '编辑配置「中转站」');
    await tapText(tester, '测试连接');
    final sent = api.sent('POST', '/agents/claude/test');
    expect(sent, hasLength(1));
    expect((sent.single.$3! as Map)['name'], '中转站');
    expect(api.sent('PUT', '/agents/claude/profiles/relay'), isEmpty);
    expect(find.text('连接正常 · relay.example.com · 1.2 秒'), findsOneWidget);
  });

  testWidgets('新增配置：寫了名稱才建立，之後的更改存進同一組；批量粘貼環境變數、選開關都馬上存', (tester) async {
    final api = await open(tester);
    await tapLabel(tester, '新增配置');
    expect(find.byType(ProfilePage), findsOneWidget);
    expect(find.text('填写名称后即创建此配置，之后的更改自动保存。'), findsOneWidget);
    // 沒寫名稱：選了開關（「归属标识」關掉）也不建立，狀態列寫原因。
    await tester.ensureVisible(find.text('关').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('关').last);
    await tester.pumpAndSettle();
    expect(find.text('请输入配置名称'), findsOneWidget);
    expect(api.sent('POST', '/agents/claude/profiles'), isEmpty);

    await tester.showKeyboard(input('名称'));
    await tester.enterText(input('名称'), '官方');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(api.sent('POST', '/agents/claude/profiles'), hasLength(1));
    expect(find.text('请输入配置名称'), findsNothing);
    expect(find.text('填写名称后即创建此配置，之后的更改自动保存。'), findsNothing);
    await tapText(tester, '批量粘贴');
    await tester.enterText(input('批量粘贴环境变量'), 'FOO');
    await tapText(tester, '全部添加');
    expect(find.text('第 1 行要写成「名称=值」'), findsOneWidget);
    await tester.enterText(input('批量粘贴环境变量'), 'export FOO="a b"\nHTTPS_PROXY=http://127.0.0.1:7890');
    await tapText(tester, '全部添加');
    // 代理是連線欄位管的：填進那一欄，不列在「其他环境变量」。
    expect(tester.widget<EditableText>(input('代理')).controller.text, 'http://127.0.0.1:7890');
    expect(tester.widget<EditableText>(input('FOO 的值')).controller.text, 'a b');
    await tester.showKeyboard(input('启动参数'));
    await tester.enterText(input('启动参数'), '--add-dir "/data 1"\n--verbose');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(api.sent('POST', '/agents/claude/profiles'), hasLength(1));
    final sent = api.sent('PUT', '/agents/claude/profiles/p4');
    expect(sent.last.$3, {
      'name': '官方',
      'env': [
        {'name': 'CLAUDE_CODE_ATTRIBUTION_HEADER', 'value': '0'},
        {'name': 'FOO', 'value': 'a b'},
        {'name': 'HTTPS_PROXY', 'value': 'http://127.0.0.1:7890'},
      ],
      'args': ['--add-dir', '/data 1', '--verbose'],
      'model': null,
      'effort': null,
      'mode': null,
    });
    // 新建的那一次不能撤銷（撤銷會是刪掉，放在頁尾的「删除」）。
    await tapLabel(tester, '返回多组配置');
    expect(find.text('官方'), findsOneWidget);
  });

  testWidgets('寫錯的不存：變數重複、引號沒配對，原因寫在狀態列', (tester) async {
    final api = await open(tester);
    await tapLabel(tester, '编辑配置「中转站」');
    await tapText(tester, '添加');
    // 加了空的一列不算改（不存）。
    expect(api.sent('PUT', '/agents/claude/profiles/relay'), isEmpty);
    await tester.showKeyboard(input('环境变量的名称').last);
    await tester.enterText(input('环境变量的名称').last, 'MY_FLAG');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(find.text('环境变量 MY_FLAG 重复'), findsOneWidget);
    await tester.showKeyboard(input('环境变量的名称').last);
    await tester.enterText(input('环境变量的名称').last, 'OTHER');
    await tester.showKeyboard(input('启动参数'));
    await tester.enterText(input('启动参数'), '--x "y');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(find.text('第 1 行的引号没有配对'), findsOneWidget);
    // 名稱改好時那一次已存（OTHER 沒有值也照存）；引號沒配對的那一次不存。
    final sent = api.sent('PUT', '/agents/claude/profiles/relay');
    expect(sent, hasLength(1));
    expect((sent.single.$3! as Map)['args'], ['--add-dir', '/data']);
  });

  testWidgets('删除：先確認，確認鍵出現 0.6 秒內按了不算', (tester) async {
    final api = await open(tester);
    await tapLabel(tester, '编辑配置「中转站」');
    await tapLabel(tester, '删除');
    expect(find.text('删除「中转站」？使用此配置的会话在恢复或重新连接时将改用默认配置。'), findsOneWidget);
    await tester.tap(find.text('删除').last);
    await tester.pump();
    expect(api.sent('DELETE', '/agents/claude/profiles/relay'), isEmpty);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.text('删除').last);
    await tester.pumpAndSettle();
    expect(api.sent('DELETE', '/agents/claude/profiles/relay'), hasLength(1));
    // 刪掉後回到多组配置頁。
    expect(find.byType(ProfilePage), findsNothing);
    expect(find.text('中转站'), findsNothing);
    expect(find.text('DeepSeek'), findsOneWidget);
  });

  testWidgets('編輯面板的「使用此配置」：不是正在用的那一組才有，跟卡片用同一個值', (tester) async {
    final api = await open(tester);
    await tapLabel(tester, '编辑配置「DeepSeek」');
    // 密鑰用的是 API Key 那個變數。
    expect(find.text('API Key'), findsOneWidget);
    await tapLabel(tester, '使用此配置');
    expect(api.sent('PUT', '/agents/claude/profiles/deepseek/default'), hasLength(1));
    expect(find.byType(ProfilePage), findsNothing);
    expect(_current(tester), 'DeepSeek');
  });

  testWidgets('電腦上在右邊那一欄推入：名稱在左、輸入在右，沒有「取消」「保存」', (tester) async {
    await open(tester, desktop: true, edit: 'relay');
    await tester.pumpAndSettle();
    expect(find.byType(ProfilePage), findsOneWidget);
    // 多组配置頁收起（只畫最上面一層）。
    expect(find.byType(ProfileCard), findsNothing);
    expect(find.text('取消'), findsNothing);
    expect(find.text('保存'), findsNothing);
    await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_profile_edit_desktop_light.png'));
  });

  group('使用此配置', () {
    testWidgets('点击卡片：新会话默认使用这一组，「当前使用」换到这一张', (tester) async {
      final api = await open(tester);
      expect(_current(tester), '中转站');
      await tapLabel(tester, RegExp('^使用配置「DeepSeek」'));
      expect(api.sent('PUT', '/agents/claude/profiles/deepseek/default'), hasLength(1));
      expect(_current(tester), 'DeepSeek');
      expect(find.text('已切换到「DeepSeek」。新会话默认使用此配置。'), findsOneWidget);
      expect(find.text('Claude Code 没有其他正在运行的会话。'), findsOneWidget);
      // 名稱是「默认」的那一組也標「当前使用」。
      await tapLabel(tester, RegExp('^使用配置「默认」'));
      expect(_current(tester), '默认');
      expect(find.text('当前使用'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('键盘选取卡片（Enter）与卡片上的「使用此配置」按钮', (tester) async {
      final api = await open(tester);
      final card = find.bySemanticsLabel(RegExp('^使用配置「DeepSeek」')).first;
      await tester.ensureVisible(card);
      await tester.pumpAndSettle();
      Focus.of(tester.element(find.text('DeepSeek'))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(api.sent('PUT', '/agents/claude/profiles/deepseek/default'), hasLength(1));
      expect(_current(tester), 'DeepSeek');
      // 按鈕：「默认」那一張的「使用此配置」。
      await tapText(tester, '使用此配置');
      expect(api.requests.where((request) => request.$1 == 'PUT' && request.$2.endsWith('/default')), hasLength(2));
      expect(_current(tester), isNot('DeepSeek'));
    });

    testWidgets('「测试」「编辑」不切换', (tester) async {
      final api = await open(tester);
      await tapLabel(tester, '测试配置「DeepSeek」');
      await tapLabel(tester, '编辑配置「DeepSeek」');
      expect(find.byType(ProfilePage), findsOneWidget);
      expect(api.requests.where((request) => request.$1 == 'PUT' && request.$2.endsWith('/default')), isEmpty);
      // 面板後面的卡片照舊標在原本的那一組。
      expect(_current(tester), '中转站');
    });

    testWidgets('失败时保留原来的选择并写出原因；连点只送一次', (tester) async {
      final api = await open(tester);
      api
        ..failDefault = '配置文件无法写入'
        ..hold = Completer<void>();
      final card = find.bySemanticsLabel(RegExp('^使用配置「DeepSeek」')).first;
      await tester.ensureVisible(card);
      await tester.pumpAndSettle();
      await tester.tap(card);
      await tester.pump();
      await tester.tap(card, warnIfMissed: false);
      await tester.pump();
      expect(find.text('正在切换…'), findsOneWidget);
      api.hold!.complete();
      await tester.pumpAndSettle();
      expect(api.sent('PUT', '/agents/claude/profiles/deepseek/default'), hasLength(1));
      expect(_current(tester), '中转站');
      expect(find.textContaining('切换失败：配置文件无法写入'), findsOneWidget);
    });

    testWidgets('重新打开页面：卡片与新会话预选新的那一组', (tester) async {
      late ProfilesWorkspace workspace;
      final api = await open(tester, setup: (value) => workspace = value..space.agents = [_agent()]);
      await tapLabel(tester, RegExp('^使用配置「DeepSeek」'));
      // 新會話頁照工作區那一份挑（不等下一次讀 /info）。
      expect(pickProfile(workspace.space.agents.first)?.id, 'deepseek');
      // 已經挑了別的那一組的草稿照它挑的。
      expect(pickProfile(workspace.space.agents.first, 'relay')?.id, 'relay');
      // 重新打開：後端記著，卡片標在 DeepSeek。
      await tester.pumpWidget(const SizedBox());
      api.requests.clear();
      final again = await open(tester, setup: (value) => value.mine.defaultProfile = api.defaultProfile);
      expect(again.defaultProfile, 'deepseek');
      expect(_current(tester), 'DeepSeek');
    });

    testWidgets('一键切换正在运行的会话：送一次给后端排定，团队成员也一起，每一列跟着会话清单更新', (tester) async {
      late ProfilesWorkspace workspace;
      final api = await open(
        tester,
        setup: (value) {
          workspace = value;
          value.space
            ..sessions = [
              _session('s1', '登录页重构'),
              _session('s2', '登录与设置重构组-后端开发'),
              _session('s3', '设置页'),
              // 已經用 DeepSeek 的、終端、已結束的不算。
              _session('s4', '已经用这一组', profile: 'deepseek'),
              _session('s5', '终端', agent: 'shell'),
              _session('s6', '已结束', status: 'exited'),
            ]
            ..teams = [
              TeamSummary.fromJson({
                'id': 'team_1',
                'name': '登录与设置重构组',
                'projectId': 'p1',
                'members': [
                  {'sessionId': 's2', 'displayName': '后端开发', 'role': 'member'},
                ],
              }),
            ];
        },
      );
      api
        ..applied = [
          {'id': 's1', 'result': 'scheduled'},
          {'id': 's2', 'result': 'scheduled'},
          {'id': 's3', 'result': 'same'},
        ]
        ..applyHold = Completer<void>();
      await tapLabel(tester, RegExp('^使用配置「DeepSeek」'));
      expect(
        find.text(
          '正在运行的 3 个 Claude Code 会话仍在使用其他配置（其中 1 个是团队成员的会话）。切换后，空闲的会话随即重新连接，工作中的会话在这一轮结束后重新连接；后台仍有命令在运行或输入框里有尚未发送文字的会话，等你在会话里决定。',
        ),
        findsOneWidget,
      );
      // 按鈕自成一個語意節點（不跟整塊說明併在一起）。
      expect(find.bySemanticsLabel('将正在运行的 3 个会话切换到此配置'), findsOneWidget);
      await tapText(tester, '将正在运行的 3 个会话切换到此配置');

      // 送出中：按鈕寫「正在切换…」，卡片都停用，點了不送。
      expect(find.text('正在切换…'), findsOneWidget);
      ProfileCard cardOf(String name) => tester.widget<ProfileCard>(
        find.byWidgetPredicate((widget) => widget is ProfileCard && widget.profile.name == name),
      );
      expect(cardOf('默认').onUse, isNull);
      expect(cardOf('中转站').onUse, isNull);
      // 「编辑」「收起」也停用：不能從編輯面板或收起說明塊繞過去換預設。
      expect(cardOf('默认').onEdit, isNull);
      expect(cardOf('中转站').onEdit, isNull);
      expect(
        tester
            .widget<IconSquare>(find.byWidgetPredicate((widget) => widget is IconSquare && widget.label == '收起'))
            .onTap,
        isNull,
      );
      await tester.tap(find.bySemanticsLabel(RegExp('^使用配置「默认」')).first, warnIfMissed: false);
      await tester.pump();
      expect(api.requests.where((request) => request.$1 == 'PUT' && request.$2.endsWith('/default')), hasLength(1));

      api.applyHold!.complete();
      await tester.pumpAndSettle();
      // 只送一次給後端，不一個一個切換。
      expect(api.sent('POST', '/agents/claude/profiles/deepseek/apply'), hasLength(1));
      expect(api.requests.where((request) => request.$2.startsWith('/sessions/')), isEmpty);
      expect(cardOf('默认').onUse, isNotNull);
      expect(cardOf('默认').onEdit, isNotNull);
      expect(find.bySemanticsLabel('登录页重构：已排定'), findsOneWidget);
      expect(find.bySemanticsLabel('登录与设置重构组-后端开发：已排定'), findsOneWidget);
      expect(find.bySemanticsLabel('设置页：配置相同，无需重新连接'), findsOneWidget);
      expect(find.textContaining('团队成员', findRichText: true), findsWidgets);

      // 後端做了：登录页重构被新的會話取代；後端開發這一輪做完了，但後台還有命令在跑，等你在會話裡決定。
      Session raw(Map<String, Object?> json) =>
          Session.fromJson({'projectId': 'p1', 'agent': 'claude', 'createdAt': 1, ...json});
      workspace.space
        ..sessions = [
          raw({'id': 's1', 'title': '登录页重构', 'status': 'exited'}),
          raw({'id': 's1b', 'title': '登录页重构', 'status': 'running', 'replaces': 's1', 'profile': 'deepseek'}),
          raw({
            'id': 's2',
            'title': '登录与设置重构组-后端开发',
            'status': 'running',
            'profile': 'deepseek',
            'cli': {'state': 'idle', 'since': 1, 'shells': true},
            'reconnect': {'config': 'x', 'pending': true},
          }),
          raw({'id': 's3', 'title': '设置页', 'status': 'running', 'profile': 'deepseek'}),
        ]
        ..notifyListeners();
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('登录页重构：已切换'), findsOneWidget);
      expect(find.bySemanticsLabel('登录与设置重构组-后端开发：后台仍有命令在运行，请在会话里决定'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('電腦上：編輯頁的「使用此配置」回到多组配置頁後才切換（那一頁重建後接手，只送一次）', (tester) async {
      final api = await open(tester, desktop: true, edit: 'deepseek');
      await tester.pumpAndSettle();
      expect(find.byType(ProfilePage), findsOneWidget);
      await tapLabel(tester, '使用此配置');
      expect(find.byType(ProfilePage), findsNothing);
      expect(api.sent('PUT', '/agents/claude/profiles/deepseek/default'), hasLength(1));
      expect(_current(tester), 'DeepSeek');
      expect(find.text('已切换到「DeepSeek」。新会话默认使用此配置。'), findsOneWidget);
    });

    testWidgets('编辑面板的「使用此配置」跟卡片一样：切换后也提议一并切换正在运行的会话', (tester) async {
      final api = await open(tester, setup: (value) => value.space.sessions = [_session('s1', '登录页重构')]);
      await tapLabel(tester, '编辑配置「DeepSeek」');
      await tapLabel(tester, '使用此配置');
      expect(api.sent('PUT', '/agents/claude/profiles/deepseek/default'), hasLength(1));
      expect(find.byType(ProfilePage), findsNothing);
      expect(_current(tester), 'DeepSeek');
      expect(find.text('已切换到「DeepSeek」。新会话默认使用此配置。'), findsOneWidget);
      expect(find.text('将正在运行的 1 个会话切换到此配置'), findsOneWidget);
    });
  });
}
