// 這台裝置自己的偏好（網頁端存在瀏覽器的 tap-code.prefs）：上次看的會話、收起的資料夾…。
// 存在 App 自己資料夾裡的一個 JSON 檔（不是秘密，不用鑰匙圈）；網頁版存在瀏覽器的 localStorage。
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../logic/compat.dart' show canonicalPublicReleaseRepo;
import '../logic/inspector.dart' show ReviewedStore;
import '../logic/session_order.dart' show NavSort;
import '../logic/tab_overview.dart' show TabPiles, parseTabPiles;
import '../logic/tabs.dart' show TabState;
import '../logic/themes.dart' show defaultTheme, isLegacyThemeMode, isOfficial, officialTheme, themeIdPattern;
import '../platform/platform.dart';
import 'away_store.dart';
import 'draft_store.dart';

class Prefs extends ChangeNotifier {
  Prefs._(this._file, this._values, this.away, this.drafts);

  /// 測試用：不寫檔。
  Prefs.memory([Map<String, Object?>? values, AwayStore? away, DraftStore? drafts])
    : _file = null,
      _values = {...?values},
      away = away ?? AwayStore.memory(),
      drafts = drafts ?? DraftStore.memory();

  static Future<Prefs> load() async {
    final file = await openLocal('prefs.json');
    Map<String, Object?> values = {};
    try {
      final text = file.read();
      if (text != null) values = (jsonDecode(text) as Map).cast<String, Object?>();
    } catch (_) {
      // 讀不懂就當成沒有。
    }
    return Prefs._(file, values, await AwayStore.load(), await DraftStore.load());
  }

  final LocalFile? _file;
  final Map<String, Object?> _values;

  /// 各會話在這台裝置上最後一次被看到的時刻（「离开 25 分钟：…」照它算）。另存一個檔，記的時候不通知。
  final AwayStore away;

  /// 各會話寫到一半的草稿（記住此設備時才存進檔案）。另存一個檔，記的時候不通知。
  final DraftStore drafts;

  String? _workspace;
  static const _navigationKeys = [
    'lastSession',
    'lastAgent',
    'lastProject',
    'tabs',
    'tabPiles',
    'sidebarCollapsed',
    'endedOpen',
    'sidebarServerScope',
    'sidebarSort',
  ];

  /// 只分開各伺服器的導覽狀態；外觀、字型等裝置偏好繼續共用。首台移轉既有導覽資料。
  void useWorkspace(String id, {bool migrate = false}) {
    if (_workspace == id) return;
    final all = (_values['workspaces'] as Map?)?.cast<String, Object?>() ?? <String, Object?>{};
    if (!all.containsKey(id)) {
      _values['workspaces'] = {
        ...all,
        id: {
          if (migrate)
            for (final key in _navigationKeys)
              if (_values.containsKey(key)) key: _values[key],
        },
      };
      _file?.write(jsonEncode(_values));
    }
    _workspace = id;
  }

  Object? _navigation(String key) =>
      _workspace == null ? _values[key] : ((_values['workspaces'] as Map?)?[_workspace] as Map?)?[key];

  void _setNavigation(String key, Object? value) {
    if (_workspace == null) return _set(key, value);
    if (_navigation(key) == value) return;
    final all = (_values['workspaces'] as Map?)?.cast<String, Object?>() ?? <String, Object?>{};
    final current = (all[_workspace] as Map?)?.cast<String, Object?>() ?? <String, Object?>{};
    _set('workspaces', {
      ...all,
      _workspace!: {...current, key: value},
    });
  }

  /// 上次看的會話（下次打開回到這裡）。
  String? get lastSession => _navigation('lastSession') as String?;
  set lastSession(String? id) => _setNavigation('lastSession', id);

  /// 新會話上次選的 CLI 與項目目錄（下次預設選它們，網頁端的 lastAgent、lastProject）。
  String? get lastAgent => _navigation('lastAgent') as String?;
  set lastAgent(String? id) => _setNavigation('lastAgent', id);
  String? get lastProject => _navigation('lastProject') as String?;
  set lastProject(String? id) => _setNavigation('lastProject', id);

  /// 電腦上標籤列開著哪些會話、排在哪裡（網頁端存在 localStorage 的 tap-code.tabs，格式一樣；讀法見 logic/tabs.dart 的
  /// TabState.fromJson）。沒變時不寫。
  TabState get tabs => TabState.fromJson(_navigation('tabs'));
  set tabs(TabState state) {
    if (_navigation('tabs') != null && tabs == state) return;
    _setNavigation('tabs', state.toJson());
  }

  /// 標籤頁總覽的卡片分組（會話 ID → 分組 ID），跟隨各伺服器工作區的標籤清單保存。
  TabPiles get tabPiles => parseTabPiles(_navigation('tabPiles'));
  set tabPiles(TabPiles piles) {
    final clean = parseTabPiles(piles);
    if (mapEquals(tabPiles, clean)) return;
    _setNavigation('tabPiles', clean.isEmpty ? null : clean);
  }

  /// 上次把標籤全部關掉了（存著的清單是空的）：電腦上啟動時留在新會話的首頁，不自動打開會話（網頁端 tabs.ts 的
  /// tabsParked）。
  bool get tabsParked => switch (_navigation('tabs')) {
    final Map saved => saved['ids'] is List && (saved['ids'] as List).isEmpty,
    _ => false,
  };

  /// 電腦上會話欄開著沒有（網頁端的 prefs.sidebar，預設開著）；寬度（拖動邊緣調整，220–440，預設 272）。
  bool get sidebar => _values['sidebar'] as bool? ?? true;
  set sidebar(bool open) => _set('sidebar', open);
  double get sidebarWidth => ((_values['sidebarWidth'] as num?)?.toDouble() ?? 272).clamp(220, 440);
  set sidebarWidth(double width) => _set('sidebarWidth', width.clamp(220, 440).roundToDouble());

  /// 會話欄收起的資料夾、伺服器與團隊鍵集合（依直連伺服器各自記憶）。
  Set<String> get sidebarCollapsed => switch (_navigation('sidebarCollapsed')) {
    final List stored => {...stored.whereType<String>()},
    _ => {},
  };
  set sidebarCollapsed(Set<String> ids) {
    final next = ids.toList()..sort();
    final prev = sidebarCollapsed.toList()..sort();
    if (listEquals(prev, next)) return;
    _setNavigation('sidebarCollapsed', next.isEmpty ? null : next);
  }

  /// 會話欄展開了「已结束 N 个」的資料夾鍵集合（依直連伺服器各自記憶）。
  Set<String> get endedOpen => switch (_navigation('endedOpen')) {
    final List stored => {...stored.whereType<String>()},
    _ => {},
  };
  set endedOpen(Set<String> ids) {
    final next = ids.toList()..sort();
    final prev = endedOpen.toList()..sort();
    if (listEquals(prev, next)) return;
    _setNavigation('endedOpen', next.isEmpty ? null : next);
  }

  /// 會話欄目前的伺服器範圍篩選（依直連伺服器各自記憶）：`null` 為全部連接、`__root__` 為目前根伺服器、其餘為中轉伺服器 ID。
  String? get sidebarServerScope => switch (_navigation('sidebarServerScope')) {
    final String scope when scope.isNotEmpty => scope,
    _ => null,
  };
  set sidebarServerScope(String? scope) =>
      _setNavigation('sidebarServerScope', scope == null || scope.isEmpty ? null : scope);

  /// 會話欄的項目排序模式（依直連伺服器各自記憶）：預設項目按最近活躍排列，項目內的會話一律按會話名、CLI、建立時間穩定排列。
  NavSort get sidebarSort => switch (_navigation('sidebarSort')) {
    'project' => NavSort.project,
    'timeline' => NavSort.timeline,
    _ => NavSort.active,
  };
  set sidebarSort(NavSort sort) => _setNavigation('sidebarSort', sort == NavSort.active ? null : sort.name);

  /// 會話欄最下面的「接着之前的对话」展開了沒有（網頁端的 prefs.recentOpen：預設收著，每台裝置各自記住）。
  bool get recentOpen => _values['recentOpen'] as bool? ?? false;
  set recentOpen(bool open) => _set('recentOpen', open);

  /// 手機上示範過「往右滑出動作」了（第一次打開會話欄時最上面那一列往右露一下；網頁端存在 localStorage 的
  /// tap-code.swipe-hint，只示範一次）。
  bool get swipeHinted => _values['swipeHinted'] == true;
  set swipeHinted(bool done) => _set('swipeHinted', done ? true : null);

  /// 會話欄底部「对话解析有未识别的记录」按了「忽略」的那幾組（`CLI:種類|種類`，網頁端存在 localStorage 的
  /// tap-code.parser-notice；寫法見 logic/parser_notice.dart）。
  List<String> get parserDismissed => switch (_values['parserDismissed']) {
    final List stored => [...stored.whereType<String>()],
    _ => const [],
  };
  set parserDismissed(List<String> keys) => _set('parserDismissed', keys.isEmpty ? null : keys);

  /// 面板上「只用于这个会话」的開關（網頁端 useCliMenu.ts 的 sessionOnlyChoice，存在 localStorage 的
  /// tap-code.menu.sessionOnly，沒存過是開著）；背景替使用者選時也照它。
  bool get menuSessionOnly => _values['menuSessionOnly'] as bool? ?? true;
  set menuSessionOnly(bool on) => _set('menuSessionOnly', on);

  /// 忽略了哪一次的重新連接提示：會話 → 那時的設定（網頁端存在 localStorage 的 tap-code.reconnect.dismissed，讀寫的
  /// 規則見 lib/logic/agent_launch.dart 的 reconnectDismissed、dismissReconnect）。
  Map<String, String> get reconnectDismissed => switch (_values['reconnectDismissed']) {
    // 讀不懂就當成沒有。
    final Map stored => {
      for (final MapEntry(:key, :value) in stored.entries)
        if (key is String && value is String) key: value,
    },
    _ => {},
  };
  set reconnectDismissed(Map<String, String> dismissed) => _set('reconnectDismissed', dismissed);

  /// 還在看進度的那一次換帳號：「伺服器|CLI」→ 操作 ID。重新打開多組配置頁時照它查回進度，收起說明塊時清掉。
  Map<String, String> get accountSwitches => switch (_values['accountSwitches']) {
    final Map stored => {
      for (final MapEntry(:key, :value) in stored.entries)
        if (key is String && value is String) key: value,
    },
    _ => {},
  };
  set accountSwitches(Map<String, String> operations) =>
      _set('accountSwitches', operations.isEmpty ? null : operations);

  /// 舊後端尚未提供 `/agents/{id}/accounts/risk-ack` 端點時的本機降級紀錄（「伺服器|CLI」→ true）。
  /// 新後端一律由伺服器 SQLite `settings` 表回傳 `riskAcknowledged`，不依賴此本機快取。
  Map<String, bool> get accountRiskAcked => switch (_values['accountRiskAcked']) {
    final Map stored => {
      for (final MapEntry(:key, :value) in stored.entries)
        if (key is String && value == true) key: true,
    },
    _ => {},
  };
  set accountRiskAcked(Map<String, bool> acked) => _set('accountRiskAcked', acked.isEmpty ? null : acked);

  /// 不再提示哪一次後端重啟停掉的會話：那次後端啟動的時間（網頁端存在 localStorage 的 tap-code.restart-dismissed；
  /// 會話欄頂上「后端重启过…」那一塊按了叉）。
  int get restartDismissed => (_values['restartDismissed'] as num?)?.toInt() ?? 0;
  set restartDismissed(int bootedAt) => _set('restartDismissed', bootedAt);

  /// 終端字號（「更多操作」裡加減，5–22；沒設過時觸控 12、滑鼠 13，網頁端的 prefs.fontSize）。
  int terminalFontSize({required bool touch}) =>
      ((_values['terminalFontSize'] as num?)?.round() ?? (touch ? 12 : 13)).clamp(5, 22);
  set terminalFontSizeValue(int size) => _set('terminalFontSize', size.clamp(5, 22));

  /// 「复制为图片」要畫哪些部分（`{"title":true,…}`，網頁端存在 localStorage 的 tap-code.share-image；讀法見
  /// logic/chat_image.dart 的 ImageParts.fromJson）。
  Object? get shareImage => _values['shareImage'];
  set shareImage(Object? parts) => _set('shareImage', parts);

  /// 新建 Git 標籤時是否勾選「同时推送到 <远程>」（記住使用者上次的選擇，預設為否）。
  bool get gitTagPush => _values['gitTagPush'] == true;
  set gitTagPush(bool push) => _set('gitTagPush', push);

  /// 舊版後端尚未支援 `capabilities.sessionContextWindow` 時，於本機保存的單會話上下文統計上限（會話 ID → tokens）。
  Map<String, int> get sessionContextWindows => switch (_values['sessionContextWindows']) {
    final Map stored => {
      for (final MapEntry(:key, :value) in stored.entries)
        if (key is String && value is num && value.toInt() > 0) key: value.toInt(),
    },
    _ => const {},
  };

  int? sessionContextWindow(String sessionId) => sessionContextWindows[sessionId];

  void setSessionContextWindow(String sessionId, int? window) {
    final next = Map<String, int>.from(sessionContextWindows);
    if (window == null || window <= 0) {
      next.remove(sessionId);
    } else {
      next[sessionId] = window;
    }
    _set('sessionContextWindows', next.isEmpty ? null : next);
  }

  /// 各 CLI 在本機設定的預設會話上下文上限（供 Antigravity 等不寫入設定檔的 CLI 新建會話時自動帶入）。
  Map<String, int> get agentDefaultContextWindows => switch (_values['agentDefaultContextWindows']) {
    final Map stored => {
      for (final MapEntry(:key, :value) in stored.entries)
        if (key is String && value is num && value.toInt() > 0) key: value.toInt(),
    },
    _ => const {},
  };

  int? agentDefaultContextWindow(String agent) => agentDefaultContextWindows[agent];

  void setAgentDefaultContextWindow(String agent, int? window) {
    final next = Map<String, int>.from(agentDefaultContextWindows);
    if (window == null || window <= 0) {
      next.remove(agent);
    } else {
      next[agent] = window;
    }
    _set('agentDefaultContextWindows', next.isEmpty ? null : next);
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 設定頁改的偏好（網頁端 storage.ts 的 Prefs 與 defaultPrefs；觸控與滑鼠的預設不同）。

  /// 經典備選主題用哪一套：浅色、深色或跟随系统（沒選過跟隨系統）。
  String get themeVariant => switch (_values['themeVariant']) {
    final String value when value == 'light' || value == 'dark' || value == 'system' => value,
    _ => 'system',
  };
  set themeVariant(String variant) => _set('themeVariant', variant == 'system' ? null : variant);

  /// 用哪個主題：預設為內建官方的「Claude」（[defaultTheme]）；可切換至備選「经典」（[officialTheme]）或主題商店裝的
  /// 主題包；選著的主題不能用時回退為預設 Claude。每台裝置各自記住。
  String get theme => switch (_values['theme']) {
    final String id when isOfficial(id) => officialTheme,
    final String id when themeIdPattern.hasMatch(id) && !isLegacyThemeMode(id) => id,
    _ => defaultTheme,
  };
  set theme(String id) => _set(
    'theme',
    id == defaultTheme || isLegacyThemeMode(id)
        ? null
        : isOfficial(id)
        ? officialTheme
        : id,
  );

  /// 每個主題用哪一套深淺（主題 id → 浅色、深色或跟随系统）。內建預設 Claude 與經典備選沒選過時皆跟隨系統。
  Map<String, String> get themeVariants {
    final stored = _values['themeVariants'] as Map?;
    final claudeStored = stored?[defaultTheme];
    return {
      defaultTheme: _variant(claudeStored) ? claudeStored as String : 'system',
      officialTheme: themeVariant,
      if (stored != null)
        for (final MapEntry(:key, :value) in stored.entries)
          if (key is String &&
              key != defaultTheme &&
              !isOfficial(key) &&
              !isLegacyThemeMode(key) &&
              themeIdPattern.hasMatch(key) &&
              _variant(value))
            key: value as String,
    };
  }

  set themeVariants(Map<String, String> variants) {
    final packs = {
      for (final MapEntry(:key, :value) in variants.entries)
        if (!isOfficial(key) &&
            !isLegacyThemeMode(key) &&
            _variant(value) &&
            !(key == defaultTheme && value == 'system'))
          key: value,
    };
    _setAll({
      'themeVariant': switch (variants[officialTheme]) {
        'light' => 'light',
        'dark' => 'dark',
        _ => null,
      },
      'themeVariants': packs.isEmpty ? null : packs,
    });
  }

  static bool _variant(Object? value) => value == 'light' || value == 'dark' || value == 'system';

  /// 帶了終端配色的主題，這台裝置的終端要不要也換成它的顏色（網頁端的 prefs.terminalColors：主題 id → 要不要；只記關掉的，
  /// 沒記的是要）。
  Map<String, bool> get terminalColors => {
    if (_values['terminalColors'] case final Map stored)
      for (final MapEntry(:key, :value) in stored.entries)
        if (key is String && themeIdPattern.hasMatch(key) && value is bool) key: value,
  };
  set terminalColors(Map<String, bool> chosen) => _setAll({'terminalColors': chosen.isEmpty ? null : chosen});

  /// 最近看的 harness（網頁端存在 localStorage 的 tap-code.harness）：正在看的會話、新会话頁選的 CLI 的 ID；都不是時（終端、
  /// 設定頁）整個畫面照它（lib/state/themes.dart 的 currentHarness）。
  String? get harness => _values['harness'] as String?;
  set harness(String? id) => _set('harness', id);

  /// 像素小圖（網頁端的 prefs.mascots：沒存過是要，只存關掉的 false）。
  bool get mascots => _values['mascots'] != false;
  set mascots(bool on) => _set('mascots', on ? null : false);

  /// 织线（見 ViewPrefsData.weave）：對話的織帶預設關、團隊流程的布面預設開。兩項原本是同一個開關（`weave`），明確開過或
  /// 關過的裝置照那時的選擇，之後各自改、各自記。
  bool get weave => _values['weaveChat'] as bool? ?? _values['weave'] == true;
  set weave(bool on) => _set('weaveChat', on);
  bool get weaveCloth => _values['weaveCloth'] as bool? ?? _values['weave'] != false;
  set weaveCloth(bool on) => _set('weaveCloth', on);

  /// 介面字號（5–17；沒設過時觸控 13、滑鼠 14，網頁端的 uiSize）：整個介面照它等比縮放。
  int uiSize({required bool touch}) => _size('uiSize', touch ? 13 : 14, 5, 17);
  set uiSizeValue(int size) => _set('uiSize', size.clamp(5, 17));

  /// 對話正文的字號（5–22；沒設過時觸控 14、滑鼠 15，網頁端的 chatSize）。
  int chatSize({required bool touch}) => _size('chatSize', touch ? 14 : 15, 5, 22);
  set chatSizeValue(int size) => _set('chatSize', size.clamp(5, 22));

  /// 介面、對話、等寬的字體（網頁端 fonts.ts 的 FontId；對話多一個跟隨介面的 'ui'）。
  String get uiFont => _values['uiFont'] as String? ?? 'system';
  set uiFont(String id) => _set('uiFont', id == 'system' ? null : id);
  String get chatFont => _values['chatFont'] as String? ?? 'ui';
  set chatFont(String id) => _set('chatFont', id == 'ui' ? null : id);
  String monoFont({required bool touch}) => _values['monoFont'] as String? ?? (touch ? 'inconsolata' : 'system-mono');
  set monoFontValue(String id) => _set('monoFont', id);

  /// 介面與對話文字的字重（标准、中等、较粗）：Windows 上的字比較細、看起來發虛時可加粗；等寬字不變。
  String get fontWeight => switch (_values['fontWeight']) {
    final String value when value == 'medium' || value == 'bold' => value,
    _ => 'regular',
  };
  set fontWeight(String weight) => _set('fontWeight', weight == 'regular' ? null : weight);

  /// 電腦上對話欄的寬度（預設跟隨頁面，以前存過舊值的讀取時換算為跟隨頁面；選過較寬的不變）與會話裡另外開的終端放在哪裡
  /// （右侧栏、对话下面）。
  String get chatWidth => _values['chatWidth'] == 'wide' ? 'wide' : 'full';
  set chatWidth(String width) => _set('chatWidth', width == 'wide' ? 'wide' : 'full');
  String get shellDock => _values['shellDock'] == 'bottom' ? 'bottom' : 'side';
  set shellDock(String dock) => _set('shellDock', dock == 'side' ? null : dock);

  /// 對話下面的終端面板開著沒有（網頁端的 shellDockOpen，沒設過是開著）與拖好的高度（CSS 像素，沒拖過是 null）。
  bool get shellDockOpen => _values['shellDockOpen'] as bool? ?? true;
  set shellDockOpen(bool open) => _set('shellDockOpen', open);
  double? get shellDockHeight => (_values['shellDockHeight'] as num?)?.toDouble();
  set shellDockHeight(double? height) => _set('shellDockHeight', height?.roundToDouble());

  /// 回車直接發送（沒設過時滑鼠操作是、觸控不是）與顯示終端按鍵（沒設過時觸控顯示）。
  bool enterSends({required bool touch}) => _values['enterSends'] as bool? ?? !touch;
  set enterSendsValue(bool on) => _set('enterSends', on);
  bool keybar({required bool touch}) => _values['keybar'] as bool? ?? touch;
  set keybarValue(bool on) => _set('keybar', on);

  /// 網頁版在 iPhone、iPad 的 Safari 裡按過「知道了」，不再建議添加到主屏幕（網頁端 localStorage 的 tap-code.home-screen-notice）。
  bool get homeScreenDismissed => _values['homeScreenDismissed'] == true;
  set homeScreenDismissed(bool on) => _set('homeScreenDismissed', on ? true : null);

  /// 系統通知開了沒有（網頁端的 prefs.notify）。
  bool get notify => _values['notify'] as bool? ?? false;
  set notify(bool on) => _set('notify', on ? true : null);

  bool get performanceMonitor => _values['performanceMonitor'] == true;
  set performanceMonitor(bool on) => _set('performanceMonitor', on ? true : null);

  bool get compactPerformanceMonitor => _values['compactPerformanceMonitor'] == true;
  set compactPerformanceMonitor(bool on) => _set('compactPerformanceMonitor', on ? true : null);

  /// 上次打開的設定分類（電腦打開設定時直接回到那一類，網頁端存在 localStorage 的 tap-code.settings.section）。
  String? get settingsSection => _values['settingsSection'] as String?;
  set settingsSection(String? id) => _set('settingsSection', id);

  int _size(String key, int fallback, int low, int high) {
    final value = (_values[key] as num?)?.round() ?? fallback;
    return value.clamp(low, high);
  }

  /// 電腦上右側欄開著沒有（網頁端的 prefs.changes，預設收著）；寬度（拖動左緣調整，260–520，預設 320）；看 diff、預覽時
  /// 放寬後拖好的寬度（沒拖過是 null，照預設）。
  bool get inspector => _values['inspector'] as bool? ?? false;
  set inspector(bool open) => _set('inspector', open);
  double get inspectorWidth => ((_values['inspectorWidth'] as num?)?.toDouble() ?? 320).clamp(260, 520);
  set inspectorWidth(double width) => _set('inspectorWidth', width.clamp(260, 520).roundToDouble());
  double? get inspectorWideWidth => (_values['inspectorWideWidth'] as num?)?.toDouble();
  set inspectorWideWidth(double? width) => _set('inspectorWideWidth', width?.roundToDouble());

  /// 電腦上開發伺服器的預覽停靠在對話右邊（網頁端的 prefs.previewDock，沒設過是停靠；false 是全屏）與停靠的寬度（CSS
  /// 像素，拖動左緣調整；沒拖過是 null，照 560）。
  bool get previewDock => _values['previewDock'] as bool? ?? true;
  set previewDock(bool dock) => _set('previewDock', dock ? null : false);
  double? get previewWidth => (_values['previewWidth'] as num?)?.toDouble();
  set previewWidth(double? width) => _set('previewWidth', width?.roundToDouble());

  /// 開發伺服器的預覽一打開就加標注腳本的專案（網頁端 previewFeedback.ts 的 bridgeRemembered：說明卡上勾的「这个项目以后
  /// 打开预览时就加载」，記在這台裝置的 tap-code.preview-bridge.<專案>；設定的「设备与登录」與預覽的「···」都能關）。
  Set<String> get previewBridges => switch (_values['previewBridges']) {
    final List<Object?> ids => {...ids.whereType<String>()},
    _ => const {},
  };
  bool bridgeRemembered(String? project) => project != null && project.isNotEmpty && previewBridges.contains(project);
  void setBridgeRemembered(String project, bool on) {
    final ids = {...previewBridges};
    if (on ? !ids.add(project) : !ids.remove(project)) return;
    _set('previewBridges', ids.isEmpty ? null : (ids.toList()..sort()));
  }

  /// 預覽上面一列「标注」第一次的說明已經按過「知道了」（網頁端的 tap-code.hint.annotate）。
  bool get annotateHinted => _values['annotateHinted'] == true;
  set annotateHinted(bool done) => _set('annotateHinted', done ? true : null);

  /// 電腦上看 diff 要不要左右對照（網頁端存在 localStorage 的 tap-code.diff-split）。
  bool get diffSplit => _values['diffSplit'] as bool? ?? false;
  set diffSplit(bool on) => _set('diffSplit', on);

  /// 「改动」裡標了「已看」的檔案（網頁端存在 localStorage 的 tap-code.reviewed）：會話 → 最後改的時刻與標記，只留最近
  /// 用過的 40 個會話（見 logic/inspector.dart 的 savedReviewed）。
  ReviewedStore get reviewed => switch (_values['reviewed']) {
    // 讀不懂就當成沒有。
    final Map stored => {
      for (final MapEntry(:key, :value) in stored.entries)
        if (key is String && value is Map && value['files'] is Map)
          key: (
            at: (value['at'] as num?)?.toInt() ?? 0,
            files: {
              for (final MapEntry(key: path, value: mark) in (value['files'] as Map).entries)
                if (path is String && mark is String) path: mark,
            },
          ),
    },
    _ => {},
  };
  set reviewed(ReviewedStore store) => _set(
    'reviewed',
    store.isEmpty
        ? null
        : {
            for (final MapEntry(:key, :value) in store.entries) key: {'at': value.at, 'files': value.files},
          },
  );

  /// 「详情」裡收起了哪幾段（網頁端存在 localStorage 的 tap-code.details-folds，只記收起的）。
  Set<String> get detailsFolded => switch (_values['detailsFolded']) {
    final List stored => {...stored.whereType<String>()},
    _ => {},
  };
  set detailsFolded(Set<String> ids) => _set('detailsFolded', ids.isEmpty ? null : (ids.toList()..sort()));

  /// 統籌頁上次停留的分頁（依工作區與團隊記憶，不強制變更首次預設）。
  String? teamLeaderTab(String teamId) => switch (_navigation('teamLeaderTabs')) {
    final Map stored when stored[teamId] is String => stored[teamId] as String,
    _ => null,
  };
  void setTeamLeaderTab(String teamId, String tabName) {
    if (teamId.isEmpty) return;
    final stored = switch (_navigation('teamLeaderTabs')) {
      final Map m => {...m.cast<String, Object?>()},
      _ => <String, Object?>{},
    };
    if (stored[teamId] == tabName) return;
    stored[teamId] = tabName;
    if (stored.length > 64) {
      stored.remove(stored.keys.first);
    }
    _setNavigation('teamLeaderTabs', stored);
  }

  /// 團隊流程分頁的顯示模式（`'byRequirement'` 或 `'byTime'`，依伺服器與團隊記憶）。
  String? teamFlowMode(String teamId, {String? serverId}) =>
      _teamScopedString('teamFlowMode', teamId, serverId: serverId);

  void setTeamFlowMode(String teamId, String mode, {String? serverId}) =>
      _setTeamScopedString('teamFlowMode', teamId, mode, serverId: serverId);

  /// 團隊流程「按时间」記憶的時間範圍（`'6h'`、`'24h'`、`'3d'`、`'7d'`，依伺服器與團隊記憶）。
  String? teamTimelineRange(String teamId, {String? serverId}) =>
      _teamScopedString('teamTimelineRange', teamId, serverId: serverId);

  void setTeamTimelineRange(String teamId, String? rangeId, {String? serverId}) =>
      _setTeamScopedString('teamTimelineRange', teamId, rangeId, serverId: serverId);

  /// 團隊流程「按时间」記憶的成員篩選（成員 `sessionId`；`null` 為全部成員，依伺服器與團隊記憶）。
  String? teamTimelineMember(String teamId, {String? serverId}) =>
      _teamScopedString('teamTimelineMember', teamId, serverId: serverId);

  void setTeamTimelineMember(String teamId, String? memberSessionId, {String? serverId}) =>
      _setTeamScopedString('teamTimelineMember', teamId, memberSessionId, serverId: serverId);

  String? _teamScopedString(String navKey, String teamId, {String? serverId}) {
    if (teamId.isEmpty) return null;
    final key = (serverId != null && serverId.isNotEmpty) ? '$serverId:$teamId' : teamId;
    return switch (_navigation(navKey)) {
      final Map stored when stored[key] is String => stored[key] as String,
      _ => null,
    };
  }

  void _setTeamScopedString(String navKey, String teamId, String? value, {String? serverId}) {
    if (teamId.isEmpty) return;
    final key = (serverId != null && serverId.isNotEmpty) ? '$serverId:$teamId' : teamId;
    final stored = switch (_navigation(navKey)) {
      final Map m => {...m.cast<String, Object?>()},
      _ => <String, Object?>{},
    };
    if (value == null || value.isEmpty) {
      if (!stored.containsKey(key)) return;
      stored.remove(key);
    } else {
      if (stored[key] == value) return;
      stored[key] = value;
      if (stored.length > 64) {
        stored.remove(stored.keys.first);
      }
    }
    _setNavigation(navKey, stored.isEmpty ? null : stored);
  }

  /// 團隊流程分頁的顯示密度偏好（`true` 緊湊、`false` 標準、`null` 未設定時依需求數預設）。
  bool? teamFlowCompact(String teamId) => switch (_navigation('teamFlowCompact')) {
    final Map stored when stored[teamId] is bool => stored[teamId] as bool,
    _ => null,
  };
  void setTeamFlowCompact(String teamId, bool compact) {
    if (teamId.isEmpty) return;
    final stored = switch (_navigation('teamFlowCompact')) {
      final Map m => {...m.cast<String, Object?>()},
      _ => <String, Object?>{},
    };
    if (stored[teamId] == compact) return;
    stored[teamId] = compact;
    if (stored.length > 64) {
      stored.remove(stored.keys.first);
    }
    _setNavigation('teamFlowCompact', stored);
  }

  /// 團隊流程分頁展開中的需求 ID 集合（依工作區與團隊記憶）。
  Set<String> teamFlowExpanded(String teamId) => switch (_navigation('teamFlowExpanded')) {
    final Map stored when stored[teamId] is List => {...(stored[teamId] as List).whereType<String>()},
    _ => const {},
  };
  void setTeamFlowExpanded(String teamId, Set<String> ids) {
    if (teamId.isEmpty) return;
    final stored = switch (_navigation('teamFlowExpanded')) {
      final Map m => {...m.cast<String, Object?>()},
      _ => <String, Object?>{},
    };
    final next = ids.toList()..sort();
    final prev = stored[teamId] is List ? (stored[teamId] as List).whereType<String>().toList() : const <String>[];
    if (listEquals(prev, next)) return;
    if (next.isEmpty) {
      stored.remove(teamId);
    } else {
      stored[teamId] = next;
      if (stored.length > 64) {
        stored.remove(stored.keys.first);
      }
    }
    _setNavigation('teamFlowExpanded', stored.isEmpty ? null : stored);
  }

  /// 「改动」裡攢著的逐行評論（網頁端存在 localStorage 的 tap-code.draft.comments.<會話>）：會話 → 評論的 JSON 清單
  /// （讀法見 logic/diff_comments.dart 的 DiffComment.fromJson）；放進輸入卡或全部刪除後拿掉那個會話。
  List<Object?> diffComments(String session) => switch (_values['diffComments']) {
    final Map stored when stored[session] is List => stored[session] as List<Object?>,
    _ => const [],
  };
  void setDiffComments(String session, List<Object?> comments) {
    final stored = switch (_values['diffComments']) {
      final Map stored => {...stored.cast<String, Object?>()},
      _ => <String, Object?>{},
    };
    if (comments.isEmpty) {
      stored.remove(session);
    } else {
      stored[session] = comments;
    }
    _set('diffComments', stored.isEmpty ? null : stored);
  }

  /// 交叉審查的意見處理到哪裡（網頁端存在 localStorage 的 tap-code.draft.reviews）：審查的會話 → applied（放進評論了）或
  /// sent（交回去修了），只留最近的 100 次（讀寫見 lib/state/review_outcomes.dart）。
  Map<String, String> get reviewMarks => switch (_values['reviewMarks']) {
    final Map stored => {
      for (final MapEntry(:key, :value) in stored.entries)
        if (key is String && value is String) key: value,
    },
    _ => {},
  };
  set reviewMarks(Map<String, String> marks) {
    final entries = marks.entries.toList();
    final kept = entries.length > 100 ? entries.sublist(entries.length - 100) : entries;
    _set('reviewMarks', kept.isEmpty ? null : Map.fromEntries(kept));
  }

  /// 執行內核停止／卸載提交後的復原紀錄（依 `origin|backendId` 保存，不存憑據與確認碼），離開設定頁再回來仍可查看。
  /// 同時以記憶體集合保存當次尚未收到 202 的暫時鎖定（不落盤），瀏覽器重整後自動解除、避免非 202 紀錄長期鎖定。
  final _transientLifecycleLocks = <String>{};

  bool hasTransientLifecycleLock(String key) => _transientLifecycleLocks.contains(key);

  Map<String, Object?>? serviceLifecycleRecord(String key) {
    final all = _values['serviceLifecycle'];
    if (all is! Map) return null;
    final entry = all[key];
    return entry is Map ? entry.cast<String, Object?>() : null;
  }

  void setServiceLifecycleRecord(String key, Map<String, Object?>? record, {bool transientLock = false}) {
    final existing = _values['serviceLifecycle'];
    final next = existing is Map ? Map<String, Object?>.from(existing.cast<String, Object?>()) : <String, Object?>{};
    final hadTransient = _transientLifecycleLocks.contains(key);
    final wantTransient = record != null && transientLock;
    if (wantTransient) {
      _transientLifecycleLocks.add(key);
    } else {
      _transientLifecycleLocks.remove(key);
    }
    final transientChanged = hadTransient != wantTransient;
    if (record == null) {
      if (!next.containsKey(key)) {
        if (transientChanged) notifyListeners();
        return;
      }
      next.remove(key);
    } else {
      next[key] = record;
    }
    final value = next.isEmpty ? null : next;
    final dataChanged = value == null
        ? _values.containsKey('serviceLifecycle')
        : jsonEncode(_values['serviceLifecycle']) != jsonEncode(value);
    if (!dataChanged) {
      if (transientChanged) notifyListeners();
      return;
    }
    _set('serviceLifecycle', value);
  }

  /// 更新日誌顯示語言（`zh` 為簡體中文，`en` 為英文，預設簡體中文）。
  String get changelogLang => _values['changelogLang'] == 'en' ? 'en' : 'zh';
  set changelogLang(String lang) => _set('changelogLang', lang == 'en' ? 'en' : null);

  /// 此裝置獨立選擇的原生用戶端更新頻道（`stable`、`preview` 或 `dev`；未手動指定時為 null，沿用目前用戶端自身頻道）。
  String? get clientUpdateChannel => switch (_values['clientUpdateChannel']) {
    final String ch when ch == 'stable' || ch == 'preview' || ch == 'dev' => ch,
    _ => null,
  };
  set clientUpdateChannel(String? channel) {
    final valid = channel == 'stable' || channel == 'preview' || channel == 'dev' ? channel : null;
    _set('clientUpdateChannel', valid);
  }

  /// 此裝置原生用戶端本機獨立的「開發環境」開關（不含權杖，權杖僅加密儲存於 ServerStore 鑰匙圈）。
  bool get clientDevEnabled => _values['clientDevEnabled'] == true;
  set clientDevEnabled(bool on) => _set('clientDevEnabled', on ? true : null);

  /// 此裝置原生用戶端本機獨立的開發版私有倉庫（`owner/repo`；不含權杖）。讀入時將舊公開倉名稱正規化，不改寫磁碟原檔。
  String get clientDevRepo => canonicalPublicReleaseRepo(_values['clientDevRepo'] as String? ?? '');
  set clientDevRepo(String repo) {
    final trimmed = repo.trim();
    _set('clientDevRepo', trimmed.isEmpty ? null : trimmed);
  }

  /// 此裝置原生用戶端本機開發環境是否已啟用並填妥倉庫。
  bool get isClientDevUnlocked => clientDevEnabled && clientDevRepo.isNotEmpty;

  /// iOS 開發版自建簽名服務的 HTTPS 位址（不含權杖；權杖僅保存在 ServerStore 系統憑據庫）。
  String get iosSignerUrl => (_values['iosSignerUrl'] as String? ?? '').trim();
  set iosSignerUrl(String url) {
    final trimmed = url.trim();
    _set('iosSignerUrl', trimmed.isEmpty ? null : trimmed);
  }

  /// iOS 開發版在簽名服務上選定的專案編號（不含權杖）。
  String get iosSignerProjectId => (_values['iosSignerProjectId'] as String? ?? '').trim();
  set iosSignerProjectId(String id) {
    final trimmed = id.trim();
    _set('iosSignerProjectId', trimmed.isEmpty ? null : trimmed);
  }

  /// iOS 開發版在簽名服務上選定的專案顯示名稱。
  String get iosSignerProjectName => (_values['iosSignerProjectName'] as String? ?? '').trim();
  set iosSignerProjectName(String name) {
    final trimmed = name.trim();
    _set('iosSignerProjectName', trimmed.isEmpty ? null : trimmed);
  }

  /// 清除本機偏好中的 iOS 簽名服務位址與專案紀錄（呼叫方另行清除 ServerStore 中的權杖）。
  void clearIosSignerConfig() {
    iosSignerUrl = '';
    iosSignerProjectId = '';
    iosSignerProjectName = '';
  }

  /// 各直連伺服器最近一次已知的「開發環境」解鎖狀態（伺服器 ID → bool，僅存布林值，不含倉庫網址或權杖）：
  /// 供「设置 → 客户端」首幀立即呈現與伺服器一致的頻道項，避免等待摘要回應或連接舊版內核時「开发版」延遲跳出。
  Map<String, bool> get serverDevUnlockedMap => switch (_values['serverDevUnlocked']) {
    final Map stored => {
      for (final MapEntry(:key, :value) in stored.entries)
        if (key is String && value is bool) key: value,
    },
    _ => const {},
  };

  bool? serverDevUnlocked(String serverId) => serverId.isEmpty ? null : serverDevUnlockedMap[serverId];

  void setServerDevUnlocked(String serverId, bool unlocked) {
    if (serverId.isEmpty) return;
    final current = serverDevUnlockedMap;
    if (current[serverId] == unlocked) return;
    _set('serverDevUnlocked', {...current, serverId: unlocked});
  }

  /// 本用戶端發起「全部更新」後寫入的接續紀錄（以伺服器鍵索引）：
  /// 頁面關閉後重開時用來識別是否為本端啟動、是否已執行過自身更新，避免漏做或重複執行。
  Map<String, Object?>? updateAllRecord(String key) {
    final map = _values['updateAllRecords'];
    if (map is! Map) return null;
    final raw = map[key];
    return raw is Map ? raw.cast<String, Object?>() : null;
  }

  void setUpdateAllRecord(String key, Map<String, Object?>? value) {
    final current = (_values['updateAllRecords'] as Map?)?.cast<String, Object?>() ?? <String, Object?>{};
    final next = {...current};
    if (value == null) {
      if (!next.containsKey(key)) return;
      next.remove(key);
    } else {
      next[key] = value;
    }
    _set('updateAllRecords', next.isEmpty ? null : next);
  }

  /// 使用者已收起的「全部更新」結束紀錄 ID（以伺服器鍵索引），供頁首與側欄共用並跨重開保留。
  String? updateAllDismissedRun(String key) {
    final map = _values['updateAllDismissedRuns'];
    if (map is! Map) return null;
    final raw = map[key];
    return raw is String && raw.isNotEmpty ? raw : null;
  }

  void setUpdateAllDismissedRun(String key, String? runId) {
    final current = (_values['updateAllDismissedRuns'] as Map?)?.cast<String, Object?>() ?? <String, Object?>{};
    final next = {...current};
    if (runId == null || runId.isEmpty) {
      if (!next.containsKey(key)) return;
      next.remove(key);
    } else {
      next[key] = runId;
    }
    _set('updateAllDismissedRuns', next.isEmpty ? null : next);
  }

  /// 一次改好幾項（寫一次檔、通知一次）；跟原本一樣的不算改（清單、對照照內容比）。
  void _setAll(Map<String, Object?> changes) {
    var changed = false;
    for (final MapEntry(:key, :value) in changes.entries) {
      if (value == null) {
        if (_values.containsKey(key)) {
          _values.remove(key);
          changed = true;
        }
      } else if (jsonEncode(_values[key]) != jsonEncode(value)) {
        _values[key] = value;
        changed = true;
      }
    }
    if (!changed) return;
    _file?.write(jsonEncode(_values));
    notifyListeners();
  }

  void _set(String key, Object? value) {
    if (_values[key] == value) return;
    if (value == null) {
      _values.remove(key);
    } else {
      _values[key] = value;
    }
    _file?.write(jsonEncode(_values));
    notifyListeners();
  }

  @visibleForTesting
  Map<String, Object?> debugValues() => Map.unmodifiable(_values);

  final List<VoidCallback> _disposeCallbacks = [];

  void addDisposeCallback(VoidCallback callback) {
    if (!_disposeCallbacks.contains(callback)) {
      _disposeCallbacks.add(callback);
    }
  }

  void removeDisposeCallback(VoidCallback callback) {
    _disposeCallbacks.remove(callback);
  }

  @override
  void dispose() {
    final callbacks = [..._disposeCallbacks];
    _disposeCallbacks.clear();
    for (final callback in callbacks) {
      callback();
    }
    super.dispose();
  }
}
