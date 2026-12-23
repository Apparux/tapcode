// 主題第二層的樣式檔（theme.json 的 `css`，多半是 theme.css；主題第五步）：網頁端 theme.ts 的 build 先抓樣式檔、照規則過濾，
// 做好的記在 localStorage（下次打開不必再抓）。App 跟圖檔、字體一樣經 state/theme_files.dart 向本機的
// `GET /themes/<id>/files/<檔名>?v=<雜湊>` 讀原文（原生版另存一份在快取資料夾，照主題與雜湊分資料夾，內容不會變），記在記憶體；
// 打開 App 時先讀選著的那一個的快取（main.dart 的 [ThemeStyles.warm]），第一格就照它畫。過濾與解析在 theme/theme_css.dart
// （checkTheme 帶著原文做，跟網頁端一樣）。還沒讀到、讀不到時主題照設計變數畫（沒有掛勾樣式），讀到了通知 App 重新套用。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../logic/themes.dart' show ThemeEntry;
import 'theme_files.dart';
import 'themes.dart';

class ThemeStyles extends ChangeNotifier {
  ThemeStyles._() {
    ThemeHost.shared.addListener(_hostChanged);
  }

  static final shared = ThemeStyles._();

  final _texts = <String, String>{};
  final _pending = <String>{};
  final _failed = <String>{};

  static String _key(String theme, String hash) => '$theme\u0000$hash';

  /// 樣式檔的檔名（清單的 css；只收資料夾裡的 .css，跟網頁端驗證的一樣）；沒寫是 null。
  static String? fileOf(ThemeEntry entry) {
    final css = entry.manifest?.raw['css'];
    return css is String && RegExp(r'^[a-z0-9][a-z0-9._-]*\.css$').hasMatch(css) ? css : null;
  }

  /// 主題 [entry] 的樣式檔原文：讀好了是內容；還沒讀到（這時開始讀，讀好了通知）、讀不到、沒寫樣式檔是 null。
  String? cssOf(ThemeEntry entry) {
    final file = fileOf(entry);
    if (file == null) return null;
    final key = _key(entry.id, entry.hash);
    final found = _texts[key];
    if (found != null || _pending.contains(key) || _failed.contains(key)) return found;
    _pending.add(key);
    unawaited(_load(entry.id, entry.hash, file, key));
    return null;
  }

  /// 打開 App 時先讀選著的主題 [theme] 的樣式檔（這台裝置的快取裡有的話，第一格就照它畫）。
  Future<void> warm(String theme) async {
    final entry = ThemeHost.shared.list?.themes.where((item) => item.id == theme).firstOrNull;
    if (entry == null) return;
    final file = fileOf(entry);
    if (file == null) return;
    try {
      final bytes = await cachedThemeFile(entry.id, entry.hash, file);
      if (bytes != null) _texts[_key(entry.id, entry.hash)] = utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      // 快取讀不到就等網路。
    }
  }

  Future<void> _load(String theme, String hash, String file, String key) async {
    try {
      // 先看快取，沒有時向本機讀、存一份；還沒連上本機、後端回錯誤時算讀不到（主題清單更新時再試）。
      final bytes = await readThemeFile(theme, hash, file);
      _texts[key] = utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      _failed.add(key);
    } finally {
      _pending.remove(key);
    }
    notifyListeners();
  }

  /// 主題清單更新了（重新連上、主題改了）：讀不到的再試一次；雜湊變了的舊內容放掉。
  void _hostChanged() {
    final current = <String>{for (final entry in ThemeHost.shared.list?.themes ?? const []) _key(entry.id, entry.hash)};
    final stale = [
      for (final key in _texts.keys)
        if (!current.contains(key)) key,
    ];
    for (final key in stale) {
      _texts.remove(key);
    }
    if (_failed.isEmpty) return;
    _failed.clear();
    notifyListeners();
  }

  /// 測試用：直接放進一份樣式（不經伺服器）。
  @visibleForTesting
  void debugPut(String theme, String hash, String css) {
    _texts[_key(theme, hash)] = css;
    notifyListeners();
  }

  @visibleForTesting
  void debugReset() {
    _texts.clear();
    _pending.clear();
    _failed.clear();
  }
}
