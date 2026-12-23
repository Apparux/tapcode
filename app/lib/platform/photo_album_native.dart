// 原生平台的圖片保存與分享實作（由 `photo_album.dart` 條件匯入）：
// - iOS、Android：經 `tap-code/photo-album` 通道寫入系統相簿。
// - macOS、Windows、Linux：以隱藏暫存檔寫入「下载」資料夾後原子改名，同名檔案依 Finder 規則加編號。
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart' show PlatformException;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../logic/file_download.dart' show DownloadError, numberedName;
import 'photo_album.dart' show photoAlbumChannel;

var _serial = 0;
String _unique() => '${DateTime.now().microsecondsSinceEpoch}-${_serial++}';

const _shareFolder = 'tap-code-image-shares';

Future<void> platformSaveImage(
  Uint8List bytes, {
  required String fileName,
  required String mime,
  Future<String?> Function()? downloadsPathOverride,
}) async {
  if (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android) {
    try {
      final ok = await photoAlbumChannel.invokeMethod<bool>('saveImage', <String, Object>{
        'bytes': bytes,
        'name': fileName,
        'mime': mime,
      });
      if (ok != true) throw const DownloadError('无法保存图片到系统相册');
      return;
    } on PlatformException catch (error) {
      final message = error.message?.trim() ?? '';
      throw DownloadError(message.isNotEmpty ? message : '无法保存图片到系统相册');
    }
  }

  final String? folderPath;
  try {
    folderPath = downloadsPathOverride != null
        ? await downloadsPathOverride()
        : (await getDownloadsDirectory())?.path;
  } on Object {
    throw const DownloadError('找不到「下载」文件夹');
  }
  if (folderPath == null || folderPath.isEmpty) {
    throw const DownloadError('找不到「下载」文件夹');
  }
  final folder = Directory(folderPath);
  final partial = File('${folder.path}/.$fileName.${_unique()}.download');
  try {
    await folder.create(recursive: true);
    await partial.writeAsBytes(bytes, flush: true);
    final target = await _claim(folder, fileName);
    try {
      await partial.rename(target.path);
    } on FileSystemException {
      await _remove(target);
      rethrow;
    }
  } on FileSystemException catch (error) {
    await _remove(partial);
    final reason = error.osError?.message ?? error.message;
    throw DownloadError(reason.isEmpty ? '无法写入图片文件' : '无法写入图片文件（$reason）');
  } catch (_) {
    await _remove(partial);
    rethrow;
  }
}

Future<void> platformShareImage(
  Uint8List bytes, {
  required String fileName,
  required String mime,
  Rect? origin,
}) async {
  final root = Directory('${(await getTemporaryDirectory()).path}/$_shareFolder');
  final folder = await Directory('${root.path}/${_unique()}').create(recursive: true);
  try {
    final target = File('${folder.path}/$fileName');
    await target.writeAsBytes(bytes, flush: true);
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(target.path, name: fileName, mimeType: mime)],
        sharePositionOrigin: origin,
      ),
    );
  } finally {
    await _remove(folder);
  }
}

Future<File> _claim(Directory folder, String name) async {
  for (var number = 1; number < 10000; number += 1) {
    final candidate = File('${folder.path}/${numberedName(name, number)}');
    if (await FileSystemEntity.type(candidate.path, followLinks: false) != FileSystemEntityType.notFound) continue;
    try {
      await candidate.create(exclusive: true);
      return candidate;
    } on FileSystemException {
      if (await FileSystemEntity.type(candidate.path, followLinks: false) == FileSystemEntityType.notFound) rethrow;
    }
  }
  throw const DownloadError('「下载」文件夹中同名文件过多');
}

Future<void> _remove(FileSystemEntity entry) async {
  try {
    await entry.delete(recursive: true);
  } on FileSystemException {
    // 檔案已不存在。
  }
}
