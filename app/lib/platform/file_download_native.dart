// 原生版的「下载」（見 file_download.dart）：下載網址的內容一段一段寫進檔案（不整份讀進記憶體）。
// - iOS（與其他手機）：寫進暫存資料夾裡自己的一格，打開系統的分享面板（share_plus；使用者可以「存储到文件」、傳給別的
//   App），面板收起後刪掉那一格；上次 App 被收掉時留下的，下一次下載時清掉。
// - macOS（與其他電腦）：寫進「下载」資料夾。先寫成點開頭的暫存名稱（Finder 不顯示，沒寫完的不會以正式檔名出現），寫完
//   照 Finder「保留两者」的寫法挑一個不重複的名稱（`报告 2.md`）改名過去。App 不用沙盒，不需另加權限；系統第一次會問能否
//   存取「下载」（原因寫在 Info.plist 的 NSDownloadsFolderUsageDescription），不允許時寫明到哪裡打開。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel, MissingPluginException;
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../api/api.dart' show ApiError;
import '../api/transport.dart' show ServerTransport, TransportError;
import '../logic/file_download.dart';

final FileDownloader platformDownloader = NativeDownloader();

/// Windows 原生檔案總管選取通道（由 runner 呼叫 SHOpenFolderAndSelectItems，不受逗號與空白切詞影響）。
@visibleForTesting
const windowsRevealChannel = MethodChannel('tap-code/file-reveal');

/// 將路徑轉為 Windows 反斜線格式供檔案總管使用。
@visibleForTesting
String windowsRevealPath(String path) => path.replaceAll('/', r'\');

/// Windows 退回呼叫 explorer.exe 時的參數：將 `/select,` 與路徑分開，讓含空白路徑只包住路徑本體。
@visibleForTesting
List<String> windowsExplorerArgs(String path) => ['/select,', windowsRevealPath(path)];

/// 分享用的暫存放在 App 暫存資料夾的這一格底下（每次下載一格）。
const _shareFolder = 'tap-code-downloads';

/// 暫存名稱的流水號：同一微秒開始的兩個下載也不會用到同一個暫存。
var _serial = 0;

String _unique() => '${DateTime.now().microsecondsSinceEpoch}-${_serial++}';

class NativeDownloader implements FileDownloader {
  NativeDownloader({
    @visibleForTesting this.sharing,
    @visibleForTesting Future<Directory?> Function()? downloads,
    @visibleForTesting Future<Directory> Function()? temporary,
    @visibleForTesting Future<ShareResult> Function(ShareParams params)? share,
    @visibleForTesting this._client,
    @visibleForTesting Future<void> Function(String path)? reveal,
  }) : _downloads = downloads ?? getDownloadsDirectory,
       _temporary = temporary ?? getTemporaryDirectory,
       _share = share ?? SharePlus.instance.share,
       _reveal = reveal ?? _openInFileManager;

  /// 打開分享面板（手機），不是存進「下载」；null 時照平台。
  final bool? sharing;
  final Future<Directory?> Function() _downloads;
  final Future<Directory> Function() _temporary;
  final Future<ShareResult> Function(ShareParams params) _share;

  /// 測試換成假的；沒給時用那台伺服器的連線層（[download] 的 transport）。
  final http.Client Function()? _client;
  final Future<void> Function(String path) _reveal;

  bool get _sharing =>
      sharing ?? (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android);

  @override
  String? get revealLabel {
    if (_sharing) return null;
    return switch (defaultTargetPlatform) {
      TargetPlatform.macOS => '在访达中显示',
      TargetPlatform.windows => '在资源管理器中显示',
      _ => null,
    };
  }

  @override
  Future<void> reveal(String path) => _reveal(path);

  static Future<void> _openInFileManager(String path) async {
    switch (defaultTargetPlatform) {
      case TargetPlatform.macOS:
        await Process.run('open', ['-R', path]);
      case TargetPlatform.windows:
        final winPath = windowsRevealPath(path);
        try {
          final ok = await windowsRevealChannel.invokeMethod<bool>('reveal', winPath);
          if (ok == true) return;
        } on MissingPluginException {
          // 測試環境或舊 runner 未掛載通道時，退回呼叫 explorer.exe。
        } catch (_) {}
        await Process.run('explorer', windowsExplorerArgs(path));
      default:
        return;
    }
  }

  @override
  Future<DownloadOutcome> download(
    Uri url, {
    required String name,
    String? mime,
    Rect? origin,
    required ServerTransport transport,
  }) {
    final file = safeFileName(name, platform: defaultTargetPlatform);
    final client = _client ?? transport.client;
    return _sharing ? _shareFile(url, file, mime, origin, client) : _saveFile(url, file, client);
  }

  Future<DownloadOutcome> _shareFile(
    Uri url,
    String name,
    String? mime,
    Rect? origin,
    http.Client Function() client,
  ) async {
    final root = Directory('${(await _temporary()).path}/$_shareFolder');
    await _sweep(root);
    final Directory folder;
    try {
      folder = await Directory('${root.path}/${_unique()}').create(recursive: true);
    } on FileSystemException catch (error) {
      throw _diskError(error, downloads: false);
    }
    try {
      final target = File('${folder.path}/$name');
      try {
        await _fetch(url, target, client);
      } on FileSystemException catch (error) {
        throw _diskError(error, downloads: false);
      }
      final result = await _share(
        ShareParams(
          files: [XFile(target.path, name: name, mimeType: mime)],
          sharePositionOrigin: origin,
        ),
      );
      return DownloadOutcome(
        result.status == ShareResultStatus.dismissed ? DownloadDone.cancelled : DownloadDone.shared,
      );
    } finally {
      // 面板收起時檔案已交出去（存到文件、傳給別的 App 都是複製一份）：刪掉這一格。
      await _remove(folder);
    }
  }

  /// 上次留下的暫存（分享到一半 App 被收掉）：一小時以前的格子刪掉。
  Future<void> _sweep(Directory root) async {
    try {
      if (!await root.exists()) return;
      final before = DateTime.now().subtract(const Duration(hours: 1));
      await for (final entry in root.list()) {
        if (entry is Directory && (await entry.stat()).modified.isBefore(before)) await _remove(entry);
      }
    } on FileSystemException {
      // 清不掉不影響這一次的下載。
    }
  }

  Future<void> _remove(FileSystemEntity entry) async {
    try {
      await entry.delete(recursive: true);
    } on FileSystemException {
      // 已經不在了。
    }
  }

  Future<DownloadOutcome> _saveFile(Uri url, String name, http.Client Function() client) async {
    final Directory? folder;
    try {
      folder = await _downloads();
    } on Object {
      throw const DownloadError('找不到「下载」文件夹');
    }
    if (folder == null) throw const DownloadError('找不到「下载」文件夹');
    final partial = File('${folder.path}/.$name.${_unique()}.download');
    try {
      await _fetch(url, partial, client);
      final target = await _claim(folder, name);
      try {
        await partial.rename(target.path);
      } on FileSystemException {
        await _remove(target);
        rethrow;
      }
      return DownloadOutcome(DownloadDone.saved, target.path);
    } on FileSystemException catch (error) {
      await _remove(partial);
      throw _diskError(error, downloads: true);
    } catch (_) {
      await _remove(partial);
      rethrow;
    }
  }

  /// 挑一個不重複的名稱並先佔住（建一個空檔，改名時蓋過它）：同時有兩個下載時不會拿到同一個名稱。
  Future<File> _claim(Directory folder, String name) async {
    for (var number = 1; number < 10000; number += 1) {
      final candidate = File('${folder.path}/${numberedName(name, number)}');
      if (await FileSystemEntity.type(candidate.path, followLinks: false) != FileSystemEntityType.notFound) continue;
      try {
        await candidate.create(exclusive: true);
        return candidate;
      } on FileSystemException {
        // 剛好被別人用掉：試下一個。
        if (await FileSystemEntity.type(candidate.path, followLinks: false) == FileSystemEntityType.notFound) rethrow;
      }
    }
    throw const DownloadError('「下载」文件夹中同名的文件过多');
  }

  /// 一段一段寫進 [target]：收到的長度跟 Content-Length 對不上（中途斷線）算失敗。
  Future<void> _fetch(Uri url, File target, http.Client Function() open) async {
    final client = open();
    try {
      final http.StreamedResponse response;
      try {
        response = await client.send(http.Request('GET', url)).timeout(const Duration(seconds: 30));
      } on TimeoutException {
        throw const DownloadError('连接超时');
      } on TransportError catch (error) {
        // 帶代碼的（指紋不符、要登入 Tailscale…）照第 6 節的文案，不併成連不上。
        throw DownloadError(error.code.isEmpty ? const ApiError.unreachable().message : error.message);
      } on http.ClientException {
        throw DownloadError(const ApiError.unreachable().message);
      } on SocketException {
        throw DownloadError(const ApiError.unreachable().message);
      }
      if (response.statusCode != 200) {
        // 後端的錯誤是一行純文字（「文件不存在」「预览链接不存在或已过期…」）。
        final text = await _head(response.stream);
        throw DownloadError(text.isNotEmpty ? text : '服务器返回 ${response.statusCode}');
      }
      final sink = target.openWrite();
      try {
        await sink.addStream(response.stream);
        await sink.close();
      } on Object catch (error) {
        try {
          await sink.close();
        } on Object {
          // 已經出錯的檔案：關不了照原本的錯誤報。
        }
        if (error is http.ClientException || error is SocketException) {
          throw const DownloadError('连接中断，文件未下载完成');
        }
        rethrow;
      }
      final expected = response.contentLength;
      if (expected != null && await target.length() != expected) {
        throw const DownloadError('连接中断，文件未下载完成');
      }
    } finally {
      client.close();
    }
  }

  /// 錯誤回應開頭的一段字（最多 1 KB）。
  static Future<String> _head(Stream<List<int>> body) async {
    final bytes = <int>[];
    try {
      await for (final chunk in body) {
        bytes.addAll(chunk);
        if (bytes.length >= 1024) break;
      }
    } on Object {
      // 讀不完照讀到的。
    }
    final text = utf8.decode(bytes.take(1024).toList(), allowMalformed: true).trim();
    // JSON 的錯誤（`{"error": …}`）取出原因。
    if (text.startsWith('{')) {
      try {
        final error = (jsonDecode(text) as Map)['error'];
        if (error is String) return error;
      } on Object {
        // 不是 JSON：照原字。
      }
    }
    return text.split('\n').first;
  }

  /// 寫不進去：沒有權限（Mac 上不允許存取「下载」或 Windows 拒絕存取）、空間不足，其他照系統的說明。
  static DownloadError _diskError(FileSystemException error, {required bool downloads}) {
    final code = error.osError?.errorCode;
    if (defaultTargetPlatform == TargetPlatform.windows) {
      if (code == 5) {
        return DownloadError(downloads ? '没有权限写入「下载」文件夹' : '没有权限写入临时文件夹');
      }
      if (code == 112) return const DownloadError('磁盘空间不足');
    } else {
      if (code == 1 || code == 13) {
        return DownloadError(downloads ? '没有权限写入「下载」文件夹，请在「系统设置 → 隐私与安全性 → 文件与文件夹」中允许' : '没有权限写入临时文件夹');
      }
      if (code == 28) return const DownloadError('磁盘空间不足');
    }
    final reason = error.osError?.message ?? error.message;
    return DownloadError(reason.isEmpty ? '无法写入文件' : '无法写入文件（$reason）');
  }
}
