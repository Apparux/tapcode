// 原生（iOS、macOS、Android）與網頁版不同的地方：WebSocket、存在本機的小檔案、User-Agent、連不上的錯誤種類、
// 圖片放進剪貼簿。原生用 dart:io（native.dart），網頁版用瀏覽器的接口（web.dart）；其他程式只經這裡用，不直接匯入 dart:io。
import 'native.dart' if (dart.library.js_interop) 'web.dart' as platform_impl;
import 'socket.dart';

export 'clipboard.dart';
export 'socket.dart';
export 'native.dart' if (dart.library.js_interop) 'web.dart';

extension InflaterClose on Inflater {
  /// 關閉解壓縮串流並清空殘留緩衝，釋放原生 ZLib 資源。
  void close() => platform_impl.closeInflater(this);
}
