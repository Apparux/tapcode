// 主題的清單與這台裝置在用的主題（網頁端 web/src/extensions/themeState.ts、theme.ts 的 applyTheme 與 harness.ts）：
// - 清單以本機（第一台記住的伺服器）為準：主題裝在伺服器上，手機和電腦共用。這台裝置記一份上次讀到的（themes.json），
//   打開 App 時先照它畫，不必等網路、不閃一下官方的顏色；事件連線送 `themes`（另一台裝置裝了、停了）或重新連上時重讀；
//   主題商店安裝、卸載、啟用之後換上伺服器傳回的整份。
// - 選用哪個主題、用哪一套深淺、終端要不要也換色存在這台裝置的偏好（lib/state/prefs.dart 的 theme、themeVariants、
//   terminalColors），選著的主題不能用了（被卸載、停用、設定有問題）就照官方的「默认」畫。
// - 現在的 harness（正在看的會話、新会话頁選的 CLI；都不是時照最近看的）也存在偏好：主題為某個 CLI 寫了一組顏色時整個畫面
//   照它。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../cli/index.dart' show clis, cliOf;
import '../logic/theme_check.dart';
import '../logic/themes.dart';
import '../platform/platform.dart';
import '../theme/builtin_themes.dart';
import '../theme/theme_look.dart';
import 'prefs.dart';
import 'theme_styles.dart';
import 'workspace.dart';

/// 一台伺服器上的主題清單（網頁端 themeState.ts 的 themeApi）。安裝、卸載、啟用之後換上伺服器傳回的整份。
class ThemeStore extends ChangeNotifier {
  ThemeStore(this.api);

  final Api api;

  /// 上次讀到的清單；還沒讀到是 null。
  ThemeList? list;

  /// 伺服器傳回的原文（存進這台裝置的快取用）。
  Map<String, dynamic>? json;

  /// 讀不到的原因（還沒讀到清單時顯示）。
  String? error;

  Future<void>? _loading;
  var _tried = false;

  /// 讀清單（同一時間只讀一次）；讀不到就沿用上次的。
  Future<void> refresh() {
    _tried = true;
    return _loading ??= _refresh().whenComplete(() => _loading = null);
  }

  /// 還沒讀過就讀一次（頁面打開時；讀不到不重試，等事件或重新打開）。
  void ensure() {
    if (!_tried) unawaited(refresh());
  }

  Future<void> _refresh() async {
    try {
      apply(await api.get<Map<String, dynamic>>('/themes'));
    } catch (failure) {
      if (list == null) {
        error = failure is ApiError ? failure.message : '$failure';
        notifyListeners();
      }
    }
  }

  /// 換上伺服器傳回的整份。
  void apply(Map<String, dynamic> next) {
    json = next;
    list = ThemeList.fromJson(next);
    error = null;
    notifyListeners();
  }

  static String _path(String id) => '/themes/${Uri.encodeComponent(id)}';

  /// 安裝（裝在伺服器上，手機和電腦共用）；失敗時丟出 [ApiError]。
  Future<void> install(String id) async => apply(await api.post<Map<String, dynamic>>('${_path(id)}/install'));

  /// 卸載。
  Future<void> uninstall(String id) async => apply(await api.delete<Map<String, dynamic>>(_path(id)));

  /// 啟用或停用。
  Future<void> setEnabled(String id, bool enabled) async =>
      apply(await api.patch<Map<String, dynamic>>(_path(id), {'enabled': enabled}));
}

/// 各台的主題清單（同一個 [Api] 一份）。
final _stores = Expando<ThemeStore>();

ThemeStore themeStoreOf(Api api) => _stores[api] ??= ThemeStore(api);

/// App 裡的那一份：跟著工作區的本機讀清單、記快取，給 TapApp 套用的主題包。
class ThemeHost extends ChangeNotifier {
  ThemeHost._();

  static final shared = ThemeHost._();

  LocalFile? _file;
  ThemeList? _cached;
  Workspace? _workspace;
  ServerSpace? _space;
  ThemeStore? _store;

  /// 本機的主題清單：讀到了照伺服器的，還沒讀到照這台裝置上次記下的。
  ThemeList? get list => _store?.list ?? _cached;

  /// 本機（主題的圖檔向它讀，見 state/theme_images.dart）；還沒有記住的伺服器時是 null。
  Api? get api => _space?.api;

  /// 主題現在的雜湊（清單的 hash；圖檔的網址帶著它）；清單裡沒有是 null。
  String? hashOf(String id) => list?.themes.where((item) => item.id == id).firstOrNull?.hash;

  /// 打開 App 時先讀這台裝置上次記下的清單（不必等網路就能照選著的主題畫）。
  Future<void> load() async {
    final file = await openLocal('themes.json');
    _file = file;
    try {
      final text = file.read();
      final value = text == null ? null : jsonDecode(text);
      if (value is Map) _cached = ThemeList.fromJson(value.cast<String, dynamic>());
    } catch (_) {
      // 讀不懂就當成沒有。
    }
  }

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
    _store?.removeListener(_changed);
    _space = space;
    _store = space == null ? null : themeStoreOf(space.api);
    if (space == null) {
      notifyListeners();
      return;
    }
    space.listen(_message);
    space.onReady(_ready);
    _store!.addListener(_changed);
    unawaited(_store!.refresh());
    notifyListeners();
  }

  /// 主題裝了、停了（可能是另一台裝置）。
  void _message(Map<String, dynamic> message) {
    if (message['type'] == 'themes') unawaited(_store?.refresh());
  }

  /// 連線接上（斷線期間主題可能被別的裝置改了）：重讀。
  void _ready() => unawaited(_store?.refresh());

  void _changed() {
    final json = _store?.json;
    if (json != null) {
      _cached = _store!.list;
      try {
        _file?.write(jsonEncode(json));
      } catch (_) {
        // 存不了就只在這次開啟期間有效。
      }
    }
    notifyListeners();
  }

  /// 測試用：換上一份清單（不經伺服器）。
  @visibleForTesting
  void debugSet(ThemeList? list) {
    _cached = list;
    notifyListeners();
  }

  @visibleForTesting
  void reset() {
    _workspace?.removeListener(_follow);
    _space?.unlisten(_message);
    _space?.offReady(_ready);
    _store?.removeListener(_changed);
    _workspace = null;
    _space = null;
    _store = null;
    _cached = null;
    _file = null;
  }
}

/// 驗證過的主題包（照 id 與雜湊記著，同一份清單拿到同一個，解出來的樣子跟著留著）。
final _packs = <String, ThemePack?>{};

/// 選著的主題能用時是它（內建預設 Claude 永遠可用；商店主題需已安裝、啟用、無錯誤）；選了備選「经典」或不能用時是 null。
ThemePack? usablePack(ThemeList? list, String mode) {
  if (mode == defaultTheme || isLegacyThemeMode(mode)) return builtinClaudePack;
  if (isOfficial(mode)) return null;
  final entry = list?.themes.where((item) => item.id == mode).firstOrNull;
  if (entry == null || !usableTheme(entry)) return null;
  // 第二層的樣式（theme.css）讀到了才帶上（還沒讀到時先照設計變數畫，讀好了 ThemeStyles 通知、重新套用）。
  final css = ThemeStyles.shared.cssOf(entry);
  final key = '${entry.id}\u0000${entry.hash}\u0000${css == null ? '' : 'css'}';
  if (_packs.containsKey(key)) return _packs[key];
  final build = checkTheme(entry.id, entry.manifest!.raw, css: css);
  final pack = build.usable && build.schemes.isNotEmpty
      ? ThemePack(id: entry.id, hash: entry.hash, build: build)
      : null;
  if (_packs.length > 32) _packs.clear();
  return _packs[key] = pack;
}

/// 這台裝置現在套用的主題：主題包（null 是備選「经典」）、用的那一套深淺（light、dark、system）、終端要不要也換色。
typedef AppliedTheme = ({ThemePack? pack, String variant, bool terminal});

/// 照偏好與清單決定套用哪個主題：預設套用內建 Claude（深淺預設跟隨系統、終端配色預設關閉）；
/// 選了備選「经典」時套用原紫羅蘭預設；其他已安裝主題不能用時回退至預設 Claude。
AppliedTheme appliedTheme(Prefs prefs, ThemeList? list) {
  final variants = prefs.themeVariants;
  final chosen = prefs.theme;
  if (isOfficial(chosen)) {
    return (pack: null, variant: officialVariant(variants), terminal: false);
  }
  if (chosen == defaultTheme || isLegacyThemeMode(chosen)) {
    return (
      pack: builtinClaudePack,
      variant: claudeVariant(variants),
      terminal: terminalColorsOn(defaultTheme, prefs.terminalColors),
    );
  }
  final pack = usablePack(list, chosen);
  if (pack == null) {
    return (
      pack: builtinClaudePack,
      variant: claudeVariant(variants),
      terminal: terminalColorsOn(defaultTheme, prefs.terminalColors),
    );
  }
  final entry = list!.themes.firstWhere((item) => item.id == pack.id);
  return (pack: pack, variant: variantOf(entry, variants), terminal: terminalColorsOn(pack.id, prefs.terminalColors));
}

/// 這個 CLI 是哪個 harness（有適配器的 CLI 的 ID）；終端與加進來的 CLI 不是（照最近看的那一個）。
String? harnessOf(String? agent) => cliOf(agent)?.id;

/// 現在的 harness：最近看的那一個，沒看過照第一個 CLI（網頁端 harness.ts 的 saved）。
String currentHarness(Prefs prefs) => cliOf(prefs.harness)?.id ?? clis.first.id;

/// 看了某個 CLI 的會話（或在新会话頁選了它）：有適配器的就換過去、記下來（網頁端 harness.ts 的 seeHarness）。
void seeHarness(Prefs prefs, String? agent) {
  final harness = harnessOf(agent);
  if (harness == null || harness == currentHarness(prefs)) return;
  prefs.harness = harness;
}
