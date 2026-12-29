// 「设置 → 插件 → 互动式卡片」（lib/plugins/ui_cards/settings_page.dart）：每種 Agent 一個開關，照執行內核回的原因停用；
// 送出的請求、保存失敗、撤銷與舊執行內核沒有這項能力時照假的後端比。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/logic/backend_info.dart';
import 'package:tap_code/pages/settings/plugin_pages.dart' show activePageMetas;
import 'package:tap_code/plugins/ui_cards/settings_page.dart' show UiCardsSettings;
import 'package:tap_code/state/plugins.dart' show pluginStoreOf;
import 'package:tap_code/ui/agent_pages.dart' show SettingSwitch;

import '../plugins_fixture.dart';
import '../settings_test.dart' show FakeApi, fakeInfo, open, tapText;

const _codexTaken = 'Codex 配置已设置 developer_instructions，为避免覆盖，不会加入卡片说明';

/// 假的執行內核：開關照請求改，回整份清單。
class _Backend {
  /// [on]：開著的那幾個；預設全部開啟，與執行內核相同。
  _Backend({this.capable = true, this.enabled = true, this.problems = const {}, Set<String>? on})
    : on = on ?? {'claude', 'codex', 'agy'};

  final bool capable;
  final bool enabled;
  final Map<String, String> problems;
  final Set<String> on;

  /// 有值時 PUT 用它失敗。
  String? failure;

  List<Map<String, Object?>> get rows => [
    for (final (id, name) in const [('claude', 'Claude Code'), ('codex', 'Codex'), ('agy', 'Antigravity')])
      {
        'id': id,
        'name': name,
        'enabled': on.contains(id),
        'problem': ?problems[id],
        if (id == 'agy') 'note': '说明所在的文件夹会列入 Antigravity 对话的工作区',
      },
  ];

  Object? answer(String method, String path, Object? body) {
    if (path == '/info') return fakeInfo(capabilities: {'uiCardsAgents': capable});
    if (path == '/plugins') {
      final list = defaultPluginList();
      (list['plugins']! as List).add({
        'manifest': {
          'id': 'ui-cards',
          'name': '互动式卡片',
          'version': '1.0.0',
          'apiVersion': 2,
          'author': 'Tap-Code',
          'summary': '回复里的互动式卡片',
          'description': '回复里的互动式卡片',
          'entry': 'dist/main.js',
          'permissions': ['markdown.render'],
          'contributes': {
            'settingsPage': {'title': '互动式卡片'},
          },
        },
        'installed': true,
        'enabled': enabled,
        'group': 'default',
        'supported': true,
        'hash': 'ui-cards',
      });
      return list;
    }
    if (path == '/ui-cards/agents') return rows;
    if (method == 'PUT' && path.startsWith('/ui-cards/agents/')) {
      if (failure case final message?) throw ApiError(message, 400);
      final id = path.split('/').last;
      (body! as Map)['enabled'] == true ? on.add(id) : on.remove(id);
      return rows;
    }
    return null;
  }
}

Future<FakeApi> _open(WidgetTester tester, _Backend backend, {bool desktop = false}) async {
  final opened = await open(tester, brightness: Brightness.light, desktop: desktop, extra: backend.answer);
  await tapText(tester, '插件');
  await tapText(tester, '互动式卡片');
  return opened.workspace.api;
}

Finder _row(String id) => find.byKey(ValueKey('ui-cards:$id'));

SettingSwitch _switch(WidgetTester tester, String id) => tester.widget(_row(id));

/// 點一列；停用的列點不到東西（[disabled]），不必警告。
Future<void> _tap(WidgetTester tester, String id, {bool disabled = false}) async {
  await tester.ensureVisible(_row(id));
  await tester.pumpAndSettle();
  await tester.tap(_row(id), warnIfMissed: !disabled);
  await tester.pumpAndSettle();
}

/// 送出的開關，寫成「CLI: 開或關」。
List<String> _puts(FakeApi api) => [
  for (final (method, path, body) in api.requests)
    if (method == 'PUT' && path.startsWith('/ui-cards/agents/'))
      '${path.split('/').last}: ${(body! as Map)['enabled']}',
];

void main() {
  for (final desktop in [false, true]) {
    testWidgets('三种 Agent 各一个开关，默认开启；只送出改过的那一个，可以撤销（${desktop ? '电脑' : '手机'}）', (tester) async {
      final backend = _Backend();
      final api = await _open(tester, backend, desktop: desktop);
      expect(find.text('让以下 Agent 主动输出卡片'), findsOneWidget);
      expect(find.textContaining('对新开的会话生效'), findsOneWidget);
      for (final id in ['claude', 'codex', 'agy']) {
        expect(_switch(tester, id).value, isTrue, reason: id);
        expect(_switch(tester, id).onChanged, isNotNull, reason: id);
      }
      expect(find.text('说明所在的文件夹会列入 Antigravity 对话的工作区'), findsOneWidget);
      await _tap(tester, 'codex');
      expect(_puts(api).single, 'codex: false');
      expect(_switch(tester, 'codex').value, isFalse);
      expect(find.text('已保存'), findsWidgets);
      expect(find.textContaining('Claude Code、Antigravity 主动输出'), findsWidgets);
      await _tap(tester, 'claude');
      expect(_puts(api).last, 'claude: false');
      expect(_puts(api), hasLength(2));
      await tester.tap(find.text('撤销').first);
      await tester.pumpAndSettle();
      expect(_puts(api).last, 'claude: true');
      expect(_switch(tester, 'claude').value, isTrue);
      expect(_switch(tester, 'codex').value, isFalse);
    });
  }

  testWidgets('不能使用的 Agent 停用并写明原因，已打开的显示为关闭', (tester) async {
    final backend = _Backend(
      problems: const {'claude': '未安装', 'codex': _codexTaken, 'agy': '需要 1.5.32 或更高版本，当前为 1.5.26'},
    );
    final api = await _open(tester, backend);
    for (final MapEntry(key: id, value: problem) in backend.problems.entries) {
      expect(
        find.descendant(of: _row(id), matching: find.text(problem)),
        findsOneWidget,
        reason: id,
      );
      expect(_switch(tester, id).value, isFalse, reason: id);
      await _tap(tester, id, disabled: true);
    }
    expect(_puts(api), isEmpty);
    // 原因取代平時的說明，不同時寫兩段。
    expect(find.text('说明所在的文件夹会列入 Antigravity 对话的工作区'), findsNothing);
  });

  testWidgets('保存失败时写明原因，重试后保存', (tester) async {
    final backend = _Backend(on: {})..failure = '无法开启：未安装';
    final api = await _open(tester, backend);
    await _tap(tester, 'claude');
    expect(find.textContaining('保存失败'), findsWidgets);
    expect(find.textContaining('无法开启：未安装'), findsWidgets);
    backend.failure = null;
    await tester.tap(find.text('重试').first);
    await tester.pumpAndSettle();
    expect(_puts(api), hasLength(2));
    expect(backend.on, {'claude'});
    expect(_switch(tester, 'claude').value, isTrue);
  });

  testWidgets('旧的执行内核没有这项能力：不显示开关，也不发出请求', (tester) async {
    final backend = _Backend(capable: false);
    final api = await _open(tester, backend);
    expect(find.byType(UiCardsSettings), findsNothing);
    expect(find.text('停用'), findsOneWidget);
    expect(api.requests.where((request) => request.$2.startsWith('/ui-cards/')), isEmpty);
  });

  testWidgets('插件停用时没有设置页；旧的执行内核也不提示设置页', (tester) async {
    final api = await _open(tester, _Backend(enabled: false));
    expect(find.byType(UiCardsSettings), findsNothing);
    expect(find.textContaining('插件已停用'), findsOneWidget);
    expect(api.requests.where((request) => request.$2.startsWith('/ui-cards/')), isEmpty);
  });

  testWidgets('旧的执行内核上停用插件，不提示设置页', (tester) async {
    await _open(tester, _Backend(capable: false, enabled: false));
    expect(find.textContaining('插件已停用'), findsNothing);
  });

  test('搜索到的设置项也照执行内核的能力', () async {
    final backend = _Backend();
    final api = FakeApi()..extra = backend.answer;
    final store = pluginStoreOf(api);
    await store.refresh();
    List<String> titles(bool capable) => [
      for (final meta in activePageMetas(
        store,
        BackendInfo.fromJson(fakeInfo(capabilities: {'uiCardsAgents': capable})),
      ))
        meta.title,
    ];
    expect(titles(true), ['语言转换', '互动式卡片']);
    expect(titles(false), ['语言转换']);
    expect([for (final meta in activePageMetas(store, null)) meta.title], ['语言转换']);
  });
}
