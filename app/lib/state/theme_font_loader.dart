// 主題自帶的字體（theme.json 的 `fonts`，woff2；網頁端 themeCheck.ts 為每一個產生 @font-face，由瀏覽器讀）：向本機讀檔
// （state/theme_files.dart，跟圖檔同一個接口與快取），用 FontLoader 登記成 App 的字型（theme/theme_fonts.dart 的 themeFamilyName：
// 照主題、雜湊與字族分開），TapFontScope 照它換介面與等寬字體。
// - 一個字族的檔都讀到了才一起登記（同一個名字的 FontLoader 只能加、拿不掉）；後端回錯誤（例如 404）的那一個檔照瀏覽器跳過，
//   連不上、還沒有連上本機的算還在載入（照原本的字畫），本機重新連上、主題清單更新時再試。
// - 登記之後量一次：這個平台載不了（Linux 的 flutter_tester 沒有 brotli，woff2 登記了也用不上）時，照瀏覽器載不到 @font-face 跳過
//   那個字族，這一份雜湊不再試。
// - 打開 App 時先照這台裝置的快取登記（[ThemeFontLoader.preload]：main.dart 在畫第一格之前等它），用了主題字體的畫面第一格就照
//   主題的字畫，不閃一下官方的字。
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../api/api.dart';
import '../logic/themes.dart';
import '../theme/theme_fonts.dart';
import 'prefs.dart';
import 'theme_files.dart';
import 'themes.dart';

/// 一個主題字族載到哪裡。
enum _Status {
  loading,
  ready,

  /// 讀不到（連不上、還沒有連上本機）：等重新連上再試；這段期間算還在載入。
  retry,

  /// 檔案都不在、這個平台載不了：跳過這個字族。
  broken,
}

class _Family {
  _Family(this.name, this.faces);

  /// 登記的名字。
  final String name;
  final List<ThemeFontFace> faces;
  var status = _Status.loading;
}

class ThemeFontLoader extends ChangeNotifier implements ThemeFontStore {
  ThemeFontLoader._() {
    ThemeHost.shared.addListener(_hostChanged);
  }

  static final shared = ThemeFontLoader._();

  /// 測試用：讀主題的檔案（不經伺服器；Linux 的測試載不了 woff2，給解開的 TTF）。
  @visibleForTesting
  static Future<Uint8List> Function(String theme, String hash, String path)? debugRead;

  final _families = <String, _Family>{};

  static String _key(String theme, String hash, String family) => '$theme\u0000$hash\u0000${family.toLowerCase()}';

  @override
  ThemeFontSet fontsOf(ThemeFontRequest request) {
    if (kIsWeb) return ThemeFontSet.none;
    final ready = <String, ThemeFamily>{};
    final pending = <String>{};
    final declared = <String>{};
    for (final MapEntry(key: family, value: faces) in familiesOf(request.faces).entries) {
      final lower = family.toLowerCase();
      declared.add(lower);
      final state = _families[_key(request.id, request.hash, family)] ??= _start(request, family, faces);
      switch (state.status) {
        case _Status.ready:
          ready[lower] = ThemeFamily(state.name, italic: faces.any((face) => face.italic));
        case _Status.loading || _Status.retry:
          pending.add(lower);
        case _Status.broken:
          break;
      }
    }
    return ThemeFontSet(ready: ready, pending: pending, declared: declared);
  }

  _Family _start(ThemeFontRequest request, String family, List<ThemeFontFace> faces) {
    final state = _Family(themeFamilyName(request.id, request.hash, family), faces);
    unawaited(_load(request.id, request.hash, state));
    return state;
  }

  Future<void> _load(String theme, String hash, _Family family) async {
    final files = <Uint8List>[];
    var retry = false;
    for (final face in family.faces) {
      try {
        files.add(await (debugRead ?? readThemeFile)(theme, hash, face.src));
      } on ApiError catch (error) {
        // 後端回了錯誤（檔案不在）：跳過這一個，跟瀏覽器一樣；連不上的等重新連上再試。
        if (error.transient) retry = true;
      } catch (_) {
        // 還沒有連上本機。
        retry = true;
      }
    }
    if (retry) {
      family.status = _Status.retry;
    } else if (files.isEmpty) {
      family.status = _Status.broken;
    } else {
      await _register(family, files);
    }
    notifyListeners();
  }

  /// 一起登記一個字族的檔，再量一次這個平台用不用得上。
  static Future<void> _register(_Family family, List<Uint8List> files) async {
    final loader = FontLoader(family.name);
    for (final bytes in files) {
      loader.addFont(Future.value(ByteData.sublistView(bytes)));
    }
    try {
      await loader.load();
    } catch (_) {
      // 登記不了：下面量起來跟沒有登記一樣，跳過。
    }
    family.status = registeredFont(family.name) ? _Status.ready : _Status.broken;
  }

  /// 打開 App 時（還沒有連上本機）：[request] 宣告的字族在這台裝置的快取裡都有的先登記好（main.dart 在畫第一格之前等它，
  /// 最多等一下；沒有快取、網頁版的照常在用到時讀）。
  Future<void> preload(ThemeFontRequest? request) async {
    if (kIsWeb || request == null) return;
    for (final MapEntry(key: family, value: faces) in familiesOf(request.faces).entries) {
      final key = _key(request.id, request.hash, family);
      if (_families.containsKey(key)) continue;
      final files = <Uint8List>[];
      for (final face in faces) {
        final bytes = await cachedThemeFile(request.id, request.hash, face.src);
        if (bytes == null) break;
        files.add(bytes);
      }
      if (files.length != faces.length || _families.containsKey(key)) continue;
      final state = _families[key] = _Family(themeFamilyName(request.id, request.hash, family), faces);
      await _register(state, files);
    }
    notifyListeners();
  }

  /// 主題清單更新了（本機重新連上、主題改了）：讀不到的再試一次。
  void _hostChanged() {
    final again = [
      for (final MapEntry(:key, :value) in _families.entries)
        if (value.status == _Status.retry) key,
    ];
    if (again.isEmpty) return;
    again.forEach(_families.remove);
    notifyListeners();
  }

  @visibleForTesting
  void debugReset() {
    _families.clear();
    debugRead = null;
  }
}

/// 照字族分開宣告的字體（CSS 的字族名稱不分大小寫；名字照第一個寫的）。
Map<String, List<ThemeFontFace>> familiesOf(List<ThemeFontFace> faces) {
  final out = <String, List<ThemeFontFace>>{};
  final names = <String, String>{};
  for (final face in faces) {
    final name = names[face.family.toLowerCase()] ??= face.family;
    (out[name] ??= []).add(face);
  }
  return out;
}

/// 字族 [family] 登記了、這個平台用得上：量兩段字（西文、中文），跟一個沒有登記的名字（引擎照預設的字畫）寬度不同就是用得上。
bool registeredFont(String family) {
  double width(String name, String text) {
    final builder = ui.ParagraphBuilder(ui.ParagraphStyle())
      ..pushStyle(ui.TextStyle(fontFamily: name, fontSize: 64))
      ..addText(text);
    final paragraph = builder.build()..layout(const ui.ParagraphConstraints(width: double.infinity));
    final width = paragraph.maxIntrinsicWidth;
    paragraph.dispose();
    return width;
  }

  for (final text in const ['Hamburgefonstiv 0123', '永和九年，岁在癸丑']) {
    if ((width(family, text) - width('tap-theme:none', text)).abs() > 0.01) return true;
  }
  return false;
}

/// 這台裝置現在套用的主題要的字體（main.dart 交給 TapFontScope）：官方的「默认」、主題沒宣告字體也沒改 `--sans`、`--mono` 時是 null。
ThemeFontRequest? themeFontsFor(Prefs prefs, ThemeList? list) {
  if (kIsWeb) return null;
  final applied = appliedTheme(prefs, list);
  final pack = applied.pack;
  if (pack == null) return null;
  final entry = list?.themes.where((item) => item.id == pack.id).firstOrNull;
  return themeFontRequest(
    pack,
    manifest: entry?.manifest?.raw,
    variant: applied.variant,
    harness: currentHarness(prefs),
    store: ThemeFontLoader.shared,
  );
}
