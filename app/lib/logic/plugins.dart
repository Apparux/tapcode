// 插件的清單與狀態：對應 web/src/plugins/api.ts（PluginManifest、PluginEntry、PluginList）、state.ts（pluginStatus、
// STATUS_LABEL）與 PluginMarket.tsx 的 PERMISSIONS。清單以伺服器為準（`GET /plugins`：plugins/default、plugins/custom
// 與資料目錄的 plugin-data/，規範見 docs/extensions/plugins.md），手機與電腦共用。

/// plugin.json：插件的清單。
class PluginManifest {
  const PluginManifest({
    required this.id,
    required this.name,
    this.version = '',
    this.apiVersion = 0,
    this.preinstalled = false,
    this.defaultEnabled = true,
    this.author = '',
    this.license,
    this.icon = '',
    this.tags = const [],
    this.summary = '',
    this.description = '',
    this.entry = '',
    this.permissions = const [],
    this.contributes,
  });

  factory PluginManifest.fromJson(Map<String, dynamic> json) => PluginManifest(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    version: json['version'] as String? ?? '',
    apiVersion: (json['apiVersion'] as num?)?.toInt() ?? 0,
    preinstalled: json['preinstalled'] == true,
    defaultEnabled: json['defaultEnabled'] != false,
    author: json['author'] as String? ?? '',
    license: json['license'] as String?,
    icon: json['icon'] as String? ?? '',
    tags: [
      for (final tag in json['tags'] as List? ?? const [])
        if (tag is String) tag,
    ],
    summary: json['summary'] as String? ?? '',
    description: json['description'] as String? ?? '',
    entry: json['entry'] as String? ?? '',
    permissions: [
      for (final permission in json['permissions'] as List? ?? const [])
        if (permission is String) permission,
    ],
    contributes: (json['contributes'] as Map?)?.cast<String, dynamic>(),
  );

  final String id;
  final String name;
  final String version;
  final int apiVersion;

  /// 預設插件：第一次啟動時就裝好。
  final bool preinstalled;

  /// 預裝插件在全新安裝時是否預設啟用（未寫時為 true）。
  final bool defaultEnabled;
  final String author;
  final String? license;

  /// Lucide 圖示的名稱（kebab-case）。
  final String icon;
  final List<String> tags;
  final String summary;
  final String description;

  /// 程式的入口（插件資料夾裡的相對路徑）。
  final String entry;

  /// 宣告的權限（自己做的插件要你同意）。
  final List<String> permissions;

  /// 用到的擴充點（規範的 contributes）。
  final Map<String, dynamic>? contributes;

  /// 插件有自己的設定頁（`contributes.settingsPage`）。
  bool get hasSettingsPage => contributes?['settingsPage'] != null;
}

/// 清單裡的一個插件與它的狀態。
class PluginEntry {
  const PluginEntry({
    required this.manifest,
    this.installed = false,
    this.enabled = false,
    this.group = 'default',
    this.supported = true,
    this.problem,
    this.hash = '',
  });

  factory PluginEntry.fromJson(Map<String, dynamic> json) => PluginEntry(
    manifest: PluginManifest.fromJson((json['manifest'] as Map? ?? const {}).cast<String, dynamic>()),
    installed: json['installed'] == true,
    enabled: json['enabled'] == true,
    group: json['group'] == 'custom' ? 'custom' : 'default',
    supported: json['supported'] != false,
    problem: json['problem'] as String?,
    hash: json['hash'] as String? ?? '',
  );

  final PluginManifest manifest;
  final bool installed;
  final bool enabled;

  /// default：預設插件，在頁面裡執行；custom：自己做的，在沙箱裡執行。
  final String group;

  /// 這一版能執行。
  final bool supported;

  /// 不能執行的原因，或資料夾裡的清單有問題。
  final String? problem;

  /// 程式檔的指紋：變了就重新載入。
  final String hash;

  /// 在作用（裝了、啟用著、這一版能執行）。
  bool get active => installed && enabled && supported;
}

/// `GET /plugins` 的回應（裝、卸、啟用、停用之後也回整份）。
class PluginList {
  const PluginList({required this.folder, required this.path, this.apiVersion = 0, this.plugins = const []});

  factory PluginList.fromJson(Map<String, dynamic> json) {
    final folder = json['folder'] as String? ?? 'plugins';
    return PluginList(
      folder: folder,
      path: json['path'] as String? ?? folder,
      apiVersion: (json['apiVersion'] as num?)?.toInt() ?? 0,
      plugins: [
        for (final item in json['plugins'] as List? ?? const [])
          if (item is Map && item['manifest'] is Map) PluginEntry.fromJson(item.cast<String, dynamic>()),
      ],
    );
  }

  /// 插件的資料夾：照設定寫的（預設相對路徑 plugins，對著後端服務的工作目錄）。
  final String folder;

  /// 插件的資料夾的絕對路徑。
  final String path;
  final int apiVersion;
  final List<PluginEntry> plugins;

  PluginEntry? byId(String id) => plugins.where((entry) => entry.manifest.id == id).firstOrNull;
}

/// 插件的狀態，給清單與按鈕用的短名稱（網頁端的 pluginStatus）。
enum PluginStatus { available, enabled, disabled, unsupported }

PluginStatus pluginStatus(PluginEntry entry) {
  if (!entry.installed) return PluginStatus.available;
  if (!entry.supported) return PluginStatus.unsupported;
  return entry.enabled ? PluginStatus.enabled : PluginStatus.disabled;
}

const pluginStatusLabel = {
  PluginStatus.available: '未安装',
  PluginStatus.enabled: '已启用',
  PluginStatus.disabled: '已停用',
  PluginStatus.unsupported: '无法运行',
};

/// 權限的白話說明（安裝自己做的插件前讓你看過、同意）。
const pluginPermissions = {
  'markdown.render': '画回复里的代码块',
  'markdown.highlight': '给代码上色',
  'composer.read': '读取你按它的按钮时的草稿',
  'composer.watch': '在你输入时读取草稿（同步预览）',
  'composer.write': '改写草稿（送出前你看得到）',
  'message.read': '读取你点选的那则回复',
  'storage': '在这台设备上储存它自己的资料',
  'notify': '显示提示',
  'panel': '打开它自己的面板',
};

/// 安裝自己做的插件前的確認文字（網頁端 consented 的 window.confirm）。
String installConsent(PluginManifest manifest) {
  final lines = manifest.permissions.isEmpty
      ? '· 不需要任何权限'
      : manifest.permissions.map((permission) => '· ${pluginPermissions[permission] ?? permission}').join('\n');
  return '安装「${manifest.name}」？\n\n它是自己做的插件，在沙箱里执行：不能连网、碰不到登录信息。它要用到：\n$lines';
}

/// 插件頁說明列的幾項：作者、標籤，以及設定頁摘要的第一項（裝了才有）。
List<String> pluginMeta(PluginEntry entry, {List<String> summary = const []}) => [
  for (final part in [entry.manifest.author, ...entry.manifest.tags, if (entry.installed) ...summary.take(1)])
    if (part.isNotEmpty) part,
];

/// 插件清單那一列第二行（網頁端 PluginRow）：出錯時是錯誤，沒裝而且有問題時是問題，其餘是「狀態 · 簡介」。
String pluginRowText(PluginEntry entry, {String? error}) =>
    error ??
    (entry.problem != null && !entry.installed
        ? entry.problem!
        : '${pluginStatusLabel[pluginStatus(entry)]} · ${entry.manifest.summary}');
