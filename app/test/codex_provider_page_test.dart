// 供應者表單驗收使用假的轉換接口，確認 App 把完整原文交給後端、保存版本與欄位動作，而非在 App 重寫 TOML。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/cli/codex_provider_page.dart';
import 'package:tap_code/pages/settings/parts.dart' show ArmedDangerButton, DangerAction;
import 'package:tap_code/ui/controls.dart' show TapButton;
import 'package:tap_code/ui/option_menu.dart' show DangerButton;

import 'agent_pages_test.dart' show FakeFile, codexConfig, pumpPage, settle, type, choose;
import 'pages_fakes.dart' show PagesApi, named;

const _provider = <String, dynamic>{
  'id': 'magpie',
  'name': 'Magpie',
  'host': 'magpie.example',
  'baseUrl': 'https://magpie.example/v1',
  'envKey': 'MAGPIE_API_KEY',
  'key': '环境变量 MAGPIE_API_KEY',
};

Future<void> _open(WidgetTester tester, String label) async {
  await tester.ensureVisible(find.bySemanticsLabel(label));
  await tester.tap(find.bySemanticsLabel(label));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// 打開某一個供應者的「⋯」，點其中一項。
Future<void> _menu(WidgetTester tester, String id, String item) async {
  await tester.ensureVisible(find.bySemanticsLabel('供应者 $id 的更多操作'));
  await tester.tap(find.bySemanticsLabel('供应者 $id 的更多操作'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(find.text(item).last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _close(WidgetTester tester) async {
  await tester.tap(find.bySemanticsLabel('返回').last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('新增供應者：標識驗證、建立與下一項修改均以最新原文保存；原文可撤銷', (tester) async {
    final file = FakeFile('~/.codex/config.toml', codexConfig);
    var providers = <Map<String, dynamic>>[_provider];
    const created = '$codexConfig\n[model_providers.proxy]\n';
    const updated = '${created}base_url = "https://proxy.example/v1"\n';
    final api = PagesApi({
      'GET /agents/codex/current': (_, _) => {'providers': providers},
      'POST /agents/codex/files/config/edit': (_, body) {
        final request = body! as Map;
        final edit = request['edit'] as Map;
        if (edit['action'] == 'create') {
          expect(request['content'], codexConfig);
          expect(edit, {'type': 'provider', 'action': 'create', 'id': 'proxy'});
          providers = [
            ...providers,
            {'id': 'proxy'},
          ];
          return {'content': created};
        }
        expect(request['content'], created);
        expect(edit, {
          'type': 'provider',
          'action': 'update',
          'id': 'proxy',
          'fields': {'baseUrl': 'https://proxy.example/v1'},
        });
        providers = [
          _provider,
          {'id': 'proxy', 'baseUrl': 'https://proxy.example/v1'},
        ];
        return {'content': updated};
      },
    });
    await pumpPage(tester, 'codex', 'provider', file, current: {'providers': providers}, api: api);
    await _open(tester, '新增供应者');
    await tester.tap(named('创建供应者'));
    await settle(tester);
    expect(find.text('字母、数字、下划线或连字符，最长 64 个字符。'), findsOneWidget);
    expect(api.sent('POST', '/agents/codex/files/config/edit'), isEmpty);
    await type(tester, '标识名称', 'openai');
    await tester.tap(named('创建供应者'));
    await settle(tester);
    expect(find.text('不能使用内置供应者的标识名称'), findsOneWidget);
    await type(tester, '标识名称', 'proxy');
    await tester.tap(named('创建供应者'));
    await settle(tester);
    expect(find.bySemanticsLabel('API 地址'), findsOneWidget);
    expect(file.saved, [created]);
    await type(tester, 'API 地址', 'https://proxy.example/v1');
    expect(file.saved, [created, updated]);
    expect(file.content, startsWith(codexConfig));
    await tester.tap(find.bySemanticsLabel('撤销').last);
    await settle(tester);
    expect(file.content, created);
    await _close(tester);
    expect(find.bySemanticsLabel('编辑供应者 proxy'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('選環境變數或直接密鑰時填寫後才切換，原驗證與未知設定交由後端保留', (tester) async {
    final file = FakeFile('~/.codex/config.toml', codexConfig);
    var provider = <String, dynamic>{..._provider};
    final api = PagesApi({
      'GET /agents/codex/current': (_, _) => {
        'providers': [provider],
      },
      'POST /agents/codex/files/config/edit': (_, body) {
        final request = body! as Map;
        final edit = request['edit'] as Map;
        expect(request['content'], codexConfig);
        expect(edit, {
          'type': 'provider',
          'action': 'update',
          'id': 'magpie',
          'fields': {'envKey': null, 'bearerToken': 'test-token', 'requiresOpenaiAuth': false},
        });
        provider = {..._provider, 'envKey': null, 'bearerToken': 'test-token'};
        return {
          'content': codexConfig.replaceFirst('env_key = "MAGPIE_API_KEY"', 'experimental_bearer_token = "test-token"'),
        };
      },
    });
    await pumpPage(
      tester,
      'codex',
      'provider',
      file,
      current: {
        'providers': [provider],
      },
      api: api,
    );
    await _open(tester, '编辑供应者 magpie');
    await choose(tester, '验证方式', '直接填写');
    expect(file.saved, isEmpty);
    expect(find.text('填写后保存新的验证方式。'), findsOneWidget);
    await type(tester, '密钥', 'test-token');
    expect(file.saved, hasLength(1));
    expect(file.content, contains('experimental_bearer_token = "test-token"'));
    expect(find.text('填写后保存新的验证方式。'), findsNothing);
    await _close(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('複製供應者時傳來源與新標識，複製後可編輯', (tester) async {
    final file = FakeFile('~/.codex/config.toml', codexConfig);
    var providers = <Map<String, dynamic>>[_provider];
    final api = PagesApi({
      'GET /agents/codex/current': (_, _) => {'providers': providers},
      'POST /agents/codex/files/config/edit': (_, body) {
        final edit = (body! as Map)['edit'];
        expect(edit, {'type': 'provider', 'action': 'copy', 'id': 'backup', 'source': 'magpie'});
        providers = [
          _provider,
          {..._provider, 'id': 'backup'},
        ];
        return {'content': '$codexConfig\n[model_providers.backup]\nname = "Magpie"\n'};
      },
    });
    await pumpPage(tester, 'codex', 'provider', file, current: {'providers': providers}, api: api);
    await _menu(tester, 'magpie', '复制');
    expect(find.text('创建后可编辑显示名称、API 地址与验证方式。'), findsOneWidget);
    await type(tester, '标识名称', 'backup');
    await tester.tap(named('创建供应者'));
    await settle(tester);
    expect(find.text('backup'), findsOneWidget);
    expect(file.saved, hasLength(1));
    await _close(tester);
    expect(find.bySemanticsLabel('编辑供应者 backup'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('刪除先確認；被使用的供應者顯示後端錯誤，不寫入', (tester) async {
    final file = FakeFile('~/.codex/config.toml', codexConfig);
    final api = PagesApi({
      'GET /agents/codex/current': (_, _) => {
        'providers': [_provider],
      },
      'POST /agents/codex/files/config/edit': (_, body) => const ApiError('供应者仍在使用，请先切换供应者', 400),
    });
    await pumpPage(
      tester,
      'codex',
      'provider',
      file,
      current: {
        'providers': [_provider],
      },
      api: api,
    );
    // 編輯頁最下面的刪除：第一下展開確認，確認鍵剛出現的 0.6 秒內按不下。
    await _open(tester, '编辑供应者 magpie');
    await tester.ensureVisible(find.widgetWithText(TapButton, '删除供应者'));
    await tester.tap(find.widgetWithText(TapButton, '删除供应者'));
    await settle(tester);
    expect(find.textContaining('删除供应者「Magpie」？'), findsOneWidget);
    await tester.tap(find.byType(ArmedDangerButton));
    await settle(tester);
    expect(api.sent('POST', '/agents/codex/files/config/edit'), isEmpty);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.byType(ArmedDangerButton));
    await settle(tester);
    expect(find.descendant(of: find.byType(DangerAction), matching: find.text('供应者仍在使用，请先切换供应者')), findsOneWidget);
    expect(find.byType(CodexProviderEditor), findsOneWidget);
    expect(file.saved, isEmpty);
    await _close(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('刪除未使用的供應者後返回清單，其餘設定保留', (tester) async {
    const content = '$codexConfig\n[model_providers.local]\nbase_url = "http://127.0.0.1:8080/v1"\n';
    final file = FakeFile('~/.codex/config.toml', content);
    var providers = <Map<String, dynamic>>[
      _provider,
      {'id': 'local', 'host': '127.0.0.1:8080'},
    ];
    final api = PagesApi({
      'GET /agents/codex/current': (_, _) => {'providers': providers},
      'POST /agents/codex/files/config/edit': (_, body) {
        final request = body! as Map;
        expect(request['content'], content);
        expect(request['edit'], {'type': 'provider', 'action': 'delete', 'id': 'local'});
        providers = [_provider];
        return {'content': codexConfig};
      },
    });
    await pumpPage(tester, 'codex', 'provider', file, current: {'providers': providers}, api: api);
    // 「⋯」裡的刪除在選單裡確認（與其他項目隔一條線）。
    await _menu(tester, 'local', '删除供应者');
    expect(find.textContaining('删除供应者「local」？'), findsOneWidget);
    expect(api.sent('POST', '/agents/codex/files/config/edit'), isEmpty);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.byType(DangerButton));
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.bySemanticsLabel('编辑供应者 local'), findsNothing);
    expect(find.bySemanticsLabel('编辑供应者 magpie'), findsOneWidget);
    expect(file.saved, [codexConfig]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('清單：正在用的標「当前使用」，其他的「设为当前」只改 model_provider；刪除不跟編輯、複製並排', (tester) async {
    final file = FakeFile('~/.codex/config.toml', codexConfig);
    final providers = <Map<String, dynamic>>[
      _provider,
      {'id': 'local', 'host': '127.0.0.1:8080'},
    ];
    final api = PagesApi({
      'GET /agents/codex/current': (_, _) => {'providers': providers},
    });
    await pumpPage(tester, 'codex', 'provider', file, current: {'providers': providers}, api: api);
    expect(find.text('当前使用'), findsOneWidget);
    expect(find.widgetWithText(TapButton, '设为当前'), findsOneWidget);
    expect(find.bySemanticsLabel('删除供应者 magpie'), findsNothing);
    expect(find.bySemanticsLabel('编辑供应者 local'), findsOneWidget);
    await tester.tap(find.widgetWithText(TapButton, '设为当前'));
    await settle(tester);
    expect(file.content, codexConfig.replaceFirst('model_provider = "magpie"', 'model_provider = "local"'));
    expect(find.text('当前使用'), findsOneWidget);
    expect(find.widgetWithText(TapButton, '设为当前'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('保存失敗顯示原因，保留輸入內容以供修正', (tester) async {
    final file = FakeFile('~/.codex/config.toml', codexConfig);
    final api = PagesApi({
      'GET /agents/codex/current': (_, _) => {
        'providers': [_provider],
      },
      'POST /agents/codex/files/config/edit': (_, body) => const ApiError('API 地址格式有误', 400),
    });
    await pumpPage(
      tester,
      'codex',
      'provider',
      file,
      current: {
        'providers': [_provider],
      },
      api: api,
    );
    await _open(tester, '编辑供应者 magpie');
    await type(tester, 'API 地址', 'invalid-url');
    final editor = find.byType(CodexProviderEditor);
    expect(find.descendant(of: editor, matching: find.text('API 地址格式有误')), findsOneWidget);
    final field = find.descendant(of: find.bySemanticsLabel('API 地址'), matching: find.byType(EditableText));
    expect(tester.widget<EditableText>(field).controller.text, 'invalid-url');
    expect(file.saved, isEmpty);
    await _close(tester);
    await tester.pumpWidget(const SizedBox());
  });

  for (final brightness in Brightness.values) {
    testWidgets('高階驗證保留原文維護（${brightness.name}）', (tester) async {
      final file = FakeFile('~/.codex/config.toml', codexConfig);
      final provider = {..._provider, 'authManaged': true, 'authNote': '通过命令获取访问令牌'};
      final api = PagesApi({
        'GET /agents/codex/current': (_, _) => {
          'providers': [provider],
        },
      });
      await pumpPage(
        tester,
        'codex',
        'provider',
        file,
        brightness: brightness,
        current: {
          'providers': [provider],
        },
        api: api,
      );
      await _open(tester, '编辑供应者 magpie');
      expect(find.text('高级验证（在原文中维护）'), findsOneWidget);
      expect(find.bySemanticsLabel('验证方式'), findsNothing);
      expect(find.bySemanticsLabel('密钥'), findsNothing);
      // 連同頁面的底色一起截（編輯頁自己沒有底色）。
      await expectLater(
        find.ancestor(of: find.byType(CodexProviderEditor), matching: find.byType(ColoredBox)).first,
        matchesGoldenFile('goldens/codex_provider_editor_${brightness.name}.png'),
      );
      await _close(tester);
    });
  }
}
