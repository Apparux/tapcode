// 把檔案拖進會話畫面的位置與名稱（logic/drop_zone.dart）：取消區照網頁端 SessionView.tsx 的 overCancel（含邊線），範圍交給
// 原生那邊的格式，對話裡拖出來的圖的名稱與類型。
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/drop_zone.dart';

void main() {
  final zones = DropZones.of(const Rect.fromLTWH(300, 40, 900, 800), inset: 8, top: 8, height: 76);

  test('取消區在會話畫面上方：離邊 8、高 76', () {
    expect(zones.cancel, const Rect.fromLTWH(308, 48, 884, 76));
  });

  test('在會話畫面上是加入或取消；取消區含邊線；不在會話畫面上不收', () {
    expect(zones.phaseAt(const Offset(700, 500)), DropPhase.add);
    expect(zones.phaseAt(const Offset(700, 80)), DropPhase.cancel);
    expect(zones.phaseAt(const Offset(308, 48)), DropPhase.cancel);
    expect(zones.phaseAt(const Offset(1192, 124)), DropPhase.cancel);
    // 取消區外圍的 8：還是加入。
    expect(zones.phaseAt(const Offset(304, 80)), DropPhase.add);
    expect(zones.phaseAt(const Offset(700, 130)), DropPhase.add);
    // 會話欄、視窗外。
    expect(zones.phaseAt(const Offset(200, 500)), isNull);
    expect(zones.phaseAt(const Offset(700, 845)), isNull);
  });

  test('很窄時取消區的寬不是負的', () {
    expect(DropZones.of(const Rect.fromLTWH(0, 0, 10, 100), inset: 8, top: 8, height: 76).cancel.width, 0);
  });

  test('交給原生那邊的格式來回一樣；缺欄位是 null', () {
    expect(DropZones.fromMap(zones.toMap()), zones);
    expect(DropZones.fromMap({'x': 1}), isNull);
    expect(DropZones.fromMap(null), isNull);
  });

  group('對話裡拖出來的圖', () {
    Uint8List bytes(List<int> head) => Uint8List.fromList([...head, 0, 0, 0, 0, 0, 0, 0, 0]);

    test('照內容認類型；沒有路徑叫 image', () {
      expect(draggedImageFile(bytes([0x89, 0x50, 0x4e, 0x47])), (name: 'image.png', type: 'image/png'));
      expect(draggedImageFile(bytes([0xff, 0xd8, 0xff, 0xe0])), (name: 'image.jpg', type: 'image/jpeg'));
      expect(draggedImageFile(bytes('GIF89a'.codeUnits)), (name: 'image.gif', type: 'image/gif'));
      expect(draggedImageFile(bytes([...'RIFF'.codeUnits, 1, 2, 3, 4, ...'WEBP'.codeUnits])), (
        name: 'image.webp',
        type: 'image/webp',
      ));
      expect(draggedImageFile(Uint8List.fromList(utf8.encode('<?xml version="1.0"?>\n<svg width="2"/>'))), (
        name: 'image.svg',
        type: 'image/svg+xml',
      ));
    });

    test('有路徑時用檔名，副檔名照實際的內容；網址去掉查詢，data: 沒有檔名', () {
      final png = bytes([0x89, 0x50, 0x4e, 0x47]);
      expect(draggedImageFile(png, path: '/srv/web-app/out/chart.svg').name, 'chart.png');
      expect(draggedImageFile(png, path: 'docs/截图 1.png').name, '截图 1.png');
      expect(draggedImageFile(png, path: 'https://example.com/a/%E5%9B%BE.png?w=2#x').name, '图.png');
      expect(draggedImageFile(png, path: 'https://example.com/a/bad%E5.png').name, 'bad%E5.png');
      expect(draggedImageFile(png, path: 'data:image/png;base64,iVBORw0KGgo=').name, 'image.png');
      expect(draggedImageFile(png, path: r'C:\shots\Snap.PNG').name, 'Snap.png');
      expect(draggedImageFile(png, path: 'https://example.com/').name, 'image.png');
    });
  });
}
