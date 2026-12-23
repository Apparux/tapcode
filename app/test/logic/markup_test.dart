// 圖片標注的算法（logic/markup.dart）：案例與預期值照網頁端 web/src/markup.test.ts。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/markup.dart';

void main() {
  group('圖片標注', () {
    test('太大的圖縮進 iOS 的畫布上限，比例不變', () {
      expect(canvasSize(1170, 2532), (width: 1170, height: 2532));
      final big = canvasSize(8000, 6000);
      expect(big.width, 4096);
      expect(big.height, 3072);
      final wide = canvasSize(5000, 5000);
      expect(wide.width * wide.height, lessThanOrEqualTo(16000000));
    });

    test('等比例放進可用的範圍', () {
      expect(fitBox(1000, 500, 400, 400), (width: 400.0, height: 200.0));
      expect(fitBox(500, 1000, 400, 400), (width: 200.0, height: 400.0));
    });

    test('箭頭尖端在終點，兩翼對稱；太短沒有箭頭', () {
      final head = arrowHead(Offset.zero, const Offset(100, 0), 6)!;
      expect(head.$1, const Offset(100, 0));
      expect(head.$2.dx, closeTo(head.$3.dx, 1e-9));
      expect(head.$2.dy, closeTo(-head.$3.dy, 1e-9));
      expect(head.$2.dx, lessThan(100));
      expect(arrowHead(const Offset(5, 5), const Offset(5, 5), 6), isNull);
    });

    test('拖不到 4 像素的形狀當成誤觸，筆畫與文字不算', () {
      const color = '#ff3b30';
      expect(
        tiny(ShapeMark(tool: MarkTool.rect, color: color, width: 4, from: Offset.zero, to: const Offset(2, 2))),
        isTrue,
      );
      expect(
        tiny(ShapeMark(tool: MarkTool.arrow, color: color, width: 4, from: Offset.zero, to: const Offset(20, 0))),
        isFalse,
      );
      expect(tiny(PenMark(color: color, width: 4, points: [const Offset(1, 1)])), isFalse);
    });

    test('淺色字描深色邊、深色字描淺色邊', () {
      // 網頁端寫 rgb(0 0 0 / 0.78)、rgb(255 255 255 / 0.92)，這裡是同樣的 ARGB。
      expect(outlineFor('#ffd60a'), 0xc7000000);
      expect(outlineFor('#ff3b30'), 0xebffffff);
      expect(outlineFor('#1c1c1e'), 0xebffffff);
    });

    test('存檔名去掉上傳的隨機標記', () {
      expect(markedName('image-1a2b3c.png', false), 'image-标注.png');
      expect(markedName('截图-9f8e7d6c5b4a.jpeg', true), '截图-标注.jpg');
      expect(markedName('image-标注-abcdef.png', false), 'image-标注.png');
    });
  });

  test('線條粗細、文字大小跟著圖的大小走；JPEG 照原本的格式存', () {
    expect(strokeWidth(1170, 2532), 12);
    expect(strokeWidth(200, 100), 3);
    expect(textSize(1170, 2532), 53);
    expect(textSize(200, 100), 16);
    expect(isJpegName('IMG_0001-1a2b3c.JPG'), isTrue);
    expect(isJpegName('shot.jpeg'), isTrue);
    expect(isJpegName('shot.png'), isFalse);
    expect(argbOf('#0a84ff'), 0xff0a84ff);
  });
}
