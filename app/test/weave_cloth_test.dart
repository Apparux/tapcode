import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team_weave.dart';
import 'package:tap_code/ui/weave/yarn_bolt.dart';
import 'package:tap_code/ui/weave/yarn_cloth.dart';

import 'weave_sample.dart';

Map<String, WeaveMotif> motifs() => {
  for (final name in {for (final p in weaveMotifPoses.values) ...p})
    name: WeaveMotif.parse(File('assets/mascots/$name.svg').readAsStringSync())!,
};

void main() {
  final shots = Platform.environment['WEAVE_SHOTS'];

  Future<YarnBolt<WeaveGrid>> bolt(
    WidgetTester tester,
    WeaveMetrics metrics, {
    bool dark = false,
    String? detail,
  }) async {
    final layout = layoutWeave(weaveSampleInput(), metrics, detailKey: detail, detailHeight: detail == null ? 0 : 130);
    final grid = weaveCloth(layout, WeaveDyes(dark: dark, brand: 0x5E56DE), motifs: motifs());
    final result = await tester.runAsync(() => YarnBolt.weave(grid));
    expect(result, isNotNull, reason: '測試環境要載得到著色器');
    addTearDown(result!.dispose);
    return result;
  }

  final key = GlobalKey();

  Future<ByteData> pump(WidgetTester tester, Widget cloth, Size size, String name) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = size * 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: MediaQueryData(devicePixelRatio: 2, size: size),
          child: RepaintBoundary(
            key: key,
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(height: size.height, child: cloth),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 50));
    final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    return (await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 2);
      if (shots != null) {
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        File('$shots/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
      }
      final raw = await image.toByteData();
      image.dispose();
      return raw!;
    }))!;
  }

  int pixel(ByteData d, Size size, double x, double y) =>
      d.getUint32(((y * 2).round() * (size.width * 2).round() + (x * 2).round()) * 4);

  for (final dark in [false, true]) {
    testWidgets('織出來的布${dark ? '（深色）' : '（淺色）'}', (tester) async {
      final b = await bolt(tester, const WeaveMetrics(width: 450), dark: dark);
      final size = Size(450, b.layout.height.ceilToDouble());
      final data = await pump(
        tester,
        YarnCloth(bolt: b, viewport: ValueNotifier((0, size.height))),
        size,
        'cloth-${dark ? 'dark' : 'light'}',
      );
      // 布邊、織紋與底布的顏色不同，而且都不透明
      final selvage = pixel(data, size, 14, 200), cloth = pixel(data, size, 440, 200);
      expect(selvage & 0xFF, 255);
      expect(cloth & 0xFF, 255);
      expect(selvage, isNot(cloth));
    });
  }

  testWidgets('選取時其餘褪色，派工線浮起', (tester) async {
    final b = await bolt(tester, const WeaveMetrics(width: 450), detail: 'T36');
    final block = b.grid.blocks.firstWhere((v) => v.task.key == 'T36');
    final size = Size(450, b.layout.height.ceilToDouble());
    await pump(
      tester,
      YarnCloth(
        bolt: b,
        viewport: ValueNotifier((0, size.height)),
        keep: (block.left, block.top, block.right, block.bottom),
        fade: kAlwaysCompleteAnimation,
        selected: block.task,
        brand: const Color(0xFF5E56DE),
      ),
      size,
      'cloth-selected',
    );
  });

  testWidgets('手機的窄布', (tester) async {
    final b = await bolt(tester, const WeaveMetrics.compact());
    final size = Size(140, b.layout.height.ceilToDouble());
    await pump(tester, YarnCloth(bolt: b, viewport: ValueNotifier((0, size.height))), size, 'cloth-phone');
  });

  testWidgets('點織紋選到任務，點底布傳回 null；手指按著的地方變亮', (tester) async {
    final b = await bolt(tester, const WeaveMetrics(width: 450));
    final size = Size(450, b.layout.height.ceilToDouble());
    final taps = <String?>[];
    final cloth = YarnCloth(bolt: b, viewport: ValueNotifier((0, size.height)), onTap: (v) => taps.add(v?.task.key));
    final before = await pump(tester, cloth, size, 'cloth-plain');
    final block = b.grid.blocks.firstWhere((v) => v.task.key == 'T38');
    final at = Offset((block.left + block.right) / 2 * 3, (block.top + 8) * 3);
    await tester.tapAt(at);
    await tester.tapAt(const Offset(8, 60));
    expect(taps, ['T38', null]);

    final finger = await tester.startGesture(at);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final lit = await pump(tester, cloth, size, 'cloth-lit');
    int light(ByteData d) {
      var sum = 0;
      for (var dx = -20.0; dx < 20; dx += 1) {
        for (var dy = -10.0; dy < 10; dy += 1) {
          final p = pixel(d, size, at.dx + dx, at.dy + dy);
          sum += (p >> 24) + ((p >> 16) & 0xFF) + ((p >> 8) & 0xFF);
        }
      }
      return sum;
    }

    expect(light(lit), greaterThan(light(before) * 1.03));
    await finger.up();
    await tester.pumpAndSettle();
  });
}
