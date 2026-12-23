// 網頁版的「下载」（見 file_download.dart）：交給瀏覽器原生的下載。下載網址不帶憑據也讀得到（後端的能力網址，回應帶
// `Content-Disposition: attachment`），用一個暫時的 `<a download>` 點它：內容直接由瀏覽器寫進磁碟，不先讀進頁面再組
// Blob（大檔案會撐爆分頁）。
import 'dart:ui' show Rect;

import 'package:web/web.dart' as web;

import '../api/transport.dart' show ServerTransport;
import '../logic/file_download.dart';

final FileDownloader platformDownloader = _BrowserDownloader();

class _BrowserDownloader implements FileDownloader {
  @override
  Future<DownloadOutcome> download(
    Uri url, {
    required String name,
    String? mime,
    Rect? origin,
    // 瀏覽器自己連（網頁版的連線層就是瀏覽器）。
    required ServerTransport transport,
  }) async {
    final link = web.HTMLAnchorElement()
      ..href = '$url'
      ..download = safeFileName(name)
      ..rel = 'noopener';
    // 不同來源時瀏覽器不照 download 屬性（後端的附件標頭照樣讓它下載）：開在新分頁，萬一是舊的後端（不帶附件標頭）也不會
    // 把 App 這一頁換掉。
    if ((url.isScheme('http') || url.isScheme('https')) && url.origin != web.window.location.origin) {
      link.target = '_blank';
    }
    web.document.body?.append(link);
    link.click();
    link.remove();
    return const DownloadOutcome(DownloadDone.browser);
  }

  @override
  String? get revealLabel => null;

  @override
  Future<void> reveal(String path) async {}
}
