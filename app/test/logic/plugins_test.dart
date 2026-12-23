// 插件的清單與狀態（lib/logic/plugins.dart）：搬自 web/src/plugins/plugins.test.ts（1 項，同樣的預期值），另加讀清單、
// 清單那一列的字、說明列與安裝前的確認。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/plugins.dart';

PluginEntry _entry({bool installed = true, bool enabled = true, bool supported = true, String? problem}) => PluginEntry(
  manifest: const PluginManifest(
    id: 'example',
    name: '示例插件',
    version: '1.2.0',
    apiVersion: 2,
    author: 'Tap-Code',
    icon: 'languages',
    summary: '',
    entry: 'dist/main.js',
    contributes: {},
  ),
  installed: installed,
  enabled: enabled,
  supported: supported,
  problem: problem,
  hash: 'abc',
);

void main() {
  test('狀態：未安装、已启用、已停用、无法运行', () {
    expect(pluginStatus(_entry(installed: false, enabled: false)), PluginStatus.available);
    expect(pluginStatus(_entry()), PluginStatus.enabled);
    expect(pluginStatus(_entry(enabled: false)), PluginStatus.disabled);
    expect(pluginStatus(_entry(supported: false)), PluginStatus.unsupported);
    expect(pluginStatusLabel[pluginStatus(_entry(supported: false))], '无法运行');
  });

  test('讀 GET /plugins 的回應', () {
    final list = PluginList.fromJson({
      'folder': 'plugins',
      'path': '/srv/tap/plugins',
      'apiVersion': 2,
      'plugins': [
        {
          'manifest': {
            'id': 'lang-convert',
            'name': '语言转换',
            'version': '2.0.0',
            'icon': 'languages',
            'tags': ['输入', '中文'],
            'permissions': ['composer.read', 'storage'],
            'contributes': {
              'settingsPage': {'title': '语言转换'},
            },
          },
          'installed': true,
          'enabled': false,
          'group': 'default',
          'supported': true,
          'hash': 'h1',
        },
        {'manifest': 'broken'},
      ],
    });
    expect(list.folder, 'plugins');
    expect(list.path, '/srv/tap/plugins');
    expect(list.plugins, hasLength(1));
    final entry = list.byId('lang-convert')!;
    expect(entry.manifest.tags, ['输入', '中文']);
    expect(entry.manifest.hasSettingsPage, isTrue);
    expect(entry.manifest.defaultEnabled, isTrue);
    expect(
      PluginManifest.fromJson({'id': 'lang-convert', 'name': '语言转换', 'defaultEnabled': false}).defaultEnabled,
      isFalse,
    );
    expect(entry.active, isFalse);
    expect(list.byId('nope'), isNull);
    // 沒寫 path 時照 folder。
    expect(PluginList.fromJson({'folder': 'x', 'plugins': []}).path, 'x');
  });

  test('清單那一列的字：狀態 · 簡介，沒裝而有問題時寫問題，出錯時寫錯誤', () {
    final entry = PluginEntry(
      manifest: const PluginManifest(id: 'a', name: 'A', summary: '回复里的代码块照语言上色'),
      installed: true,
      enabled: true,
    );
    expect(pluginRowText(entry), '已启用 · 回复里的代码块照语言上色');
    expect(pluginRowText(entry, error: '无法连接后端'), '无法连接后端');
    final broken = PluginEntry(
      manifest: const PluginManifest(id: 'b', name: 'B'),
      problem: 'plugin.json 读不懂',
    );
    expect(pluginRowText(broken), 'plugin.json 读不懂');
  });

  test('說明列：作者、標籤與設定頁摘要的第一項（裝了才有）', () {
    final entry = PluginEntry(
      manifest: const PluginManifest(id: 'a', name: 'A', author: 'Tap-Code', tags: ['输入', '中文']),
      installed: true,
    );
    expect(pluginMeta(entry, summary: ['简体 → 繁体', '手动转换']), ['Tap-Code', '输入', '中文', '简体 → 繁体']);
    final available = PluginEntry(manifest: entry.manifest);
    expect(pluginMeta(available, summary: ['简体 → 繁体']), ['Tap-Code', '输入', '中文']);
  });

  test('安裝自己做的插件前列出權限', () {
    const manifest = PluginManifest(id: 'x', name: '示例', permissions: ['composer.read', 'custom.thing']);
    expect(installConsent(manifest), '安装「示例」？\n\n它是自己做的插件，在沙箱里执行：不能连网、碰不到登录信息。它要用到：\n· 读取你按它的按钮时的草稿\n· custom.thing');
    expect(installConsent(const PluginManifest(id: 'y', name: '空')), endsWith('它要用到：\n· 不需要任何权限'));
  });
}
