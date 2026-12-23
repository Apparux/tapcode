// 看圖檢視器的「保存到相册／保存」與「分享」跨平台入口：
// - iOS、Android 原生版（[savesToPhotoAlbum] 為 true）：寫入系統相簿（`tap-code/photo-album` 通道）；遇到 SVG 自動先光柵化為高解析度
//   PNG，確保系統「照片」與相簿皆可收下。
// - macOS、Windows、Linux 桌面版：原子寫入系統「下载」資料夾，同名自動依序編號。
// - 網頁版：以 Blob 觸發瀏覽器原生 `<a download>` 下載。
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_svg/flutter_svg.dart';

import '../logic/file_download.dart' show DownloadError, safeFileName;
import '../ui/image_size.dart' show isSvg, svgNaturalSize;
import 'photo_album_native.dart' if (dart.library.js_interop) 'photo_album_web.dart' as impl;

/// 原生相簿通道名稱（供單元測試掛載模擬處理器）。
const photoAlbumChannel = MethodChannel('tap-code/photo-album');

/// 測試替換保存動作；為 null 時走真實平台實作。
@visibleForTesting
Future<void> Function(Uint8List bytes, {required String fileName})? debugSaveImageOverride;

/// 測試替換分享動作；為 null 時走真實平台實作。
@visibleForTesting
Future<void> Function(Uint8List bytes, {required String fileName, ui.Rect? origin})? debugShareImageOverride;

/// 測試替換桌面「下载」資料夾路徑；為 null 時由 `path_provider` 取得。
@visibleForTesting
Future<String?> Function()? debugPhotoDownloadsPath;

/// 當前平台是否直接寫入系統相簿（iOS 與 Android 原生版為 true；桌面與網頁版寫入下載目錄）。
bool get savesToPhotoAlbum =>
    !kIsWeb && (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android);

/// 當前平台是否在看圖底部提供系統「分享」按鈕（iOS 與 Android 原生版）。
bool get canShareImage => savesToPhotoAlbum;

/// 看圖底部保存按鈕的文案。
String get saveImageActionLabel => savesToPhotoAlbum ? '保存到相册' : '保存';

/// 看圖底部保存完成後的文案。
String get savedImageActionLabel => savesToPhotoAlbum ? '已保存到相册' : '已保存';

/// 依位元組魔術數字與原始名稱決定安全的存檔檔名與 MIME 類型。
({String fileName, String mime}) resolveImageNameAndMime(
  Uint8List bytes,
  String fileName, {
  TargetPlatform? platform,
}) {
  final detected = _detectFormat(bytes, fileName);
  final trimmed = fileName.trim();
  final rawBase = trimmed.isEmpty || trimmed == '图片' ? (trimmed.isEmpty ? 'image' : trimmed) : trimmed;
  var cleaned = safeFileName(rawBase, platform: platform);
  if (cleaned == 'download') cleaned = 'image';
  final lower = cleaned.toLowerCase();
  final hasMatchingExt = detected.extensions.any((ext) => lower.endsWith('.$ext'));
  if (!hasMatchingExt) {
    cleaned = '$cleaned.${detected.extensions.first}';
  }
  return (fileName: cleaned, mime: detected.mime);
}

({String mime, List<String> extensions}) _detectFormat(Uint8List bytes, String fileName) {
  if (isSvg(bytes)) return (mime: 'image/svg+xml', extensions: const ['svg']);
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    return (mime: 'image/png', extensions: const ['png']);
  }
  if (bytes.length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
    return (mime: 'image/jpeg', extensions: const ['jpg', 'jpeg']);
  }
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38) {
    return (mime: 'image/gif', extensions: const ['gif']);
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return (mime: 'image/webp', extensions: const ['webp']);
  }
  final dot = fileName.lastIndexOf('.');
  final ext = dot >= 0 ? fileName.substring(dot + 1).toLowerCase() : '';
  return switch (ext) {
    'jpg' || 'jpeg' => (mime: 'image/jpeg', extensions: const ['jpg', 'jpeg']),
    'gif' => (mime: 'image/gif', extensions: const ['gif']),
    'webp' => (mime: 'image/webp', extensions: const ['webp']),
    'svg' => (mime: 'image/svg+xml', extensions: const ['svg']),
    _ => (mime: 'image/png', extensions: const ['png']),
  };
}

/// 將 SVG 向量圖光柵化為清晰 PNG（預設 3 倍解析度、長邊上限 [maxSide] 像素），供系統相簿與原生分享使用。
Future<Uint8List> rasterizeSvgToPng(
  Uint8List svgBytes, {
  int maxSide = 2048,
  double scale = 3.0,
}) async {
  final info = await vg.loadPicture(SvgBytesLoader(svgBytes), null);
  try {
    final natural = svgNaturalSize(svgBytes);
    final baseW = natural.width > 0 ? natural.width : (info.size.width > 0 ? info.size.width : 300.0);
    final baseH = natural.height > 0 ? natural.height : (info.size.height > 0 ? info.size.height : 150.0);
    final picW = info.size.width > 0 ? info.size.width : baseW;
    final picH = info.size.height > 0 ? info.size.height : baseH;
    final longest = math.max(baseW, baseH);
    final effectiveScale = math.min(scale, maxSide / longest);
    final targetW = math.max(1, (baseW * effectiveScale).round());
    final targetH = math.max(1, (baseH * effectiveScale).round());

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.scale(targetW / picW, targetH / picH);
    canvas.drawPicture(info.picture);
    final scaled = recorder.endRecording();
    try {
      final image = await scaled.toImage(targetW, targetH);
      try {
        final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
        if (byteData == null) throw const DownloadError('无法将矢量图转换为图片');
        return byteData.buffer.asUint8List(byteData.offsetInBytes, byteData.lengthInBytes);
      } finally {
        image.dispose();
      }
    } finally {
      scaled.dispose();
    }
  } finally {
    info.picture.dispose();
  }
}

/// 準備寫入相簿或磁碟的位元組與檔名；當 [rasterizeSvg] 為 true 且內容為 SVG 時自動轉為 PNG 並改用 `.png` 副檔名。
Future<({Uint8List bytes, String fileName, String mime})> prepareImageForSave(
  Uint8List bytes, {
  required String fileName,
  required bool rasterizeSvg,
  TargetPlatform? platform,
}) async {
  if (bytes.isEmpty) throw const DownloadError('图片内容为空');
  if (rasterizeSvg && isSvg(bytes)) {
    final png = await rasterizeSvgToPng(bytes);
    final stripped = fileName.trim().replaceFirst(RegExp(r'\.svg$', caseSensitive: false), '');
    final baseName = stripped.isEmpty ? 'image.png' : '$stripped.png';
    final resolved = resolveImageNameAndMime(png, baseName, platform: platform);
    return (bytes: png, fileName: resolved.fileName, mime: 'image/png');
  }
  final resolved = resolveImageNameAndMime(bytes, fileName, platform: platform);
  return (bytes: bytes, fileName: resolved.fileName, mime: resolved.mime);
}

/// 將圖片寫入系統相簿（iOS／Android）或下載到磁碟（桌面／網頁）。
Future<void> saveImageToAlbumOrDisk(Uint8List bytes, {required String fileName}) async {
  final override = debugSaveImageOverride;
  if (override != null) return override(bytes, fileName: fileName);
  final prepared = await prepareImageForSave(
    bytes,
    fileName: fileName,
    rasterizeSvg: savesToPhotoAlbum,
  );
  await impl.platformSaveImage(
    prepared.bytes,
    fileName: prepared.fileName,
    mime: prepared.mime,
    downloadsPathOverride: debugPhotoDownloadsPath,
  );
}

/// 透過系統分享面板分享圖片（iOS／Android）；SVG 先轉為 PNG 以便各通訊與相簿應用直接收下。
Future<void> shareImageBytes(Uint8List bytes, {required String fileName, ui.Rect? origin}) async {
  final override = debugShareImageOverride;
  if (override != null) return override(bytes, fileName: fileName, origin: origin);
  final prepared = await prepareImageForSave(
    bytes,
    fileName: fileName,
    rasterizeSvg: isSvg(bytes),
  );
  await impl.platformShareImage(
    prepared.bytes,
    fileName: prepared.fileName,
    mime: prepared.mime,
    origin: origin,
  );
}
