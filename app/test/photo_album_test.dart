// 跨平台相簿／磁碟圖片保存（platform/photo_album.dart）：
// - iOS 與 Android 走 `tap-code/photo-album` 原生通道，且遇到 SVG 自動先光柵化為清晰 PNG（副檔名轉 `.png`）。
// - macOS 與 Windows 桌面版原子寫入「下载」資料夾，同名檔案自動編號。
// - 依魔術數字自動補齊缺失的圖片副檔名（如 Markdown alt「截图」補為 `截图.png`）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/platform/photo_album.dart';

Uint8List _pngBytes() => File('test/fixtures/normal.png').readAsBytesSync();

final _svgBytes = Uint8List.fromList(
  utf8.encode(
    '<svg xmlns="http://www.w3.org/2000/svg" width="160" height="100" viewBox="0 0 160 100">'
    '<rect x="10" y="10" width="140" height="80" rx="8" fill="#5b5bd6"/></svg>',
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    debugSaveImageOverride = null;
    debugShareImageOverride = null;
    debugPhotoDownloadsPath = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      photoAlbumChannel,
      null,
    );
  });

  test('各平台保存目標與按鈕文案分流正確，無副檔名標籤依魔術數字補齊副檔名', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(savesToPhotoAlbum, isTrue);
    expect(canShareImage, isTrue);
    expect(saveImageActionLabel, '保存到相册');
    expect(savedImageActionLabel, '已保存到相册');

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(savesToPhotoAlbum, isTrue);
    expect(saveImageActionLabel, '保存到相册');

    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    expect(savesToPhotoAlbum, isFalse);
    expect(canShareImage, isFalse);
    expect(saveImageActionLabel, '保存');
    expect(savedImageActionLabel, '已保存');

    final png = _pngBytes();
    expect(resolveImageNameAndMime(png, '架构截图'), (fileName: '架构截图.png', mime: 'image/png'));
    expect(resolveImageNameAndMime(png, '图片'), (fileName: '图片.png', mime: 'image/png'));
    expect(
      resolveImageNameAndMime(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]), '照片'),
      (fileName: '照片.jpg', mime: 'image/jpeg'),
    );
  });

  testWidgets('Android 與 iOS 保存點陣圖直通原生相簿通道，保存 SVG 自動光柵化為 PNG', (tester) async {
    final calls = <Map<Object?, Object?>>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      photoAlbumChannel,
      (call) async {
        expect(call.method, 'saveImage');
        calls.add(call.arguments as Map<Object?, Object?>);
        return true;
      },
    );

    try {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final png = _pngBytes();
      await tester.runAsync(() => saveImageToAlbumOrDisk(png, fileName: 'shot.png'));
      expect(calls, hasLength(1));
      expect(calls.single['name'], 'shot.png');
      expect(calls.single['mime'], 'image/png');
      expect(calls.single['bytes'], png);

      calls.clear();
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await tester.runAsync(() => saveImageToAlbumOrDisk(_svgBytes, fileName: 'chart.svg'));
      expect(calls, hasLength(1));
      expect(calls.single['name'], 'chart.png');
      expect(calls.single['mime'], 'image/png');
      final rasterized = calls.single['bytes']! as Uint8List;
      // PNG 檔頭：\x89PNG
      expect(rasterized.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);
      expect(rasterized.length, greaterThan(100));
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('桌面平台原子寫入下載資料夾，同名檔案自動加編號', () async {
    final tempDir = await Directory.systemTemp.createTemp('tap-photo-downloads-');
    addTearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    debugPhotoDownloadsPath = () async => tempDir.path;

    final png = _pngBytes();
    await saveImageToAlbumOrDisk(png, fileName: 'diagram.png');
    await saveImageToAlbumOrDisk(png, fileName: 'diagram.png');

    final first = File('${tempDir.path}/diagram.png');
    final second = File('${tempDir.path}/diagram 2.png');
    expect(await first.exists(), isTrue);
    expect(await second.exists(), isTrue);
    expect(await first.readAsBytes(), png);
    expect(await second.readAsBytes(), png);
  });
}
