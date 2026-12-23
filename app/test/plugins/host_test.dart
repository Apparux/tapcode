// 插件宿主（lib/plugins/host.dart）：照本機的插件清單換上、拿掉 Dart 版插件的畫法（程式碼上色、公式、搜尋的簡繁對照），
// 本機的清單照事件連線的 `plugins` 重讀。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/plugins/host.dart';
import 'package:tap_code/state/plugins.dart';
import 'package:tap_code/state/search_folding.dart';
import 'package:tap_code/ui/markdown_plugins.dart';

import '../plugins_fixture.dart';

/// 只回插件清單的假後端：[enabled] 改開關，記下讀了幾次。
class _Api extends Api {
  _Api() : super('http://fake');

  final enabled = <String, bool>{};
  var reads = 0;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    reads++;
    return defaultPluginList(enabled: enabled) as T;
  }
}

void main() {
  tearDown(() {
    markdownPlugins.value = const MarkdownPlugins();
    searchFolding.set(null);
  });

  test('照開關換上、拿掉畫法', () {
    applyPlugins((id) => true);
    expect(markdownPlugins.value.highlight, isNotNull);
    expect(markdownPlugins.value.highlightLater, isNotNull);
    expect(markdownPlugins.value.math, isNotNull);
    expect(searchFolding.canFold, isTrue);
    final before = markdownPlugins.value;
    // 一樣的開關不換（Markdown 不必重畫）。
    applyPlugins((id) => true);
    expect(identical(markdownPlugins.value, before), isTrue);
    applyPlugins((id) => id == 'diagrams');
    expect(markdownPlugins.value.highlight, isNull);
    expect(markdownPlugins.value.math, isNotNull);
    expect(searchFolding.canFold, isFalse);
  });

  test('清單：讀到了、伺服器上變了就重讀，插件的設定跟著加版本', () async {
    final api = _Api()..enabled['code-highlight'] = false;
    final store = pluginStoreOf(api);
    expect(store.active('code-highlight'), isNull);
    await store.refresh();
    expect(store.active('code-highlight'), isFalse);
    expect(store.active('diagrams'), isTrue);
    expect(store.active('不存在'), isFalse);
    api.enabled['code-highlight'] = true;
    store.remoteChanged();
    expect(store.revision, 1);
    await Future<void>.delayed(Duration.zero);
    expect(store.active('code-highlight'), isTrue);
    expect(api.reads, 2);
    expect(identical(pluginStoreOf(api), store), isTrue);
  });
}
