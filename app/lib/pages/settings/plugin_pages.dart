// 插件註冊的設定頁（網頁端 web/src/settingsPages.ts 與插件的 tap.settings.registerPage）：App 裡有 Dart 版、而且有設定頁的
// 插件各登記一頁。插件在作用時才有它的設定頁：設定第一層「插件」的摘要、設定搜尋的設定項、插件頁
// 底下的設定都照這裡。
import 'package:flutter/widgets.dart';

import '../../logic/backend_info.dart';
import '../../logic/settings_nav.dart';
import '../../state/plugins.dart';
import '../../plugins/lang_convert/settings_page.dart';
import '../../plugins/ui_cards/settings_page.dart';
import 'settings.dart';

/// 一個插件的設定頁。
class PluginSettingsPage {
  const PluginSettingsPage({
    required this.plugin,
    required this.meta,
    required this.summary,
    required this.builder,
    this.capability,
  });

  /// 插件的 ID。
  final String plugin;

  /// 名稱、關鍵字與設定項（搜尋用）。
  final PluginPageMeta meta;

  /// 摘要（最重要的在前）；還沒讀到時是 null。
  final List<String>? Function(SettingsController controller) summary;

  /// 頁面本身（畫在插件頁底下）。
  final WidgetBuilder builder;

  /// 要執行內核有這項能力才有這一頁（`/info` 的 `capabilities`）；不靠執行內核的是 null。
  final String? capability;

  bool _offered(BackendInfo? info) => switch (capability) {
    null => true,
    final needed => info?.can(needed) ?? false,
  };
}

/// 有設定頁的 Dart 版插件。
final pluginSettingsPages = <PluginSettingsPage>[
  PluginSettingsPage(
    plugin: 'lang-convert',
    meta: langConvertPageMeta,
    summary: (controller) => langConvertScopeOf(controller).summary,
    builder: (_) => const LangConvertSettings(),
  ),
  PluginSettingsPage(
    plugin: 'ui-cards',
    meta: uiCardsPageMeta,
    summary: (controller) => uiCardsScopeOf(controller).summary,
    builder: (_) => const UiCardsSettings(),
    capability: uiCardsCapability,
  ),
];

/// 本機的執行內核支不支援這個插件的設定頁（頁面不靠執行內核的一律支援）。
bool pluginPageOffered(SettingsController controller, String plugin) => pluginSettingsPages.every(
  (page) => page.plugin != plugin || page._offered(controller.localInfo ?? controller.local.info),
);

/// 本機的插件清單（設定開著時讀一次，之後跟著事件連線更新）。
PluginStore _storeOf(SettingsController controller) {
  final store = pluginStoreOf(controller.localApi);
  if (controller.extras['plugins'] == null) {
    // 清單變了（讀到了、裝了、停了）時第一層的摘要跟著變。
    final watch = _StoreWatch(store, controller);
    controller.extras['plugins'] = watch;
    if (store.list == null) store.refresh();
  }
  return store;
}

class _StoreWatch extends ChangeNotifier {
  _StoreWatch(this.store, this.controller) {
    store.addListener(_changed);
  }

  final PluginStore store;
  final SettingsController controller;

  void _changed() => controller.note(() {});

  @override
  void dispose() {
    store.removeListener(_changed);
    super.dispose();
  }
}

/// 插件在作用時它的設定頁（停用時插件不執行，也就沒有）。
List<PluginSettingsPage> activePluginPages(SettingsController controller) {
  final store = _storeOf(controller);
  return [
    for (final page in pluginSettingsPages)
      if ((store.active(page.plugin) ?? false) && pluginPageOffered(controller, page.plugin)) page,
  ];
}

/// 設定搜尋要併進「插件」的設定頁。
List<PluginPageMeta> pluginPageMetas(SettingsController controller) => [
  for (final page in activePluginPages(controller)) page.meta,
];

/// 依搜尋命中的設定項 id 反查所屬的啟用插件 ID（命中插件市場本身或找不到時回 null）。
String? pluginForSettingItem(SettingsController controller, String itemId) {
  for (final page in activePluginPages(controller)) {
    if (page.meta.items.any((item) => item.id == itemId)) return page.plugin;
  }
  return null;
}

/// 設定外面（「搜索会话与操作」的設定分類）要併進「插件」的設定頁：照本機的插件清單（還沒讀到時沒有）與執行內核的能力。
List<PluginPageMeta> activePageMetas(PluginStore? store, BackendInfo? info) => [
  for (final page in pluginSettingsPages)
    if ((store?.active(page.plugin) ?? false) && page._offered(info)) page.meta,
];

/// 設定第一層「插件」的摘要要的：裝了幾個（還沒讀到時當成 1 個，跟網頁端一樣）、在作用的設定頁的摘要、裝了有設定頁
/// 卻停用的插件名稱。
({int installed, List<PluginPageSummary> pages, List<String> paused}) pluginSummary(SettingsController controller) {
  final list = _storeOf(controller).list;
  return (
    installed: list?.plugins.where((entry) => entry.installed).length ?? 1,
    pages: [
      for (final page in activePluginPages(controller))
        if (page.summary(controller) case final parts?) (title: page.meta.title, parts: parts),
    ],
    paused: [
      for (final entry in list?.plugins ?? const [])
        if (entry.installed &&
            !entry.enabled &&
            entry.manifest.hasSettingsPage &&
            pluginPageOffered(controller, entry.manifest.id))
          entry.manifest.name,
    ],
  );
}
