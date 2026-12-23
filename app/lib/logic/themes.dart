// 主題：官方默認的「默认」（浅色、深色兩套，一直都在、不能卸載），加上主題包（官方的 themes/ 與自己裝的，見
// docs/extensions/themes.md）。主題只有資料：設計變數的值與受限的樣式，裝在伺服器上、手機和電腦共用；每台裝置各自選用
// 哪一個。對應 web/src/themes.ts（逐行搬的）與 web/src/extensions/themeState.ts 的清單（`GET /themes`），測試在
// test/logic/themes_test.dart（網頁端 themes.test.ts 的案例一起搬過來）。
//
// 選用的主題照 lib/logic/theme_check.dart 驗證、lib/theme/theme_look.dart 解成顏色（設計變數），由 lib/state/themes.dart 跟著
// 本機的清單套用；主題自帶的字體與 --sans、--mono 照 lib/theme/theme_fonts.dart 換字，theme.css 的掛勾樣式照
// lib/theme/theme_css.dart 過濾、lib/ui/theme_part.dart 畫在元件上。

import 'package:flutter/foundation.dart' show kIsWeb;

import 'theme_check.dart';

/// 主題的清單（plugin.json 那樣的 theme.json，網頁端的 ThemeManifest）。
class ThemeManifest {
  const ThemeManifest({
    required this.id,
    required this.name,
    this.version = '',
    this.apiVersion = 1,
    this.author,
    this.summary,
    this.description,
    this.source,
    this.tags = const [],
    this.variants = const {},
    this.defaultVariant,
    this.preview = const {},
    this.css,
    this.fonts = 0,
    this.raw = const {},
  });

  factory ThemeManifest.fromJson(Map<String, dynamic> json) {
    final variants = <String, Map<String, String>>{};
    if (json['variants'] case final Map<dynamic, dynamic> given) {
      for (final MapEntry(:key, :value) in given.entries) {
        if (value is! Map) continue;
        final tokens = value['tokens'];
        variants['$key'] = {
          if (tokens is Map)
            for (final MapEntry(key: name, value: token) in tokens.entries)
              if (token is String) '$name': token,
        };
      }
    }
    final preview = json['preview'];
    final tags = json['tags'];
    return ThemeManifest(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? '',
      version: json['version'] as String? ?? '',
      apiVersion: (json['apiVersion'] as num?)?.toInt() ?? 1,
      author: json['author'] as String?,
      summary: json['summary'] as String?,
      description: json['description'] as String?,
      source: json['source'] as String?,
      tags: [
        if (tags is List)
          for (final tag in tags)
            if (tag is String) tag,
      ],
      variants: variants,
      defaultVariant: json['defaultVariant'] as String?,
      preview: {
        if (preview is Map)
          for (final MapEntry(:key, :value) in preview.entries)
            if (value is String) '$key': value,
      },
      css: json['css'] is String ? json['css'] as String : null,
      fonts: json['fonts'] is List ? (json['fonts'] as List).length : 0,
      raw: json,
    );
  }

  final String id;
  final String name;
  final String version;
  final int apiVersion;
  final String? author;
  final String? summary;
  final String? description;

  /// 參考的出處（主題頁的「参考 …」）。
  final String? source;
  final List<String> tags;

  /// 浅色、深色兩套的設計變數（只收字串的值）。沒寫的那一套不在裡面。
  final Map<String, Map<String, String>> variants;

  /// 深淺兩套都有時，這台裝置還沒選過用哪一套（沒寫用浅色）。
  final String? defaultVariant;

  /// 商店與外觀裡那張小預覽的顏色（只描述預設的那一套）。
  final Map<String, String> preview;

  /// 第二層的樣式檔（theme.css）的名稱；沒有是 null。
  final String? css;

  /// 主題自帶幾個字體。
  final int fonts;

  /// theme.json 的原文（套用前照網頁端的規則驗證，見 logic/theme_check.dart）。
  final Map<String, dynamic> raw;
}

/// 清單裡的一個主題（網頁端的 ThemeEntry）。
class ThemeEntry {
  const ThemeEntry({
    required this.id,
    this.group = 'default',
    this.manifest,
    this.installed = false,
    this.enabled = false,
    this.problems = const [],
    this.hash = '',
  });

  factory ThemeEntry.fromJson(Map<String, dynamic> json) => ThemeEntry(
    id: json['id'] as String? ?? '',
    group: json['group'] as String? ?? 'default',
    manifest: json['manifest'] is Map
        ? ThemeManifest.fromJson((json['manifest'] as Map).cast<String, dynamic>())
        : null,
    installed: json['installed'] == true,
    enabled: json['enabled'] == true,
    problems: [
      for (final problem in json['problems'] as List? ?? const [])
        if (problem is String) problem,
    ],
    hash: json['hash'] as String? ?? '',
  );

  final String id;

  /// 在主題資料夾的哪裡：default/（預設主題）或 custom/（自己做的）。
  final String group;
  final ThemeManifest? manifest;
  final bool installed;
  final bool enabled;

  /// 伺服器看得出的問題；有問題的主題不能選用。
  final List<String> problems;
  final String hash;

  ThemeEntry copyWith({bool? installed, bool? enabled, List<String>? problems, ThemeManifest? manifest}) => ThemeEntry(
    id: id,
    group: group,
    manifest: manifest ?? this.manifest,
    installed: installed ?? this.installed,
    enabled: enabled ?? this.enabled,
    problems: problems ?? this.problems,
    hash: hash,
  );
}

/// 主題清單（`GET /themes`，安裝、卸載、啟用之後也傳回整份）。
class ThemeList {
  const ThemeList({this.folder = 'themes', this.path = '', this.themes = const []});

  factory ThemeList.fromJson(Map<String, dynamic> json) => ThemeList(
    folder: json['folder'] as String? ?? 'themes',
    path: json['path'] as String? ?? '',
    themes: [
      for (final item in json['themes'] as List? ?? const [])
        if (item is Map) ThemeEntry.fromJson(item.cast<String, dynamic>()),
    ],
  );

  /// 主題的資料夾：照設定寫的（預設 themes）與它的絕對路徑。
  final String folder;
  final String path;
  final List<ThemeEntry> themes;
}

/// 官方默認主題「Claude」：內建暖白／近黑兩套，深淺預設跟隨系統，終端變色預設關閉（一直都在、不能卸載）。
const defaultTheme = 'claude';

/// 原有官方主題「经典」（紫羅蘭強調色）：保留為內建備選主題（一直都在、不能卸載）。
const officialTheme = 'default';

/// 舊版存的官方三種主題（浅色、深色、跟隨系統）：相容讀法。
const _legacyOfficial = ['light', 'dark', 'system'];

/// 是否為經典備選官方主題（`'default'`）。
bool isOfficial(String mode) => mode == officialTheme;

/// 是否為舊版尚未區分主題名稱的三個模式字串。
bool isLegacyThemeMode(String mode) => _legacyOfficial.contains(mode);

/// 是否為內建常駐的官方主題（Claude 預設 或 经典 備選）。
bool isBuiltinTheme(String mode) => mode == defaultTheme || isOfficial(mode) || isLegacyThemeMode(mode);

/// 主題的 id 能不能存（網頁端 storage.ts 讀偏好時照這個檢查）。
final themeIdPattern = RegExp(r'^[a-z0-9][a-z0-9-]{0,38}[a-z0-9]$');

/// 主題商店與外觀裡那張小預覽的顏色（CSS 的寫法：顏色、半透明或漸層）。
class ThemePreviewColors {
  const ThemePreviewColors({
    required this.bg,
    required this.surface,
    required this.fg,
    required this.muted,
    required this.accent,
    this.link,
    required this.bubble,
    required this.border,
    this.radiusXs,
    this.radiusPill,
  });

  final String bg;
  final String surface;
  final String fg;
  final String muted;
  final String accent;
  final String? link;
  final String bubble;
  final String border;

  /// 主題的圓角（--radius-xs、--radius-pill）：小預覽裡的氣泡與按鈕照它畫。
  final String? radiusXs;
  final String? radiusPill;

  ThemePreviewColors _with(Map<String, String> values) => ThemePreviewColors(
    bg: values['bg'] ?? bg,
    surface: values['surface'] ?? surface,
    fg: values['fg'] ?? fg,
    muted: values['muted'] ?? muted,
    accent: values['accent'] ?? accent,
    link: values['link'] ?? link,
    bubble: values['bubble'] ?? bubble,
    border: values['border'] ?? border,
    radiusXs: values['radiusXs'] ?? radiusXs,
    radiusPill: values['radiusPill'] ?? radiusPill,
  );

  static const keys = ['bg', 'surface', 'fg', 'muted', 'accent', 'link', 'bubble', 'border'];
}

/// 內建預設主題 Claude 在商店與選單裡的預覽色盤。
const claudePreview = {
  'light': ThemePreviewColors(
    bg: '#faf9f5',
    surface: '#f5f4ee',
    fg: '#141413',
    muted: '#6b6a65',
    accent: '#b25435',
    link: '#406f9e',
    bubble: '#f0eee6',
    border: '#e8e6dc',
  ),
  'dark': ThemePreviewColors(
    bg: '#141413',
    surface: '#1d1d1b',
    fg: '#faf9f5',
    muted: '#a6a49b',
    accent: '#d97757',
    link: '#6a9bcc',
    bubble: '#30302e',
    border: '#30302e',
  ),
};

/// 經典備選主題在商店與選單裡的樣子。
const officialPreview = {
  'light': ThemePreviewColors(
    bg: '#ffffff',
    surface: '#f8f8fa',
    fg: '#09090b',
    muted: '#71717a',
    accent: '#6d5bd0',
    link: '#6d5bd0',
    bubble: '#e9e5fb',
    border: '#e4e4e7',
  ),
  'dark': ThemePreviewColors(
    bg: '#18181d',
    surface: '#131317',
    fg: '#fafafa',
    muted: '#a1a1aa',
    accent: '#7c6be0',
    link: '#a99bf2',
    bubble: '#3b3366',
    border: '#2e2e35',
  ),
};

/// 深淺的名稱（主題頁的切換、設定第一層的值）。
const variantNames = {'light': '浅色', 'dark': '深色', 'system': '跟随系统'};

/// 預設主題 Claude 用哪一套（沒選過預設跟隨系統）。
String claudeVariant([Map<String, String>? chosen]) => chosen?[defaultTheme] ?? 'system';

/// 經典備選主題用哪一套（沒選過預設跟隨系統）。
String officialVariant([Map<String, String>? chosen]) => chosen?[officialTheme] ?? 'system';

/// 主題商店裡的主題（官方的與自己裝的，裝了沒都列出）。
List<ThemeEntry> storeThemes(ThemeList? list) => list?.themes ?? const [];

/// 主題商店中「可以安装的主题」：濾掉已提升為內建預設的 Claude，避免清單重複。
List<ThemeEntry> installableStoreThemes(ThemeList? list) =>
    storeThemes(list).where((entry) => entry.id != defaultTheme && entry.manifest != null).toList();

/// 可以選用的主題：裝了、啟用了，伺服器也沒看出問題。
bool usableTheme(ThemeEntry? entry) =>
    entry != null && entry.manifest != null && entry.installed && entry.enabled && entry.problems.isEmpty;

List<ThemeEntry> installedThemes(ThemeList? list) =>
    storeThemes(list).where((entry) => entry.id != defaultTheme && usableTheme(entry)).toList();

/// 主題包有哪幾套深淺（清單的 variants，浅色在前）。
List<String> schemesOf(ThemeEntry? entry) => [
  for (final scheme in const ['light', 'dark'])
    if (entry?.manifest?.variants.containsKey(scheme) ?? false) scheme,
];

/// 深淺兩套都有、這台裝置還沒選過時用哪一套：Claude 預設跟隨系統；其餘主題照清單的 defaultVariant（沒寫用浅色）。
String defaultVariant(ThemeEntry? entry) {
  final schemes = schemesOf(entry);
  if (entry?.id == defaultTheme && schemes.length > 1) return 'system';
  final given = entry?.manifest?.defaultVariant;
  if (given == 'system' && schemes.length > 1) return 'system';
  return given != null && schemes.contains(given) ? given : (schemes.firstOrNull ?? 'light');
}

/// 這個主題要用哪一套：只有一套就是那一套；兩套都有照這台裝置在主題頁選的（浅色、深色或跟隨系統），沒選過用主題預設的
/// 那一套。
String variantOf(ThemeEntry? entry, [Map<String, String>? chosen]) {
  final schemes = schemesOf(entry);
  if (schemes.length < 2) return schemes.firstOrNull ?? 'light';
  return chosen?[entry!.id] ?? defaultVariant(entry);
}

/// 主題帶了終端的配色：有一套深淺寫了終端的字色、游標、選取或 16 色（--term-* 裡底色與邊框以外的）。只寫了底色、邊框的
/// 照舊是終端外框，不算。
bool hasTerminalColors(ThemeEntry? entry) => (entry?.manifest?.variants.values ?? const <Map<String, String>>[]).any(
  (tokens) =>
      tokens.keys.any((token) => token.startsWith('--term-') && token != '--term-bg' && token != '--term-border'),
);

/// 這個主題的「终端配色」開關預設值：Claude 預設關閉（false），其餘帶終端配色的主題預設開啟（true）。
bool defaultTerminalColorsOn(String id) => id != defaultTheme;

/// 這台裝置要不要讓終端也換成這個主題的配色（主題頁的「终端配色」）。
bool terminalColorsOn(String id, [Map<String, bool>? chosen]) => chosen?[id] ?? defaultTerminalColorsOn(id);

/// 主題的名稱（設定第一層顯示目前的值；深淺兩套都有的主題加上用的那一套）。
String themeName(String mode, ThemeList? list, [Map<String, String>? variants]) {
  final fallback = 'Claude · ${variantNames[claudeVariant(variants)]}';
  if (mode == defaultTheme || isLegacyThemeMode(mode)) return fallback;
  if (isOfficial(mode)) return '经典 · ${variantNames[officialVariant(variants)]}';
  final entry = list?.themes.where((item) => item.id == mode).firstOrNull;
  if (!usableTheme(entry)) return fallback;
  final name = entry!.manifest!.name;
  return schemesOf(entry).length > 1 ? '$name · ${variantNames[variantOf(entry, variants)]}' : name;
}

final _hex = RegExp(r'^#[0-9a-fA-F]{6}$');
final _length = RegExp(r'^(0|\d{1,3}(\.\d+)?px)$');
final _safe = RegExp(r'^[#\w\s.,%()/-]+$');
final _unsafe = RegExp(r'url|var|image|attr|env|expression', caseSensitive: false);
final _gradient = RegExp(r'^(repeating-)?(linear|radial|conic)-gradient\(.+\)$', caseSensitive: false);
final _color = RegExp(r'^(#[0-9a-f]{3,8}|(rgba?|hsla?|oklch)\([^()]*\)|transparent)$', caseSensitive: false);

/// 主題變數裡畫得進小預覽的底：顏色或漸層，只用具體的顏色（不引用變數、不載入圖檔）。伺服器只檢查了檔案，這裡的值還沒驗證
/// 過，所以只收這種寫法；不收的傳回 null。
String? paintOf(Object? value) {
  if (value is! String || value.length > 400) return null;
  final text = value.trim();
  if (!_safe.hasMatch(text) || _unsafe.hasMatch(text)) return null;
  final layers = splitTop(text);
  if (layers == null || layers.length > 4) return null;
  for (final (index, layer) in layers.indexed) {
    if (_gradient.hasMatch(layer)) continue;
    if (index == layers.length - 1 && _color.hasMatch(layer)) continue;
    return null;
  }
  return text;
}

/// 照最外層的逗號切開（括號裡的不切），每一段去掉前後空白；括號不成對時是 null。
List<String>? splitTop(String text) {
  final parts = <String>[];
  var depth = 0;
  var start = 0;
  for (var index = 0; index < text.length; index++) {
    final char = text[index];
    if (char == '(') {
      depth++;
    } else if (char == ')') {
      depth--;
    } else if (char == ',' && depth == 0) {
      parts.add(text.substring(start, index).trim());
      start = index + 1;
    }
    if (depth < 0) return null;
  }
  if (depth != 0) return null;
  parts.add(text.substring(start).trim());
  return parts;
}

/// 主題某一套深淺的小預覽。預設的那一套：清單的 preview 寫的顏色為準（#rrggbb），頁面的底、側欄與你的訊息改用設計變數裡
/// 的漸層或半透明（--app-bg、--sidebar-bg、--bubble）。另一套沒有 preview，顏色都從那一套的設計變數取（只收具體的顏色與
/// 漸層）。沒寫的照官方同一種深淺；圓角照主題的。
ThemePreviewColors previewOf(ThemeEntry entry, [String? scheme]) {
  final manifest = entry.manifest;
  final schemes = schemesOf(entry);
  final rawDefault = defaultVariant(entry);
  final primary = rawDefault == 'system' ? (schemes.firstOrNull ?? 'light') : rawDefault;
  final use = scheme != null && schemes.contains(scheme) ? scheme : primary;
  final tokens = manifest?.variants[use] ?? const <String, String>{};
  String? token(List<String> names) {
    for (final name in names) {
      final value = paintOf(tokens[name]);
      if (value != null) return value;
    }
    return null;
  }

  final values = <String, String>{};
  if (use == primary) {
    final given = manifest?.preview ?? const <String, String>{};
    for (final key in ThemePreviewColors.keys) {
      final value = given[key];
      if (value != null && _hex.hasMatch(value)) values[key] = value;
    }
    final accent = given['accent'];
    if (given['link'] == null && accent != null && _hex.hasMatch(accent)) values['link'] = accent;
    final page = token(['--app-bg']);
    if (page != null && !_hex.hasMatch(page)) values['bg'] = page;
    final side = token(['--sidebar-bg']);
    if (side != null && !_hex.hasMatch(side)) values['surface'] = side;
    final bubble = token(['--bubble']);
    if (bubble != null && !_hex.hasMatch(bubble)) values['bubble'] = bubble;
  } else {
    final derived = {
      'bg': token(['--app-bg', '--bg']),
      'surface': token(['--sidebar-bg', '--surface']),
      'fg': token(['--fg']),
      'muted': token(['--muted-fg']),
      'accent': token(['--primary', '--brand-fill', '--brand']),
      'link': token(['--link', '--brand']),
      'bubble': token(['--bubble']),
      'border': token(['--border']),
    };
    for (final MapEntry(:key, :value) in derived.entries) {
      if (value != null) values[key] = value;
    }
  }
  for (final (name, key) in const [('--radius-xs', 'radiusXs'), ('--radius-pill', 'radiusPill')]) {
    final value = tokens[name]?.trim();
    if (value != null && _length.hasMatch(value)) values[key] = value;
  }
  return officialPreview[use]!._with(values);
}

/// 主題頁、商店與外觀裡的小預覽：照用的那一套畫；跟隨系統是一半浅色、一半深色。
({ThemePreviewColors colors, ThemePreviewColors? split}) previewProps(ThemeEntry entry, String variant) {
  if (variant == 'system' && schemesOf(entry).length > 1) {
    return (colors: previewOf(entry, 'light'), split: previewOf(entry, 'dark'));
  }
  return (colors: previewOf(entry, variant == 'system' ? null : variant), split: null);
}

/// 清單一列的說明：有問題寫第一個問題，不然是「自定义 · 已安装／已停用／未安装 · 一句話說明」。
String themeDetail(ThemeEntry entry) {
  if (entry.problems.isNotEmpty) return entry.problems.first;
  return [
    if (entry.group == 'custom') '自定义',
    usableTheme(entry)
        ? '已安装'
        : entry.installed
        ? '已停用'
        : '未安装',
    if ((entry.manifest?.summary ?? '').isNotEmpty) entry.manifest!.summary!,
  ].join(' · ');
}

/// 主題頁上照實寫的說明：App 還沒套用的部分（[unappliedParts]）列出來；都套用了是 null（網頁端沒有這一句）。
/// [css] 是主題的樣式檔原文（讀到了才知道掛勾樣式裡有沒有 App 還沒接上的）。
String? unappliedNote(ThemeEntry entry, {String? css, bool web = kIsWeb}) {
  final manifest = entry.manifest;
  if (manifest == null) return null;
  final parts = [
    ...unappliedParts(checkTheme(entry.id, manifest.raw, css: css)),
    if (web &&
        (manifest.fonts > 0 ||
            manifest.variants.values.any((tokens) => tokens.containsKey('--sans') || tokens.containsKey('--mono')) ||
            (css?.contains('font-family') ?? false)))
      '主题字体',
  ];
  if (parts.isEmpty) return null;
  if (web) return '此应用尚未套用这个主题的以下部分：${parts.join('、')}。网页版使用固定字体';
  return '此应用尚未套用这个主题的以下部分：${parts.join('、')}。当前版本仅显示已支持的部分。';
}
