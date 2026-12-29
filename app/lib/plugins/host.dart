// 插件宿主（網頁端 web/src/extensions/pluginHost.ts 的 syncPlugins 與 App.tsx 的插件同步）：照本機的插件清單（設定 → 插件
// 的開關）啟用、停用 App 裡的 Dart 版預設插件。內建插件以 Dart 重寫，App 不執行插件的
// JS；自己做的插件（plugins/custom/）還沒有 Dart 版，清單照列、在 App 裡不作用。
// - 代码高亮：Markdown 與檔案預覽的程式碼上色（lib/plugins/code_highlight/）。
// - 图表与公式：公式與 Mermaid 圖表（lib/plugins/diagrams/）。
// - 语言转换：輸入卡的轉換照舊由 lib/plugins/lang_convert/ 自己讀設定；這裡接上對話搜尋的簡繁對照。
// 清單是本機（第一台記住的伺服器）的，跟網頁端一樣：連上的其他伺服器的會話也照本機的開關。
import 'package:flutter/foundation.dart';

import '../state/plugins.dart';
import '../state/search_folding.dart';
import '../state/workspace.dart';
import '../ui/markdown_plugins.dart';
import 'host_native.dart' if (dart.library.js_interop) 'host_web.dart' as platform_plugins;
import 'lang_convert/folding.dart';

/// App 裡有 Dart 版的插件。
const dartPlugins = {'code-highlight', 'diagrams', 'lang-convert', 'cpa-quota', 'ui-cards'};

/// 「账号池额度 (CPA)」預設插件是否處於啟用狀態（未開啟時對一般使用者零打擾）。
final cpaQuotaPlugin = ValueNotifier<bool>(false);

/// 照清單換上 Markdown 的畫法與搜尋的簡繁對照（[active] 是插件在作用）。
void applyPlugins(bool Function(String id) active) {
  final highlight = active('code-highlight');
  final math = active('diagrams');
  final uiCards = active('ui-cards');
  final current = markdownPlugins.value;
  final hasUiCards = current.blocks.containsKey('openui');
  if ((current.highlight != null) != highlight || (current.math != null) != math || hasUiCards != uiCards) {
    markdownPlugins.value = platform_plugins.buildPlatformMarkdownPlugins(
      highlight: highlight,
      math: math,
      uiCards: uiCards,
    );
  }
  searchFolding.set(active('lang-convert') ? loadZhFolding : null);
  final cpa = active('cpa-quota');
  if (cpaQuotaPlugin.value != cpa) cpaQuotaPlugin.value = cpa;
}

class PluginHost {
  PluginHost._();

  /// App 裡的那一份。
  static final shared = PluginHost._();

  Workspace? _workspace;
  ServerSpace? _space;
  PluginStore? _store;

  /// 本機的插件清單（設定的「插件」頁用同一份）。
  PluginStore? get store => _store;

  /// 開始照工作區的本機同步（App 啟動時）。
  void watch(Workspace workspace) {
    _workspace?.removeListener(_follow);
    _workspace = workspace..addListener(_follow);
    _follow();
  }

  /// 本機換了（登入、本機移除後下一台成了本機）：改聽那一台。
  void _follow() {
    final space = _workspace?.spaces.where((space) => !space.direct && space.relay == null).firstOrNull;
    if (identical(space, _space)) return;
    _space?.unlisten(_message);
    _space?.offReady(_ready);
    _store?.removeListener(_sync);
    _space = space;
    _store = space == null ? null : pluginStoreOf(space.api);
    if (space == null) {
      applyPlugins((_) => false);
      return;
    }
    space.listen(_message);
    space.onReady(_ready);
    _store!.addListener(_sync);
    _store!.refresh();
  }

  /// 插件裝了、停了或設定改了（可能是另一台裝置）。
  void _message(Map<String, dynamic> message) {
    if (message['type'] == 'plugins') _store?.remoteChanged();
  }

  /// 連線接上（斷線期間插件可能被別的裝置改了）：重讀。
  void _ready() => _store?.remoteChanged();

  void _sync() {
    final store = _store;
    // 還沒讀到清單：先不換（讀不到就沿用上次的）。
    if (store == null || store.list == null) return;
    applyPlugins((id) => store.active(id) ?? false);
  }

  @visibleForTesting
  void reset() {
    _workspace?.removeListener(_follow);
    _workspace = null;
    _space = null;
    _store = null;
  }
}
