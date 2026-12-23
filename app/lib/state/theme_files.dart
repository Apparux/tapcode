// 主題資料夾裡的檔案（圖檔、字體）：向本機的 `GET /themes/<id>/files/<路徑>?v=<雜湊>`（公開的接口，帶著主題的雜湊，內容不會變）
// 讀。原生版另外存一份在這台裝置的快取資料夾，照主題與雜湊分資料夾（主題改了、雜湊變了就是另一份），下次打開 App 不必等網路；
// 網頁版交給瀏覽器的快取。圖檔（state/theme_images.dart）與字體（state/theme_font_loader.dart）共用。
import 'dart:async';
import 'dart:typed_data';

import '../platform/platform.dart';
import 'themes.dart';

/// 快取資料夾裡的位置。
String _cachePath(String theme, String hash, String path) => 'theme-files/$theme/${hash.isEmpty ? '-' : hash}/$path';

/// 只讀這台裝置的快取（打開 App 時還沒有連上本機）；沒有存過、沒有雜湊、網頁版是 null。
Future<Uint8List?> cachedThemeFile(String theme, String hash, String path) async =>
    hash.isEmpty ? null : readCacheFile(_cachePath(theme, hash, path));

/// 主題 [theme] 的檔案 [path]（`assets/bg.png`、`fonts/x.woff2`）：先看快取，沒有時向本機讀、存一份。讀不到時丟出錯誤
/// （還沒有連上本機時是 [StateError]，後端回錯誤、連不上時是 ApiError）。
Future<Uint8List> readThemeFile(String theme, String hash, String path) async {
  final cached = await cachedThemeFile(theme, hash, path);
  if (cached != null) return cached;
  final api = ThemeHost.shared.api;
  if (api == null) throw StateError('还没有连上本机');
  final file = path.split('/').map(Uri.encodeComponent).join('/');
  final version = hash.isEmpty ? '' : '?v=${Uri.encodeQueryComponent(hash)}';
  final bytes = await api.bytes('/themes/${Uri.encodeComponent(theme)}/files/$file$version');
  if (hash.isNotEmpty) unawaited(writeCacheFile(_cachePath(theme, hash, path), bytes));
  return bytes;
}
