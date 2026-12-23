// 預覽檔案的「下载」（右側欄「文件」、手機上推入的預覽頁）共用的型別與純邏輯；各平台怎麼存在 platform/file_download*.dart。
// 下載的內容是檔案原本的位元組：後端給一個下載用的能力網址（`POST /sessions/{id}/preview` 帶 `download: true`，見
// server/src/preview.rs 的 `create_download`），回應帶 `Content-Disposition: attachment`，不限大小、串流送出。
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:http/http.dart' as http show ClientException;

import '../api/api.dart' show ApiError;
import '../api/transport.dart' show ServerTransport, TransportError;

/// 下載交給平台之後的結果。
enum DownloadDone {
  /// 交給瀏覽器的下載（網頁版）：進度與存到哪裡由瀏覽器顯示。
  browser,

  /// 打開了系統的分享面板，選了某一項（iPhone）。
  shared,

  /// 打開了分享面板，沒有選就收起。
  cancelled,

  /// 存進了「下载」資料夾（Mac）：[DownloadOutcome.path] 是存出來的檔案。
  saved,
}

class DownloadOutcome {
  const DownloadOutcome(this.done, [this.path]);

  final DownloadDone done;

  /// 存出來的檔案（[DownloadDone.saved] 才有）。
  final String? path;
}

/// 下載失敗的原因（給使用者看的簡體中文，接在「下载失败：」後面）。
class DownloadError implements Exception {
  const DownloadError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 平台做的那一步：測試換成假的（`platform/file_download.dart` 的 `debugFileDownloader`）。
abstract interface class FileDownloader {
  /// 把 [url]（不帶憑據也讀得到的下載網址）存成 [name]；[mime] 是檔案的類型，[origin] 是按鈕在畫面上的位置（iPad 的分享
  /// 面板從這裡指出來）。[transport] 是那台伺服器的連線層（必填：漏給時不能退回用網址直連）；原生版經它讀，網頁版交給
  /// 瀏覽器，不用它。
  Future<DownloadOutcome> download(
    Uri url, {
    required String name,
    String? mime,
    Rect? origin,
    required ServerTransport transport,
  });

  /// 存好之後提示裡那顆按鈕的字（Mac 是「在访达中显示」）；沒有這一步的平台是 null。
  String? get revealLabel;

  /// 在檔案管理員裡顯示存出來的檔案（Mac 的 Finder）。
  Future<void> reveal(String path);
}

final _windowsReservedName = RegExp(r'^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$', caseSensitive: false);

/// 存檔用的名稱：非 Windows 與網頁版僅拿掉路徑分隔、冒號與控制字元；Windows 另外過濾系統禁止字元、
/// 尾端句點與空白並避開保留裝置名；清完為空或 `.`/`..` 時叫 download。
String safeFileName(String name, {TargetPlatform? platform}) {
  final windows = platform != null
      ? platform == TargetPlatform.windows
      : (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows);
  final pattern = windows ? RegExp(r'[<>:"/\\|?*\x00-\x1f\x7f]') : RegExp(r'[/\\:\x00-\x1f\x7f]');
  var cleaned = name.replaceAll(pattern, '_').trim();
  if (windows) cleaned = cleaned.replaceFirst(RegExp(r'[. ]+$'), '');
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') return 'download';
  if (windows) {
    final dot = cleaned.indexOf('.');
    final stem = (dot < 0 ? cleaned : cleaned.substring(0, dot)).trimRight();
    if (_windowsReservedName.hasMatch(stem)) cleaned = '_$cleaned';
  }
  return cleaned;
}

/// 檔名重複時加編號，照 Finder「保留两者」的寫法：`报告.md` 第 2 份是 `报告 2.md`，沒有副檔名的 `Makefile 2`，
/// 點開頭的 `.env 2`（只看最後一個副檔名：`a.tar.gz` 是 `a.tar 2.gz`）。[number] 是 1 時照原名。
String numberedName(String name, int number) {
  if (number <= 1) return name;
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return '$name $number';
  return '${name.substring(0, dot)} $number${name.substring(dot)}';
}

/// 「下载失败：…」後面的原因。
String downloadFailure(Object error) => switch (error) {
  DownloadError(:final message) || ApiError(:final message) when message.isNotEmpty => message,
  // 連線層帶代碼的錯誤（指紋不符、要登入 Tailscale…）照第 6 節的文案，不併成連不上。
  TransportError(:final code, :final message) when code.isNotEmpty => message,
  http.ClientException() => const ApiError.unreachable().message,
  _ => '$error',
};
