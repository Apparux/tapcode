// 像素圖（lib/ui/pixel_art.dart、ui/icon.dart 的 MascotView）：照 SVG 的方塊不反鋸齒地畫，方塊之間沒有縫（網頁端 SVG 的
// shape-rendering="crispEdges"）。以前用 flutter_svg，每個方塊各自反鋸齒，邊落在像素中間時接縫透出底色，首頁的問候、
// 輸入卡的寵物、浮水印都看得到淡淡的線。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/pixel_art.dart';

PixelArt _art(String name) => PixelArt.parse(File('assets/mascots/$name.svg').readAsStringSync());

const _white = Color(0xffffffff);

void main() {
  test('官方蜜蜂保留半透明翅膀與未提供姿勢的原圖', () {
    final bee = _art('antigravity-step');
    expect(bee.size, const Size(32, 20));
    expect(bee.shapes.any((shape) => shape.color.a > 0 && shape.color.a < 1), isTrue);
    for (final pose in MascotPose.values) {
      final asset = MascotView.assetOf(Mascot.antigravity, pose);
      expect(File(asset).existsSync(), isTrue);
    }
    expect(MascotView.assetOf(Mascot.antigravity, MascotPose.rest), Mascot.antigravity.asset);
    final rgba = PixelArt.parse('<svg viewBox="0 0 1 1"><rect width="1" height="1" fill="#123456b8"/></svg>');
    expect(rgba.shapes.single.color, const Color(0xb8123456));
  });

  test('小螃蟹：viewBox 16×10，外層 <g> 的顏色傳給裡面的方塊', () {
    final crab = _art('crab');
    expect(crab.size, const Size(16, 10));
    expect(crab.shapes, hasLength(10));
    expect(crab.shapes.first.rect, const Rect.fromLTWH(2, 0, 12, 2));
    expect(crab.shapes.map((shape) => shape.color).toSet(), {const Color(0xffd97757)});
  });

  test('Codex：每一列自己的顏色（相鄰的方塊顏色不同）', () {
    final codex = _art('codex');
    expect(codex.shapes, hasLength(9));
    expect(codex.shapes.map((shape) => shape.color).toSet(), hasLength(5));
  });

  test('Tap-Code 的像素圖示：路徑（M、h、v、H、V、z）圍出四角各挖掉兩階的底，上面是 > 與游標', () {
    final icon = _art('tap-code');
    expect(icon.size, const Size(22, 22));
    final base = icon.shapes.first.path!;
    expect(base.contains(const Offset(11, 11)), isTrue);
    expect(base.contains(const Offset(0.5, 0.5)), isFalse);
    expect(base.contains(const Offset(0.5, 3)), isFalse);
    expect(base.contains(const Offset(1.5, 3)), isTrue);
    expect(base.contains(const Offset(21.5, 11)), isTrue);
    expect(icon.shapes.skip(1).every((shape) => shape.rect != null), isTrue);
  });

  test('assets/mascots/ 的每一張都讀得出來（跟網頁端 web/public/mascots/ 同一份）', () {
    final files = Directory('assets/mascots').listSync().whereType<File>().where((file) => file.path.endsWith('.svg'));
    expect(files, isNotEmpty);
    for (final file in files) {
      final art = PixelArt.parse(file.readAsStringSync());
      expect(art.size.isEmpty, isFalse, reason: file.path);
      expect(art.shapes, isNotEmpty, reason: file.path);
    }
  });

  for (final ratio in [1.0, 3.0]) {
    testWidgets('放在半個像素上、縮放成不整的大小：每個像素不是底色就是圖裡的顏色，沒有接縫（$ratio 倍）', (tester) async {
      tester.view.physicalSize = Size(80 * ratio, 50 * ratio);
      tester.view.devicePixelRatio = ratio;
      addTearDown(tester.view.reset);
      await tester.runAsync(() => loadPixelArt(rootBundle, Mascot.codex.asset));
      final key = GlobalKey();
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: ColoredBox(
            color: _white,
            child: Stack(
              children: [
                Positioned(
                  left: 3.37,
                  top: 5.61,
                  child: RepaintBoundary(
                    key: key,
                    child: const ColoredBox(
                      color: _white,
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(0.29, 0.43, 0.31, 0.17),
                        child: MascotView(Mascot.codex, width: 37.3, height: 23.31),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
      final (data, width, height) = (await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: ratio);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        final size = (bytes!, image.width, image.height);
        image.dispose();
        return size;
      }))!;
      final allowed = {_white, for (final shape in _art('codex').shapes) shape.color};
      final seen = <Color>{};
      // 最外一圈是白底自己的邊（落在像素中間，照常反鋸齒成半透明），不算。
      for (var y = 1; y < height - 1; y++) {
        for (var x = 1; x < width - 1; x++) {
          final index = (y * width + x) * 4;
          seen.add(
            Color.fromARGB(
              data.getUint8(index + 3),
              data.getUint8(index),
              data.getUint8(index + 1),
              data.getUint8(index + 2),
            ),
          );
        }
      }
      // 畫出來了（五種顏色都在），而且沒有反鋸齒混出來的中間色。
      expect(seen.difference(allowed), isEmpty);
      expect(seen, allowed);
    });
  }

  testWidgets('換姿勢時新的那張還沒讀好，先畫上一張（不閃一下空白）', (tester) async {
    clearPixelArts();
    await tester.runAsync(() => loadPixelArt(rootBundle, Mascot.crab.asset));
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: MascotView(Mascot.crab, width: 32, height: 20)),
      ),
    );
    final paint = find.descendant(of: find.byType(MascotView), matching: find.byType(CustomPaint));
    expect(paint, findsOneWidget);
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: MascotView(Mascot.crab, pose: MascotPose.step, width: 32, height: 20)),
      ),
    );
    // 「step」那張可能還在讀：照樣畫著一張。
    expect(paint, findsOneWidget);
    await tester.runAsync(() => loadPixelArt(rootBundle, MascotView.assetOf(Mascot.crab, MascotPose.step)));
    await tester.pump();
    final painter = tester.widget<CustomPaint>(paint).painter! as PixelArtPainter;
    expect(identical(painter.art, pixelArtOf(MascotView.assetOf(Mascot.crab, MascotPose.step))), isTrue);
  });
}
