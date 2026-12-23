// 主題自己的圖檔（paint 型別的設計變數裡的 url(./assets/…)；網頁端 themeCheck.ts 把它換成 themeFileUrl，由瀏覽器讀）：向本機的
// `GET /themes/<id>/files/<路徑>?v=<雜湊>`（公開的接口，帶著主題的雜湊，內容不會變）讀，解碼好記在記憶體裡，同一個主題、同一個
// 雜湊只讀一次；原生版另外存一份在這台裝置的快取資料夾，下次打開 App 不必等網路（網頁版交給瀏覽器的快取）。還沒讀到、讀不到時
// 畫的地方照官方的單色（ui/theme_surface.dart）；本機重新連上、主題清單更新時，讀不到的再試一次。
import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../ui/css_paint.dart';
import 'theme_files.dart';
import 'themes.dart';

class ThemeImages extends ChangeNotifier {
  ThemeImages._() {
    ThemeHost.shared.addListener(_hostChanged);
  }

  static final shared = ThemeImages._();

  final _images = <String, CssImage>{};
  final _pending = <String>{};
  final _failed = <String>{};

  /// 主題 [theme] 的 `url()` 裡寫的 [url]：讀好了是解碼好的圖；還沒讀到（這時開始讀，讀好了通知）、讀不到是 null。
  CssImage? lookup(String theme, String url) {
    final path = themeAssetPath(url);
    if (path == null) return null;
    final hash = ThemeHost.shared.hashOf(theme) ?? '';
    final key = _key(theme, hash, path);
    final found = _images[key];
    if (found != null || _pending.contains(key) || _failed.contains(key)) return found;
    _pending.add(key);
    unawaited(_load(theme, hash, path, key));
    return null;
  }

  static String _key(String theme, String hash, String path) => '$theme\u0000$hash\u0000$path';

  Future<void> _load(String theme, String hash, String path, String key) async {
    try {
      // 快取照主題與雜湊分資料夾：主題改了（雜湊變了）就是另一份（state/theme_files.dart）。
      final bytes = await readThemeFile(theme, hash, path);
      final image = await decodeThemeImage(bytes, svg: path.toLowerCase().endsWith('.svg'));
      if (image == null) throw StateError('图档无法解码');
      _images[key] = image;
    } catch (_) {
      _failed.add(key);
    } finally {
      _pending.remove(key);
    }
    notifyListeners();
  }

  /// 主題清單更新了（重新連上、主題改了）：讀不到的再試一次；雜湊變了的舊圖不再用，放掉。
  void _hostChanged() {
    final current = <String>{
      for (final entry in ThemeHost.shared.list?.themes ?? const []) '${entry.id}\u0000${entry.hash}\u0000',
    };
    final stale = [
      for (final key in _images.keys)
        if (!current.any(key.startsWith)) key,
    ];
    for (final key in stale) {
      _images.remove(key)?.image.dispose();
    }
    if (_failed.isEmpty && stale.isEmpty) return;
    _failed.clear();
    notifyListeners();
  }

  /// 測試用：直接放進一張讀好的圖（不經伺服器）。
  @visibleForTesting
  void debugPut(String theme, String url, CssImage image) {
    final path = themeAssetPath(url)!;
    _images[_key(theme, ThemeHost.shared.hashOf(theme) ?? '', path)] = image;
    notifyListeners();
  }

  @visibleForTesting
  void debugReset() {
    _images.clear();
    _pending.clear();
    _failed.clear();
  }
}

/// `url()` 裡寫的路徑換成主題資料夾裡的檔名（`./assets/bg.png`、`assets/bg.png` → `assets/bg.png`）；不是主題自己的圖檔是
/// null（驗證時已經只收 assets 列出的，見 logic/theme_check.dart）。
String? themeAssetPath(String url) {
  final path = url.trim().replaceFirst(RegExp(r'^\./'), '');
  return RegExp(r'^assets/[a-z0-9][a-z0-9._-]*\.(png|webp|jpg|svg)$').hasMatch(path) ? path : null;
}

/// 解碼一個圖檔：點陣圖照原本的像素（CSS 裡 1 個像素是 1 個 CSS 像素）；SVG 照根元素寫的寬高（沒寫時只有比例）畫成 3 倍的
/// 點陣圖。解不開是 null。
Future<CssImage?> decodeThemeImage(Uint8List bytes, {required bool svg}) async {
  if (!svg) {
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      final frame = await codec.getNextFrame();
      final image = frame.image;
      return CssImage(image, Size(image.width.toDouble(), image.height.toDouble()));
    } finally {
      codec.dispose();
    }
  }
  final info = await vg.loadPicture(SvgBytesLoader(bytes), null);
  try {
    final size = info.size;
    if (size.isEmpty) return null;
    const scale = 3.0;
    final width = (size.width * scale).ceil();
    final height = (size.height * scale).ceil();
    final recorder = ui.PictureRecorder();
    Canvas(recorder)
      ..scale(width / size.width, height / size.height)
      ..drawPicture(info.picture);
    final picture = recorder.endRecording();
    final image = await picture.toImage(width, height);
    picture.dispose();
    return CssImage(image, svgHasSize(utf8.decode(bytes, allowMalformed: true)) ? size : null);
  } finally {
    info.picture.dispose();
  }
}

/// SVG 的根元素寫了寬與高（不是百分比）：有原本的大小；沒寫時只有 viewBox 的比例，照 background-size: auto 縮放。
bool svgHasSize(String text) {
  final root = RegExp(r'<svg\b[^>]*>', caseSensitive: false).firstMatch(text)?[0];
  if (root == null) return false;
  bool given(String name) {
    final value = RegExp('\\s$name\\s*=\\s*["\']([^"\']*)["\']', caseSensitive: false).firstMatch(root)?[1]?.trim();
    return value != null && value.isNotEmpty && !value.endsWith('%');
  }

  return given('width') && given('height');
}
