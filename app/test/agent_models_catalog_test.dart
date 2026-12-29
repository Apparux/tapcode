import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/settings/agent_models_section.dart';
import 'package:tap_code/pages/settings/agent_scope.dart';
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'settings_test.dart' show FakeApi, FakeWorkspace;

class _CatalogApi extends FakeApi {
  _CatalogApi({this.isRelay = false});

  final bool isRelay;
  var autoSync = true;
  var synced = false;
  var cachedCount = 0;
  var customModels = <String>[];
  final calls = <String>[];

  Map<String, dynamic> _payload({String? message}) => {
    'models': [
      {'id': 'opus', 'name': 'Opus', 'minCliVersion': '2.1.0'},
      for (final m in customModels) {'id': m, 'name': m, 'description': '自定义模型'},
    ],
    'default': {'model': 'opus'},
    'defaults': {'model': 'opus'},
    'meta': {
      'source': cachedCount > 0 ? 'relay' : 'local',
      'updatedAt': cachedCount > 0 ? 1766000000000 : null,
      'cachedCount': cachedCount,
      'observedCount': 1,
      'customModels': customModels,
      'isRelay': isRelay,
      'endpoint': isRelay ? '127.0.0.1:8317' : null,
      'manifest': {
        'version': 1,
        'synced': synced,
        'autoSync': autoSync,
        'updatedAt': synced ? '2026-12-19T00:00:00Z' : '2026-12-18T00:00:00Z',
        'builtinUpdatedAt': '2026-12-18T00:00:00Z',
        'syncedAt': synced ? 1766000000000 : null,
        'source': 'GitHub（tapaixx/Tap-Code）',
        'customUrl': false,
        'count': 37,
      },
    },
    'message': ?message,
  };

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    calls.add('GET $path');
    if (path == '/agents/claude/models') return _payload() as T;
    if (path == '/info') {
      return {
        'agents': [
          {'id': 'claude', 'name': 'Claude Code', 'available': true, 'executable': '/usr/bin/claude'},
        ],
        'capabilities': const <String, dynamic>{},
      } as T;
    }
    return super.get<T>(path, wait: wait);
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    calls.add('POST $path');
    if (path == '/agents/claude/models/refresh') {
      if (isRelay) {
        cachedCount = 2;
        return _payload(message: '已从中转地址更新 2 个模型并保存至本地缓存') as T;
      }
      return _payload(message: '已重新读取本地模型清单（不连接官方接口）') as T;
    }
    if (path == '/models/manifest/sync') {
      synced = true;
      return (_payload()['meta'] as Map<String, dynamic>)['manifest'] as T;
    }
    return super.post<T>(path, body, wait);
  }

  @override
  Future<T> patch<T>(String path, [Object? body]) async {
    calls.add('PATCH $path $body');
    if (path == '/models/manifest' && body is Map && body['autoSync'] is bool) {
      autoSync = body['autoSync'] as bool;
      return (_payload()['meta'] as Map<String, dynamic>)['manifest'] as T;
    }
    return super.patch<T>(path, body);
  }

  @override
  Future<T> put<T>(String path, [Object? body]) async {
    calls.add('PUT $path $body');
    if (path == '/agents/claude/models/custom' && body is Map && body['models'] is List) {
      customModels = [for (final item in body['models'] as List) '$item'];
      return _payload() as T;
    }
    return super.put<T>(path, body);
  }

  @override
  Future<T> delete<T>(String path) async {
    calls.add('DELETE $path');
    if (path == '/agents/claude/models/cache') {
      cachedCount = 0;
      return _payload() as T;
    }
    return super.delete<T>(path);
  }
}

class _CatalogWorkspace extends FakeWorkspace {
  _CatalogWorkspace(super.servers, this.mine);

  final _CatalogApi mine;

  @override
  FakeApi get api => mine;
}

Future<void> _pumpSection(WidgetTester tester, _CatalogApi api) async {
  tester.view.physicalSize = const Size(520, 960);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  final servers = Servers(MemoryStore());
  final workspace = _CatalogWorkspace(servers, api);
  addTearDown(workspace.dispose);
  final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: false);
  addTearDown(controller.dispose);
  final scope = AgentScope(controller: controller, id: 'claude');
  addTearDown(scope.dispose);

  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      builder: (context, child) => UiScale(
        touch: false,
        child: TapThemeScope(
          brightness: Brightness.light,
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontFamily: testSans),
            child: child!,
          ),
        ),
      ),
      home: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: AgentModelCatalogSection(scope: scope),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  test('AgentModels 解析 meta、manifest 与 minCliVersion', () {
    final parsed = AgentModels.fromJson({
      'models': [
        {'id': 'gpt-6.1-sol', 'name': 'GPT-6.1 Sol', 'minCliVersion': '0.166.0'},
      ],
      'default': {'model': 'gpt-6.1-sol'},
      'meta': {
        'source': 'local',
        'cachedCount': 0,
        'observedCount': 2,
        'customModels': ['my-model'],
        'isRelay': false,
        'manifest': {
          'version': 1,
          'synced': true,
          'autoSync': false,
          'updatedAt': '2026-12-19T00:00:00Z',
          'builtinUpdatedAt': '2026-12-18T00:00:00Z',
          'source': 'GitHub（tapaixx/Tap-Code）',
          'count': 37,
        },
      },
    });
    expect(parsed.models.single.minCliVersion, '0.166.0');
    expect(parsed.meta?.observedCount, 2);
    expect(parsed.meta?.customModels, ['my-model']);
    expect(parsed.meta?.manifest?.autoSync, isFalse);
    expect(parsed.meta?.manifest?.synced, isTrue);
  });

  testWidgets('官方模式仅显示本地清单、公开清单同步开关与自定义模型，不提供直连官方刷新按钮', (tester) async {
    final api = _CatalogApi(isRelay: false);
    await _pumpSection(tester, api);

    expect(find.text('重新读取本地清单'), findsOneWidget);
    expect(find.text('从中转刷新模型'), findsNothing);
    expect(find.textContaining('通过 CLI'), findsNothing);
    expect(find.text('从 GitHub 自动同步公开清单'), findsOneWidget);
    expect(find.text('立即同步公开清单'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('重新读取本地清单'));
    await tester.pumpAndSettle();
    expect(api.calls, contains('POST /agents/claude/models/refresh'));
    expect(find.text('已重新读取本地模型清单（不连接官方接口）'), findsOneWidget);

    await tester.tap(find.text('从 GitHub 自动同步公开清单'));
    await tester.pumpAndSettle();
    expect(api.autoSync, isFalse);
    expect(find.text('已关闭公开模型清单自动同步'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('立即同步公开清单'));
    await tester.pumpAndSettle();
    expect(api.synced, isTrue);
    expect(find.textContaining('已同步公开模型清单（2026-12-19'), findsOneWidget);

    await tester.enterText(find.byType(EditableText), 'custom-claude-9');
    await tester.tap(find.bySemanticsLabel('添加'));
    await tester.pumpAndSettle();
    expect(api.customModels, ['custom-claude-9']);
    expect(find.text('custom-claude-9'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('移除'));
    await tester.pumpAndSettle();
    expect(api.customModels, isEmpty);
    expect(find.text('custom-claude-9'), findsNothing);
  });

  testWidgets('非官方中转模式显示从中转刷新与清除中转缓存', (tester) async {
    final api = _CatalogApi(isRelay: true);
    await _pumpSection(tester, api);

    expect(find.text('从中转刷新模型'), findsOneWidget);
    expect(find.text('清除中转缓存'), findsNothing);

    await tester.tap(find.bySemanticsLabel('从中转刷新模型'));
    await tester.pumpAndSettle();
    expect(find.text('已从中转地址更新 2 个模型并保存至本地缓存'), findsOneWidget);
    expect(find.text('清除中转缓存'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('清除中转缓存'));
    await tester.pumpAndSettle();
    expect(api.calls, contains('DELETE /agents/claude/models/cache'));
    expect(find.text('清除中转缓存'), findsNothing);
  });
}
