// 接縫對齊實體像素（ui/pixel_seam.dart）：粗細取整數個實體像素、位置對齊格線、版面不變、有旋轉時照原本的畫。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/pixel_seam.dart';
import 'package:tap_code/ui/ui_scale.dart';

const _seam = Color(0xff30363d);

/// 一條接縫換算回實體像素：上下（或左右）的邊、粗細。
({double start, double end}) _device(Rect rect, Matrix4 transform, double ratio, {required bool vertical}) {
  final m = transform.storage;
  return vertical
      ? (start: (m[0] * rect.left + m[12]) * ratio, end: (m[0] * rect.right + m[12]) * ratio)
      : (start: (m[5] * rect.top + m[13]) * ratio, end: (m[5] * rect.bottom + m[13]) * ratio);
}

void main() {
  test('電腦版放大 14/13 後，1、1.25、1.5、2、3 倍螢幕上的底邊接縫：整數個實體像素、對齊格線', () {
    const size = Size(600, 46 * desktopPx);
    final transform = Matrix4.identity()
      ..translateByDouble(272 * 14 / 13, 0.4, 0, 1)
      ..scaleByDouble(14 / 13, 14 / 13, 1, 1);
    final border = Border(
      bottom: BorderSide(color: _seam, width: desktopPx),
    );
    for (final (ratio, pixels) in [(1.0, 1), (1.25, 1), (1.5, 1), (2.0, 2), (3.0, 3)]) {
      final rects = RenderPixelSeams.seamRects(size, transform, ratio, border);
      expect(rects, hasLength(1));
      final edge = _device(rects.single.$2, transform, ratio, vertical: false);
      expect(edge.start, closeTo(edge.start.roundToDouble(), 1e-6), reason: '$ratio 倍：上緣在格線上');
      expect(edge.end, closeTo(edge.end.roundToDouble(), 1e-6), reason: '$ratio 倍：下緣在格線上');
      expect(edge.end - edge.start, closeTo(pixels.toDouble(), 1e-6), reason: '$ratio 倍：$pixels 個實體像素');
      // 下緣是元件底邊往上取整的那條格線（線不超出元件）。
      final bottom = (transform.storage[5] * size.height + transform.storage[13]) * ratio;
      expect(edge.end, closeTo(bottom.floorToDouble(), 1e-6));
    }
  });

  test('右緣接縫照橫向的縮放算；粗一點的線照比例、無條件捨去', () {
    const size = Size(272, 800);
    final transform = Matrix4.identity()..scaleByDouble(14 / 13, 14 / 13, 1, 1);
    final rects = RenderPixelSeams.seamRects(
      size,
      transform,
      1.25,
      const Border(right: BorderSide(color: _seam, width: 2)),
    );
    final edge = _device(rects.single.$2, transform, 1.25, vertical: true);
    // 2 × 14/13 × 1.25 = 2.69：2 個實體像素。
    expect(edge.end - edge.start, closeTo(2, 1e-6));
    expect(edge.end, closeTo((272 * 14 / 13 * 1.25).floorToDouble(), 1e-6));
  });

  test('元件的邊落在像素中間時，子元件的繪製裁在線的外緣，只裁有接縫的那一邊；落在格線上時不裁', () {
    const size = Size(600, 46 * desktopPx);
    final transform = Matrix4.identity()..scaleByDouble(14 / 13, 14 / 13, 1, 1);
    final border = Border(
      bottom: BorderSide(color: _seam, width: desktopPx),
    );
    // 1.25 倍：底邊在 57.5 個實體像素，線畫在 56–57，裁到 57。
    final clip = RenderPixelSeams.clipRect(size, transform, 1.25, border)!;
    expect(_device(clip, transform, 1.25, vertical: false).end, closeTo(57, 1e-6));
    expect(clip.top, Rect.largest.top);
    expect(clip.left, Rect.largest.left);
    expect(clip.right, Rect.largest.right);
    final seam = _device(
      RenderPixelSeams.seamRects(size, transform, 1.25, border).single.$2,
      transform,
      1.25,
      vertical: false,
    );
    expect(seam.start, closeTo(56, 1e-6));
    expect(seam.end, closeTo(57, 1e-6));
    // 1.5、2 倍：底邊在 69、92，正好在格線上。
    expect(RenderPixelSeams.clipRect(size, transform, 1.5, border), isNull);
    expect(RenderPixelSeams.clipRect(size, transform, 2, border), isNull);
  });

  test('有旋轉時照原本的邏輯座標畫；透明或寬 0 的邊不畫', () {
    final rotated = Matrix4.rotationZ(0.1);
    final rects = RenderPixelSeams.seamRects(
      const Size(100, 40),
      rotated,
      2,
      const Border(
        bottom: BorderSide(color: _seam),
        top: BorderSide(color: Color(0x00000000)),
        left: BorderSide(color: _seam, width: 0),
      ),
    );
    expect(rects, hasLength(1));
    expect(rects.single.$2, const Rect.fromLTWH(0, 39, 100, 1));
  });

  testWidgets('透明的佔位讓版面照舊：子元件的位置與原本畫框時相同', (tester) async {
    const border = Border(
      bottom: BorderSide(color: _seam),
      right: BorderSide(color: _seam, width: 2),
    );
    const key = ValueKey('child');
    Future<Offset> childOffset(Widget Function(Widget child) wrap) async {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Align(
            alignment: Alignment.topLeft,
            child: wrap(const SizedBox(key: key, width: 50, height: 20)),
          ),
        ),
      );
      return tester.getBottomRight(find.byKey(key));
    }

    final original = await childOffset(
      (child) => Container(
        padding: const EdgeInsets.all(3),
        decoration: const BoxDecoration(border: border),
        child: child,
      ),
    );
    final seamed = await childOffset(
      (child) => PixelSeams(
        border: border,
        child: Container(
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(border: PixelSeams.placeholder(border)),
          child: child,
        ),
      ),
    );
    expect(seamed, original);
    expect(
      find.byType(PixelSeams),
      paints
        ..rect(color: _seam)
        ..rect(color: _seam),
    );
    expect(find.byType(PixelSeams), isNot(paints..clipRect()));

    // 1.25 倍螢幕：高 27 是 33.75 個實體像素，底邊落在像素中間，先裁再畫線。
    tester.view.devicePixelRatio = 1.25;
    addTearDown(tester.view.resetDevicePixelRatio);
    await childOffset(
      (child) => PixelSeams(
        border: border,
        child: Container(
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(border: PixelSeams.placeholder(border)),
          child: child,
        ),
      ),
    );
    expect(
      find.byType(PixelSeams),
      paints
        ..clipRect()
        ..rect(color: _seam)
        ..rect(color: _seam),
    );
  });
}
