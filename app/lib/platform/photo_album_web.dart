// 網頁版的圖片保存實作（由 `photo_album.dart` 條件匯入）：建立 Blob 物件網址並以暫時 `<a download>` 觸發瀏覽器下載。
import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:web/web.dart' as web;

Future<void> platformSaveImage(
  Uint8List bytes, {
  required String fileName,
  required String mime,
  Future<String?> Function()? downloadsPathOverride,
}) async {
  final blob = web.Blob([bytes.toJS].toJS, web.BlobPropertyBag(type: mime));
  final url = web.URL.createObjectURL(blob);
  final link = web.HTMLAnchorElement()
    ..href = url
    ..download = fileName
    ..rel = 'noopener';
  web.document.body?.append(link);
  link.click();
  link.remove();
  Timer(const Duration(minutes: 1), () => web.URL.revokeObjectURL(url));
}

Future<void> platformShareImage(
  Uint8List bytes, {
  required String fileName,
  required String mime,
  Rect? origin,
}) => platformSaveImage(bytes, fileName: fileName, mime: mime);
