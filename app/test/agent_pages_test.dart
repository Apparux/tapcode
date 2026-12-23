// 設定 → Agent → 某個 CLI 底下各 CLI 自己的設定頁（lib/cli/claude_pages.dart、codex_pages.dart）與「Tap-Code 的 hook」頁
// （lib/pages/settings/agent_hooks_page.dart）。截圖跟網頁端量的比（app/tool/spec/agent-sub2.mjs，同一份假的設定檔；頁面的
// 內容從 y=68 開始：標題列 52、上面留 16）；改了什麼照假的後端收到的請求比。設定檔的內容都是假的值。
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/cli/claude_config.dart';
import 'package:tap_code/cli/settings_pages.dart';
import 'package:tap_code/logic/agent_files.dart';
import 'package:tap_code/logic/agent_native.dart';
import 'package:tap_code/pages/settings/agent_hooks_page.dart';
import 'package:tap_code/pages/settings/agent_scope.dart';
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/state/config_doc.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/agent_pages.dart' show breakAnywhere;
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/ui_scale.dart';

import 'golden_tones.dart';
import 'pages_fakes.dart';

const claudeSettings = <String, dynamic>{
  'model': 'opus',
  'effortLevel': 'high',
  'alwaysThinkingEnabled': true,
  'env': {
    'ANTHROPIC_AUTH_TOKEN': 'sk-test-0000',
    'ANTHROPIC_BASE_URL': 'https://relay.example/v1',
    'HTTPS_PROXY': 'http://127.0.0.1:7890',
    'ANTHROPIC_DEFAULT_HAIKU_MODEL': 'glm-4.6-air',
    'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1',
    'DISABLE_TELEMETRY': '1',
    'MAX_THINKING_TOKENS': '32000',
  },
  'permissions': {
    'defaultMode': 'acceptEdits',
    'allow': ['Bash(npm run test:*)', 'Read(./docs/**)'],
    'deny': ['Read(./.env)'],
    'additionalDirectories': ['/data/shared'],
  },
  'language': '中文',
  'autoUpdatesChannel': 'stable',
};

const codexConfig = '''
# 測試用的設定
model = "gpt-6.1-sol"
model_provider = "magpie"
model_reasoning_effort = "high"
approval_policy = "on-request"
sandbox_mode = "workspace-write"

[model_providers.magpie]
name = "Magpie"
base_url = "https://magpie.example/v1"
env_key = "MAGPIE_API_KEY"

[profiles.fast]
model = "gpt-6-luna"
''';

const codexCurrent = <String, dynamic>{
  'providers': [
    {'id': 'magpie', 'name': 'Magpie', 'host': 'magpie.example', 'key': 'env MAGPIE_API_KEY', 'active': true},
    {'id': 'local', 'host': '127.0.0.1:8080', 'active': false},
  ],
  'profiles': ['fast'],
};

Map<String, Object?> _hook(
  String id,
  String event,
  String title,
  String purpose,
  String without, [
  Map<String, Object?> extra = const {},
]) => {
  'id': id,
  'event': event,
  'title': title,
  'purpose': purpose,
  'without': without,
  'since': null,
  'enabled': true,
  'supported': true,
  'trusted': null,
  ...extra,
};

Map<String, Object?> claudeHooks() => {
  'version': '2.1.310',
  'hooks': [
    _hook('approvals', 'PermissionRequest', '审批', '需要批准时在 Tap-Code 的对话页上显示卡片', '关闭后只能在终端里批准'),
    _hook('display', 'MessageDisplay', '提问前的说明', '提问之前把说明显示在对话里', '关闭后提问前的说明不显示', {'since': '2.1.152'}),
    _hook('statusline', 'statusLine', '额度', '读取账号的额度与上下文用量', '关闭后状态栏不显示额度', {'enabled': false}),
  ],
};

Map<String, Object?> codexHooks() => {
  'version': '0.170.0',
  'hooks': [
    _hook('approvals', 'PermissionRequest', '审批', '需要批准时在 Tap-Code 的对话页上显示卡片', '关闭后只能在终端里批准', {
      'since': '0.166.0',
      'trusted': true,
    }),
    _hook('stop', 'Stop', '完成通知', '一轮完成时通知 Tap-Code', '关闭后完成的时刻靠终端画面判断', {'since': '0.166.0', 'trusted': false}),
  ],
};

/// 假的設定檔：記下每次存進去的內容。
class FakeFile {
  FakeFile(this.path, this.content);

  final String path;
  String content;
  var version = 1;
  final saved = <String>[];

  /// 下一次存檔丟的錯（存不進去、別處剛改過）。
  ApiError? fail;

  ConfigDoc doc() => ConfigDoc(
    DocSource(
      load: () async => AgentFileOpened(path: path, content: content, etag: 'v$version', exists: true),
      save: (next, etag) async {
        final failure = fail;
        if (failure != null) {
          fail = null;
          throw failure;
        }
        saved.add(next);
        content = next;
        version += 1;
        return 'v$version';
      },
    ),
  );

  Map<String, dynamic> get json => jsonDecode(content) as Map<String, dynamic>;
}

FakeFile claudeFile([Map<String, dynamic> settings = claudeSettings]) =>
    FakeFile('~/.claude/settings.json', settingsText(settings));

/// 頁面放在跟網頁端一樣的位置：上面 68（標題列 52、留白 16）、左右 20。
Widget _host(Widget page, Brightness brightness, {bool touch = true}) => pagesApp(
  UiScale(
    touch: touch,
    child: Builder(
      builder: (context) => ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 68, 20, 20),
          child: DefaultTextStyle.merge(
            style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
            child: page,
          ),
        ),
      ),
    ),
  ),
  brightness,
);

/// 小頁面推入的下一層（Codex 供應者的編輯頁）：照電腦上右邊那一欄，只畫最上面一層（下面那一頁收起），上面一列是
/// 「返回」與這一層的標題。
class LevelHost extends StatefulWidget {
  const LevelHost({super.key, required this.child});

  final Widget child;

  @override
  State<LevelHost> createState() => _LevelHostState();
}

class _LevelHostState extends State<LevelHost> {
  final _levels = <({String title, WidgetBuilder builder})>[];

  void _pop() {
    if (_levels.isNotEmpty) setState(_levels.removeLast);
  }

  @override
  Widget build(BuildContext context) => SplitLevels(
    epoch: 0,
    push: (title, back, builder) => setState(() => _levels.add((title: title, builder: builder))),
    pop: _pop,
    child: switch (_levels.lastOrNull) {
      null => widget.child,
      final level => Column(
        key: ValueKey(_levels.length),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            button: true,
            label: '返回',
            onTap: _pop,
            child: GestureDetector(
              onTap: _pop,
              child: Text(level.title, style: TextStyle(color: TapTheme.colorsOf(context).fg)),
            ),
          ),
          Builder(builder: level.builder),
        ],
      ),
    },
  );
}

Future<ConfigDoc> pumpPage(
  WidgetTester tester,
  String agent,
  String page,
  FakeFile file, {
  Brightness brightness = Brightness.light,
  Map<String, dynamic>? current,
  PagesApi? api,
  VoidCallback? onEditFile,
  bool desktop = false,
}) async {
  if (desktop) {
    tester.view.physicalSize = const Size(566, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  } else {
    await phone1x(tester);
  }
  final doc = file.doc();
  addTearDown(doc.dispose);
  final build = settingsPagesOf(agent)!.pages[page]!;
  await tester.pumpWidget(
    _host(
      LevelHost(
        child: Builder(
          builder: (context) =>
              build(PageProps(doc: doc, api: api ?? PagesApi({}), current: current, onEditFile: onEditFile ?? () {})),
        ),
      ),
      brightness,
      touch: !desktop,
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  return doc;
}

/// 等存檔做完（不等 6 秒的「已保存」）。
Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

/// 在下拉選單裡選一項。
Future<void> choose(WidgetTester tester, String label, String option) async {
  await tester.tap(named(label).first);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(find.text(option).last);
  await settle(tester);
}

Future<void> type(WidgetTester tester, String label, String text) async {
  final field = find.descendant(of: find.bySemanticsLabel(label), matching: find.byType(EditableText));
  await tester.tap(field.first);
  await tester.pump();
  await tester.enterText(field.first, text);
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await settle(tester);
}

Rect rectOf(WidgetTester tester, Finder finder) => tester.getRect(finder.first);

/// 「Tap-Code 的 hook」頁：假的後端與工作區。
Future<({PagesApi api, AgentScope scope, PagesWorkspace workspace})> pumpHooks(
  WidgetTester tester,
  String agent,
  Map<String, Object?> hooks, {
  Brightness brightness = Brightness.light,
  List<Map<String, Object?>> sessions = const [],
}) async {
  await phone1x(tester);
  var data = hooks;
  final api = PagesApi({
    'GET /info': (uri, body) => {
      'backendId': 'b1',
      'host': 'test',
      'agents': [
        {'id': 'claude', 'name': 'Claude Code', 'available': true, 'executable': '/usr/bin/claude'},
        {'id': 'codex', 'name': 'Codex', 'available': true, 'executable': '/usr/bin/codex'},
      ],
      'capabilities': <String, Object?>{},
    },
    'GET /agents/$agent/hooks': (uri, body) => data,
    for (final hook in hooks['hooks']! as List)
      'PUT /agents/$agent/hooks/${(hook as Map)['id']}': (uri, body) => data = {
        ...data,
        'hooks': [
          for (final item in data['hooks']! as List)
            (item as Map)['id'] == hook['id'] ? {...item, 'enabled': (body! as Map)['enabled']} : item,
        ],
      },
    'POST /sessions/s1/reconnect': (uri, body) => {'pending': true},
  });
  final workspace = PagesWorkspace(
    api,
    sessions: [
      for (final fields in sessions) pagesSession('${fields['id']}', {'agent': agent, ...fields}),
    ],
  );
  final controller = SettingsController(
    workspace: workspace,
    prefs: Prefs.memory(),
    servers: Servers(MemoryStore()),
    touch: true,
  );
  await tester.pump();
  final scope = AgentScope(controller: controller, id: agent);
  addTearDown(() {
    scope.dispose();
    controller.dispose();
  });
  await tester.pumpWidget(_host(AgentHooksPage(scope: scope), brightness));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  return (api: api, scope: scope, workspace: workspace);
}

void main() {
  group('Claude Code', () {
    for (final brightness in lightOnly) {
      for (final page in ['connection', 'model', 'permissions', 'env', 'other']) {
        testWidgets('$page（${brightness.name}）', (tester) async {
          await pumpPage(tester, 'claude', page, claudeFile(), brightness: brightness);
          expect(find.text('更改自动保存至 settings.json'), findsOneWidget);
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('goldens/agent_claude_${page}_${brightness.name}.png'),
          );
        });
      }
    }

    testWidgets('連線（手機）：頂部保存狀態與 Bento 卡片欄位由上而下對齊且不重疊', (tester) async {
      await pumpPage(tester, 'claude', 'connection', claudeFile());
      // 舊預期寫死退役 React 網頁純文字狀態列座標 70.3；781aa0f3／cc7091f9 將設定頁升級為 Bento 樣式並為 StatusLine
      // 加上圓角膠囊內距（vertical: 3 * k, minHeight: 24 * k）後文字頂緣下移至 72.0，下方卡片間距亦隨之調整。
      // 改為檢查相對排版：各區塊由上而下嚴格依序排列不重疊、控制項左緣在卡片內對齊且尺寸符合手機規格。
      final status = rectOf(tester, find.text('更改自动保存至 settings.json'));
      final authTitle = rectOf(tester, find.text('认证'));
      final select = rectOf(tester, named('认证方式'));
      final key = rectOf(tester, find.bySemanticsLabel('密钥'));
      final envHint = rectOf(tester, find.text('env.ANTHROPIC_AUTH_TOKEN'));
      final apiTitle = rectOf(tester, find.text('API 地址'));
      final attrTitle = rectOf(tester, find.text('归属标识'));
      final note = rectOf(tester, find.textContaining('Claude Code 一次只使用一种认证'));

      expect(status.top, greaterThanOrEqualTo(68));
      expect(authTitle.top, greaterThan(status.bottom));
      expect(select.top, greaterThan(authTitle.bottom));
      // 共用的下拉選單（TapSelect）：觸控 40 高；手機上排在名稱下面時與輸入框一樣撐滿。
      expect(select.height, closeTo(40, 0.2));
      expect(select.width, closeTo(332, 1.0));
      expect(key.top, greaterThan(select.bottom));
      expect(key.left, closeTo(select.left, 0.5));
      expect(key.width, closeTo(332, 1.0));
      expect(envHint.top, greaterThan(key.bottom));
      expect(apiTitle.top, greaterThan(envHint.bottom));
      expect(attrTitle.top, greaterThan(apiTitle.bottom));
      expect(note.top, greaterThan(attrTitle.bottom));
    });

    testWidgets('连线（電腦）：左邊名稱、右邊輸入的兩欄', (tester) async {
      await pumpPage(tester, 'claude', 'connection', claudeFile(), desktop: true);
      final label = rectOf(tester, find.text('认证'));
      final select = rectOf(tester, named('认证方式'));
      // 網頁端：名稱那一欄 91 寬，輸入從 103 之後開始（卡片內距 15 起算）。
      expect(select.left - label.left, closeTo(103, 0.5));
      // 名稱與右邊第一個控制項（認證方式）的字置中對齊，不懸在整欄的中間。
      expect(label.center.dy, moreOrLessEquals(select.center.dy, epsilon: 0.5));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/agent_claude_connection_desktop.png'));
    });

    testWidgets('連線：打完字按回車才存，只改那一項；存好可以撤銷', (tester) async {
      final file = claudeFile();
      await pumpPage(tester, 'claude', 'connection', file);
      await type(tester, '代理', 'http://127.0.0.1:1080');
      expect(file.saved, hasLength(1));
      expect(file.json['env']['HTTPS_PROXY'], 'http://127.0.0.1:1080');
      expect(file.json['env']['ANTHROPIC_AUTH_TOKEN'], 'sk-test-0000');
      expect((file.json['env'] as Map).keys.toList(), (claudeSettings['env'] as Map).keys.toList());
      expect(find.text('已保存至 settings.json'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('撤销'));
      await settle(tester);
      expect(file.json, claudeSettings);
      // 清空就拿掉那個鍵。
      await type(tester, 'API 地址', '');
      expect((file.json['env'] as Map).containsKey('ANTHROPIC_BASE_URL'), isFalse);
      // 「已保存」那一行的 6 秒計時走完。
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('連線：換一種認證先記著，填了才存，原來的那一種拿掉', (tester) async {
      final file = claudeFile();
      await pumpPage(tester, 'claude', 'connection', file);
      await choose(tester, '认证方式', 'API Key');
      expect(file.saved, isEmpty);
      expect(find.text('填写后，原来的Auth Token将被移除'), findsOneWidget);
      expect(find.text('env.ANTHROPIC_API_KEY'), findsOneWidget);
      await type(tester, '密钥', 'sk-ant-test-1111');
      expect(claudeAuth(file.json), (mode: ClaudeAuth.key, value: 'sk-ant-test-1111'));
      expect((file.json['env'] as Map).containsKey('ANTHROPIC_AUTH_TOKEN'), isFalse);
      expect(find.text('填写后，原来的Auth Token将被移除'), findsNothing);
      // 改用登入的帳號：按了才拿掉。
      await choose(tester, '认证方式', '登录的账号（claude /login）');
      expect(find.text('不在设置里写密钥'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('改用登录的账号（移除现在的API Key）'));
      await settle(tester);
      expect(claudeAuth(file.json).mode, ClaudeAuth.login);
      expect(find.bySemanticsLabel('改用登录的账号（移除现在的API Key）'), findsNothing);
    });

    testWidgets('連線：分段選擇選了馬上存', (tester) async {
      final file = claudeFile();
      await pumpPage(tester, 'claude', 'connection', file);
      await tester.tap(find.bySemanticsLabel('不发送'));
      await settle(tester);
      expect(file.json['env']['CLAUDE_CODE_ATTRIBUTION_HEADER'], '0');
      await tester.tap(find.bySemanticsLabel('不设（发送）'));
      await settle(tester);
      expect((file.json['env'] as Map).containsKey('CLAUDE_CODE_ATTRIBUTION_HEADER'), isFalse);
    });

    testWidgets('模型：強度、總是思考、模型對應', (tester) async {
      final file = claudeFile();
      await pumpPage(tester, 'claude', 'model', file);
      await choose(tester, '思考强度', 'Extra high');
      expect(file.json['effortLevel'], 'xhigh');
      await tester.tap(find.bySemanticsLabel('关'));
      await settle(tester);
      expect(file.json['alwaysThinkingEnabled'], false);
      await tester.tap(find.bySemanticsLabel('不设'));
      await settle(tester);
      expect(file.json.containsKey('alwaysThinkingEnabled'), isFalse);
      await type(tester, 'Opus 对应', 'glm-5');
      expect(file.json['env']['ANTHROPIC_DEFAULT_OPUS_MODEL'], 'glm-5');
    });

    testWidgets('模型：設定檔裡寫了清單上沒有的強度照樣列出來', (tester) async {
      await pumpPage(tester, 'claude', 'model', claudeFile({'effortLevel': 'max'}));
      expect(tester.getSemantics(named('思考强度').first).value, 'max');
    });

    testWidgets('權限：審批模式與規則存回同一個檔', (tester) async {
      final file = claudeFile();
      await pumpPage(tester, 'claude', 'permissions', file);
      expect(find.text('Bash(npm run test:*)'), findsOneWidget);
      await choose(tester, '审批模式', '计划模式');
      expect(file.json['permissions']['defaultMode'], 'plan');
      await tester.tap(find.bySemanticsLabel('移除拒绝的 Read(./.env)'));
      await settle(tester);
      expect((file.json['permissions'] as Map).containsKey('deny'), isFalse);
      expect(file.json['permissions']['allow'], ['Bash(npm run test:*)', 'Read(./docs/**)']);
    });

    // 共用的下拉選單（TapSelect）：電腦 34、觸控 40 高；電腦上照最長的那一項寬（至少 180、最多 260），手機上撐滿；字從左框
    // 往內 12（框 1、內距 11），右邊上下箭頭；選中最長的那一項時字也完整。規則的種類固定 96 寬（加入列不跟著跳）。
    for (final desktop in [false, true]) {
      testWidgets('權限：下拉選單電腦照字寬、手機撐滿，選中最長的那一項時字不省略（${desktop ? '電腦' : '手機'}）', (tester) async {
        final settings = jsonDecode(jsonEncode(claudeSettings)) as Map<String, dynamic>;
        (settings['permissions'] as Map).remove('defaultMode');
        await pumpPage(tester, 'claude', 'permissions', claudeFile(settings), desktop: desktop);
        final mode = rectOf(tester, named('审批模式'));
        final text = find.descendant(of: named('审批模式').first, matching: find.text('不设（每次询问）'));
        expect(tester.renderObject<RenderParagraph>(text).didExceedMaxLines, isFalse);
        expect(mode.height, moreOrLessEquals(desktop ? 34 : 40, epsilon: 0.1));
        if (desktop) {
          expect(mode.width, inInclusiveRange(180 - 0.5, 260 + 0.5));
        } else {
          // 與連線頁的輸入框一樣寬（卡片裡整欄）。
          expect(mode.width, moreOrLessEquals(332, epsilon: 1));
        }
        expect(tester.getRect(text).left - mode.left, moreOrLessEquals(12, epsilon: 0.1));
        final arrow = tester.getRect(find.descendant(of: named('审批模式').first, matching: find.byType(TapIconView)));
        expect(mode.right - arrow.right, moreOrLessEquals(10, epsilon: 0.1));
        final kind = rectOf(tester, named('规则的种类'));
        expect(kind.width, moreOrLessEquals(96, epsilon: 0.5));
        expect(kind.height, moreOrLessEquals(desktop ? 34 : 40, epsilon: 0.1));
        // 「额外的目录」那一列的名稱與種類選單同寬：兩個輸入框的左緣對齊。
        Rect input(String label) => tester.getRect(
          find.descendant(of: find.bySemanticsLabel(label), matching: find.byType(EditableText)).first,
        );
        expect(input('额外的目录').left, moreOrLessEquals(input('规则').left, epsilon: 0.1));
      });
    }

    testWidgets('環境變數：只列沒有自己那一頁的；改值、改名、移除、添加', (tester) async {
      final file = claudeFile();
      await pumpPage(tester, 'claude', 'env', file);
      expect(find.bySemanticsLabel('DISABLE_TELEMETRY 的值'), findsOneWidget);
      expect(find.bySemanticsLabel('ANTHROPIC_AUTH_TOKEN 的值'), findsNothing);
      await type(tester, 'MAX_THINKING_TOKENS 的值', '64000');
      expect(file.json['env']['MAX_THINKING_TOKENS'], '64000');
      // 改名照原本的位置換掉。
      final names = find.descendant(of: find.bySemanticsLabel('环境变量的名称'), matching: find.byType(EditableText));
      await tester.tap(names.first);
      await tester.pump();
      await tester.enterText(names.first, 'NO_TELEMETRY');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settle(tester);
      final keys = (file.json['env'] as Map).keys.toList();
      expect(keys.indexOf('NO_TELEMETRY'), (claudeSettings['env'] as Map).keys.toList().indexOf('DISABLE_TELEMETRY'));
      expect(keys, isNot(contains('DISABLE_TELEMETRY')));
      await tester.tap(find.bySemanticsLabel('移除 NO_TELEMETRY'));
      await settle(tester);
      expect((file.json['env'] as Map).containsKey('NO_TELEMETRY'), isFalse);
      // 添加：名稱不對時說明，不存。
      final before = file.saved.length;
      await tester.enterText(
        find.descendant(of: find.bySemanticsLabel('新的环境变量名称'), matching: find.byType(EditableText)),
        '1BAD',
      );
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('添加'));
      await settle(tester);
      expect(find.text('名称只能包含英文字母、数字与 _，且不能以数字开头'), findsOneWidget);
      expect(file.saved, hasLength(before));
      await tester.enterText(
        find.descendant(of: find.bySemanticsLabel('新的环境变量名称'), matching: find.byType(EditableText)),
        'FOO',
      );
      await tester.enterText(
        find.descendant(of: find.bySemanticsLabel('新的环境变量的值'), matching: find.byType(EditableText)),
        'bar',
      );
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('添加'));
      await settle(tester);
      expect(file.json['env']['FOO'], 'bar');
      expect(find.bySemanticsLabel('FOO 的值'), findsOneWidget);
    });

    for (final desktop in [false, true]) {
      testWidgets('環境變數：手機上一個變數兩行、變數之間一條分隔線；電腦上一列一個（${desktop ? '電腦' : '手機'}）', (tester) async {
        await pumpPage(tester, 'claude', 'env', claudeFile(), desktop: desktop);
        final names = find.bySemanticsLabel('环境变量的名称');
        expect(names, findsNWidgets(2));
        final firstValue = rectOf(tester, find.bySemanticsLabel('DISABLE_TELEMETRY 的值'));
        final secondName = tester.getRect(names.at(1));
        final secondValue = rectOf(tester, find.bySemanticsLabel('MAX_THINKING_TOKENS 的值'));
        if (desktop) {
          expect(secondName.top, moreOrLessEquals(secondValue.top, epsilon: 0.1));
          expect(secondValue.top - firstValue.bottom, moreOrLessEquals(6, epsilon: 0.1));
        } else {
          // 上下各 10、線 1。
          expect(secondName.top - firstValue.bottom, moreOrLessEquals(21, epsilon: 0.1));
          expect(secondValue.top, greaterThan(secondName.bottom));
        }
      });
    }

    testWidgets('環境變數：改名撞到已有的名稱時照實寫、不存', (tester) async {
      final file = claudeFile();
      await pumpPage(tester, 'claude', 'env', file);
      final names = find.descendant(of: find.bySemanticsLabel('环境变量的名称'), matching: find.byType(EditableText));
      await tester.tap(names.first);
      await tester.pump();
      await tester.enterText(names.first, 'MAX_THINKING_TOKENS');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settle(tester);
      expect(find.text('已存在 MAX_THINKING_TOKENS'), findsOneWidget);
      expect(file.saved, isEmpty);
    });

    testWidgets('環境變數：整段貼上，寫錯的說是第幾行', (tester) async {
      final file = claudeFile();
      await pumpPage(tester, 'claude', 'env', file);
      await tester.tap(find.bySemanticsLabel('批量粘贴'));
      await tester.pump();
      final box = find.descendant(of: find.bySemanticsLabel('批量粘贴环境变量'), matching: find.byType(EditableText));
      await tester.enterText(box, 'A=1\nB');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('全部添加'));
      await settle(tester);
      expect(find.text('第 2 行要写成「名称=值」'), findsOneWidget);
      await tester.enterText(box, 'export A=1\nB="x y"');
      await tester.pump();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/agent_claude_env_paste_light.png'));
      await tester.tap(find.bySemanticsLabel('全部添加'));
      await settle(tester);
      expect(file.json['env']['A'], '1');
      expect(file.json['env']['B'], 'x y');
      expect(find.bySemanticsLabel('批量粘贴环境变量'), findsNothing);
    });

    testWidgets('其他：回覆語言、更新頻道、少發請求', (tester) async {
      final file = claudeFile();
      await pumpPage(tester, 'claude', 'other', file);
      await type(tester, '回复语言', 'English');
      expect(file.json['language'], 'English');
      await choose(tester, '更新频道', '预览版（rc）');
      expect(file.json['autoUpdatesChannel'], 'rc');
      await tester.tap(find.bySemanticsLabel('关'));
      await settle(tester);
      expect(file.json['env']['CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC'], '0');
    });

    testWidgets('設定檔讀不懂：寫明原因，不畫欄位', (tester) async {
      await pumpPage(tester, 'claude', 'model', FakeFile('~/.claude/settings.json', '{ "model": '));
      expect(find.text('~/.claude/settings.json 格式有误，请在「原文」中修正'), findsOneWidget);
      expect(find.bySemanticsLabel('模型'), findsNothing);
    });

    testWidgets('存不進去：頂上寫原因；別處剛改過就重讀再套一次', (tester) async {
      final file = claudeFile();
      await pumpPage(tester, 'claude', 'other', file);
      file.fail = const ApiError('磁盘已满', 500);
      await type(tester, '回复语言', 'English');
      expect(find.text('磁盘已满'), findsOneWidget);
      expect(file.saved, isEmpty);
      // 別處把模型改了：這一項套在新的內容上。
      file
        ..content = settingsText({...claudeSettings, 'model': 'sonnet'})
        ..version += 1
        ..fail = const ApiError('已在别处修改', 409);
      await type(tester, '回复语言', '日本語');
      expect(file.json['language'], '日本語');
      expect(file.json['model'], 'sonnet');
    });

    test('總覽那幾列與讀不懂的原因', () async {
      final pages = settingsPagesOf('claude')!;
      final doc = claudeFile().doc();
      expect(pages.rows(doc, null), isNull);
      await doc.reload();
      expect(pages.rows(doc, null), [
        (label: '连线', value: 'Auth Token · relay.example · 代理 127.0.0.1:7890', page: 'connection'),
        (label: '模型', value: 'opus · High · 总是思考 · 对应 1 个', page: 'model'),
        (label: '权限', value: '自动接受编辑 · 允许 2 · 拒绝 1', page: 'permissions'),
        (label: '环境变量', value: '2 个', page: 'env'),
        (label: '其他', value: '中文 · 稳定版 · 少发请求', page: 'other'),
      ]);
      expect(pages.broken(doc), '');
      final bad = FakeFile('~/.claude/settings.json', '{').doc();
      await bad.reload();
      expect(pages.rows(bad, null), isNull);
      expect(pages.broken(bad), '格式有误');
      doc.dispose();
      bad.dispose();
    });
  });

  group('Codex', () {
    FakeFile file() => FakeFile('~/.codex/config.toml', codexConfig);

    for (final brightness in lightOnly) {
      for (final page in ['provider', 'model', 'approval']) {
        testWidgets('$page（${brightness.name}）', (tester) async {
          await pumpPage(tester, 'codex', page, file(), brightness: brightness, current: codexCurrent);
          expect(find.text('更改自动保存至 config.toml'), findsOneWidget);
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('goldens/agent_codex_${page}_${brightness.name}.png'),
          );
        });
      }
    }

    testWidgets('供應者：選了只改 model_provider 那一行；「编辑 config.toml」打開原文', (tester) async {
      final config = file();
      var edits = 0;
      await pumpPage(tester, 'codex', 'provider', config, current: codexCurrent, onEditFile: () => edits += 1);
      expect(tester.getSemantics(named('供应者').first).value, 'Magpie · magpie.example');
      expect(find.text(breakAnywhere('env MAGPIE_API_KEY')), findsOneWidget);
      await choose(tester, '供应者', 'local · 127.0.0.1:8080');
      expect(config.content, codexConfig.replaceFirst('model_provider = "magpie"', 'model_provider = "local"'));
      // 不設：拿掉那一行，其他的行、註解都不動。
      await choose(tester, '供应者', '不设（OpenAI 官方）');
      expect(config.content, codexConfig.replaceFirst('model_provider = "magpie"\n', ''));
      await tester.tap(find.bySemanticsLabel('编辑 config.toml'));
      await tester.pump();
      expect(edits, 1);
    });

    // 網頁端（Codex → 供应者、审批与沙箱）：沒設時選中的「不设（OpenAI 官方）」「不设（按需询问）」是完整的
    // （寬 158、138）；以前 App 截成「不设（OpenAI 官…」「不设（按需询…」。
    testWidgets('供應者、審批：沒設時選中的「不设（…）」不省略', (tester) async {
      final bare = FakeFile(
        '~/.codex/config.toml',
        codexConfig
            .replaceFirst('model_provider = "magpie"\n', '')
            .replaceFirst('approval_policy = "on-request"\n', ''),
      );
      for (final (page, label, text) in [('provider', '供应者', '不设（OpenAI 官方）'), ('approval', '审批', '不设（按需询问）')]) {
        await pumpPage(tester, 'codex', page, bare, current: codexCurrent);
        final shown = find.descendant(of: named(label).first, matching: find.text(text));
        expect(shown, findsOneWidget, reason: page);
        expect(tester.renderObject<RenderParagraph>(shown).didExceedMaxLines, isFalse, reason: page);
        expect(tester.getRect(shown).left - rectOf(tester, named(label)).left, moreOrLessEquals(12, epsilon: 0.1));
      }
    });

    testWidgets('模型：打字的回車才存，強度選了就存', (tester) async {
      final config = file();
      await pumpPage(tester, 'codex', 'model', config);
      await type(tester, '模型', 'gpt-6-luna');
      expect(config.content, contains('model = "gpt-6-luna"\nmodel_provider'));
      // 表格裡的同名鍵不動。
      expect(config.content, contains('[profiles.fast]\nmodel = "gpt-6-luna"'));
      await choose(tester, '思考强度', 'Minimal');
      expect(config.content, contains('model_reasoning_effort = "minimal"'));
      expect(find.text('已保存至 config.toml'), findsOneWidget);
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('審批與沙箱：沒設過的鍵加在最上層最後；有 profile 才列那一欄', (tester) async {
      final config = file();
      await pumpPage(tester, 'codex', 'approval', config, current: codexCurrent);
      await choose(tester, '审批', '从不询问');
      expect(config.content, contains('approval_policy = "never"'));
      await choose(tester, 'profile', 'fast');
      expect(
        config.content,
        contains('sandbox_mode = "workspace-write"\nprofile = "fast"\n\n[model_providers.magpie]'),
      );
      await tester.pump(const Duration(seconds: 7));

      final other = file();
      await pumpPage(tester, 'codex', 'approval', other);
      expect(named('profile'), findsNothing);
    });

    test('總覽那幾列', () async {
      final pages = settingsPagesOf('codex')!;
      final doc = file().doc();
      expect(pages.rows(doc, codexCurrent), isNull);
      await doc.reload();
      expect(pages.rows(doc, codexCurrent), [
        (label: '供应者', value: 'Magpie · magpie.example', page: 'provider'),
        (label: '模型', value: 'gpt-6.1-sol · High', page: 'model'),
        (label: '审批与沙箱', value: '按需询问 · 可写工作区', page: 'approval'),
      ]);
      expect(pages.broken(doc), '');
      doc.dispose();
    });
  });

  group('Tap-Code 的 hook', () {
    // 這個會話啟動時掛著已經關掉的「额度」。
    const drifted = [
      {
        'id': 's1',
        'hooks': ['approvals', 'display', 'statusline'],
      },
    ];

    for (final brightness in lightOnly) {
      testWidgets('Claude Code（${brightness.name}）', (tester) async {
        await pumpHooks(tester, 'claude', claudeHooks(), brightness: brightness, sessions: drifted);
        expect(find.text('更改自动保存，用于之后启动与重新连接的会话'), findsOneWidget);
        expect(find.text('需要 Claude Code 2.1.152 或更新版本 · 本机 v2.1.310'), findsOneWidget);
        expect(find.text('仍在使用已关闭的：额度'), findsOneWidget);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/agent_hooks_claude_${brightness.name}.png'),
        );
      });

      testWidgets('Codex（${brightness.name}）', (tester) async {
        await pumpHooks(tester, 'codex', codexHooks(), brightness: brightness);
        expect(find.text('Codex 已信任'), findsOneWidget);
        expect(find.text('尚未信任：下次启动时 Codex 会询问，可以在对话页上直接信任'), findsOneWidget);
        expect(find.text('运行中的会话'), findsNothing);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/agent_hooks_codex_${brightness.name}.png'),
        );
      });
    }

    testWidgets('位置照網頁端（claude-hooks-phone-light.txt）', (tester) async {
      await pumpHooks(tester, 'claude', claudeHooks(), sessions: drifted);
      expect(rectOf(tester, find.text('审批')).top, closeTo(121, 0.8));
      expect(rectOf(tester, find.text('需要批准时在 Tap-Code 的对话页上显示卡片')).top, closeTo(143, 0.8));
      expect(rectOf(tester, find.text('提问前的说明')).top, closeTo(176.3, 1));
      expect(rectOf(tester, find.text('额度')).top, closeTo(250.8, 1.2));
      expect(rectOf(tester, find.text('运行中的会话')).top, closeTo(399.1, 2.5));
      expect(rectOf(tester, find.text('跑一下测试，看看哪里有问题')).top, closeTo(430.8, 2.5));
    });

    testWidgets('開關：送 PUT，存好換上後端回的清單，頂上寫已保存', (tester) async {
      final page = await pumpHooks(tester, 'claude', claudeHooks(), sessions: drifted);
      await tester.tap(find.bySemanticsLabel('审批'));
      await settle(tester);
      expect(page.api.sent('PUT', '/agents/claude/hooks/approvals').single.$3, {'enabled': false});
      expect(find.text('已保存，之后启动与重新连接的会话使用新的设置'), findsOneWidget);
      expect(find.text('关闭后只能在终端里批准'), findsOneWidget);
      expect(find.text('仍在使用已关闭的：审批、额度'), findsOneWidget);
      // 打開「额度」：那個會話已經掛著，不再算多的。
      await tester.tap(find.bySemanticsLabel('额度'));
      await settle(tester);
      expect(page.api.sent('PUT', '/agents/claude/hooks/statusline').single.$3, {'enabled': true});
      expect(find.text('仍在使用已关闭的：审批'), findsOneWidget);
    });

    testWidgets('存不進去：頂上寫「保存失败：…」，開關照舊', (tester) async {
      final page = await pumpHooks(tester, 'claude', claudeHooks());
      page.api.routes['PUT /agents/claude/hooks/approvals'] = (uri, body) => const ApiError('没有权限', 403);
      await tester.tap(find.bySemanticsLabel('审批'));
      await settle(tester);
      expect(find.text('保存失败：没有权限'), findsOneWidget);
      expect(find.text('关闭后只能在终端里批准'), findsNothing);
    });

    testWidgets('還沒加上的會話：「重新连接」送到那個會話；排定了的按不下', (tester) async {
      final page = await pumpHooks(
        tester,
        'claude',
        claudeHooks(),
        sessions: const [
          {
            'id': 's1',
            'hooks': ['approvals'],
          },
        ],
      );
      expect(find.text('尚未加上：提问前的说明'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('重新连接'));
      await settle(tester);
      expect(page.api.sent('POST', '/sessions/s1/reconnect'), hasLength(1));
      page.workspace.put([
        pagesSession('s1', {
          'hooks': ['approvals'],
          'reconnect': {'pending': true},
        }),
      ]);
      await settle(tester);
      expect(find.text('已排定'), findsOneWidget);
    });

    testWidgets('讀不到：寫「读取失败」', (tester) async {
      final page = await pumpHooks(tester, 'claude', claudeHooks());
      page.api.routes.remove('GET /agents/claude/hooks');
      page.scope.hooks = null;
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(_host(AgentHooksPage(scope: page.scope), Brightness.light));
      await settle(tester);
      expect(find.textContaining('读取失败', findRichText: true), findsOneWidget);
    });
  });
}
