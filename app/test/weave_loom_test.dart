// 布上方的織機（lib/ui/weave/loom.dart）：經線對得上布、什麼時候靜止、打緯，以及織機、線頭與布疊在一起的樣子。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team_weave.dart';
import 'package:tap_code/ui/weave/loom.dart';
import 'package:tap_code/ui/weave/rope.dart';
import 'package:tap_code/ui/weave/yarn_bolt.dart';
import 'package:tap_code/ui/weave/yarn_cloth.dart';

import 'weave_cloth_test.dart' show motifs;
import 'weave_sample.dart';

/// 只記下每一條線的兩端。
class _Lines implements Canvas {
  final List<Float32List> calls = [];

  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #drawRawPoints) calls.add(i.positionalArguments[1] as Float32List);
    return null;
  }
}

class _Beat extends ChangeNotifier {
  void hit() => notifyListeners();
}

void main() {
  final shots = Platform.environment['WEAVE_SHOTS'];
  final light = WeaveDyes(dark: false, brand: 0x5E56DE);

  Widget app(Widget child, {bool calm = false, Size size = const Size(800, 600)}) => Directionality(
    textDirection: TextDirection.ltr,
    child: MediaQuery(
      data: MediaQueryData(devicePixelRatio: 2, size: size, disableAnimations: calm),
      child: Align(alignment: Alignment.topLeft, child: child),
    ),
  );

  WeaveLayout layout([WeaveMetrics metrics = const WeaveMetrics(width: 450)]) =>
      layoutWeave(weaveSampleInput(), metrics);

  CustomPaint loomPaint(WidgetTester tester) =>
      tester.widget<CustomPaint>(find.descendant(of: find.byType(WeaveLoom), matching: find.byType(CustomPaint)));

  group('經線對得上布', () {
    for (final (name, metrics, zoom) in const [
      ('電腦', WeaveMetrics(width: 450), 1.0),
      ('電腦展開', WeaveMetrics(width: 450), 1.7),
      ('手機', WeaveMetrics.compact(), 1.0),
    ]) {
      testWidgets(name, (tester) async {
        final l = layout(metrics), thread = metrics.thread * zoom;
        await tester.pumpWidget(
          app(WeaveLoom(layout: l, dyes: light, height: 180, zoom: zoom, active: const {'a', 'c'})),
        );
        await tester.pump(const Duration(milliseconds: 700));
        expect(tester.getSize(find.byType(WeaveLoom)).width, closeTo(metrics.warps * thread, 1e-6));

        final canvas = _Lines();
        loomPaint(tester).painter!.paint(canvas, Size(metrics.warps * thread, 180));
        final feet = [
          for (final call in canvas.calls)
            for (var i = 0; i < call.length; i += 4)
              if (call[i + 3] == 180) call[i + 2],
        ]..sort();
        expect(feet, hasLength(metrics.warps), reason: '每條紗接到織口一次');
        for (var x = 0; x < metrics.warps; x++) {
          expect(feet[x], closeTo((x + 0.5) * thread, 0.01));
        }

        final g = LoomGeometry(l, zoom: zoom, height: 180);
        for (var i = 0; i < l.columns.length; i++) {
          final (from, to) = l.warpRange(i);
          expect(g.span(i), (from * thread, to * thread));
        }
        // 同色的合成一次：布邊與本色各一次、兩位成員各兩組，另有幾次是梭子帶的線
        expect(canvas.calls.length, lessThanOrEqualTo(2 + 2 * 2 + 2 * 3));
      });
    }

    testWidgets('染色的正好是進行中成員那一束', (tester) async {
      final l = layout(), key = GlobalKey();
      await tester.pumpWidget(
        app(
          RepaintBoundary(
            key: key,
            child: ColoredBox(
              color: const Color(0xFFFFFFFF),
              child: WeaveLoom(layout: l, dyes: light, height: 180, active: const {'c'}),
            ),
          ),
          calm: true,
        ),
      );
      final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final data = (await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 2);
        final raw = await image.toByteData();
        image.dispose();
        return raw!;
      }))!;
      final (from, to) = l.warpRange(l.columnOf('c'));
      final dye = light.member[3];
      int gap(int x, WeaveRgb c) {
        final at = ((178 * 2) * 900 + (x * 6 + 3)) * 4;
        return (data.getUint8(at) - c.r.round()).abs() +
            (data.getUint8(at + 1) - c.g.round()).abs() +
            (data.getUint8(at + 2) - c.b.round()).abs();
      }

      for (var x = l.metrics.selvage; x < l.metrics.warps; x++) {
        final dyed = gap(x, dye) < gap(x, light.linenA);
        expect(dyed, x >= from && x < to, reason: '第 $x 條');
      }
    });
  });

  group('節奏', () {
    test('梭子來回連續，開口在停住的時候換邊', () {
      var last = LoomPick(0);
      for (var n = 1; n <= 800; n++) {
        final p = LoomPick(n / 200);
        expect((p.at - last.at).abs(), lessThan(0.02));
        expect((p.shed - last.shed).abs(), lessThan(0.05));
        if (p.shed.sign != last.shed.sign) expect(p.at == 0 || p.at == 1, isTrue, reason: '交換時梭子停在邊上');
        last = p;
      }
      expect(LoomPick(0.37).shed.abs(), 1, reason: '梭子飛過時開口張到最大');
      expect(LoomPick(0.37).shed, -LoomPick(1.37).shed);
      expect((LoomPick(1).at, LoomPick(2).at), (1, 0));
    });

    test('打緯只壓到底一次，頭尾都回到原位', () {
      expect((loomBeat(0), loomBeat(1)), (0, 0));
      expect(loomBeat(0.3), 1);
      var turns = 0, up = true;
      for (var n = 1; n <= 200; n++) {
        final rising = loomBeat(n / 200) >= loomBeat((n - 1) / 200);
        if (rising != up) turns++;
        up = rising;
      }
      expect(turns, 1);
      expect(WeaveLoom.beatImpact, lessThan(WeaveLoom.beatDuration * 0.3), reason: '下去快、回來慢');
    });
  });

  group('什麼時候靜止', () {
    testWidgets('有人在織才動；停下來之後過場走完就停', (tester) async {
      final l = layout();
      Widget loom(Set<String> active, {String? focus}) =>
          app(WeaveLoom(layout: l, dyes: light, height: 180, active: active, focus: focus));
      await tester.pumpWidget(loom(const {}));
      expect(tester.hasRunningAnimations, isFalse);
      await tester.pumpWidget(loom(const {'nobody'}));
      expect(tester.hasRunningAnimations, isFalse, reason: '不在布上的成員不算');

      await tester.pumpWidget(loom(const {'a'}));
      await tester.pump(const Duration(seconds: 3));
      expect(tester.hasRunningAnimations, isTrue);

      await tester.pumpWidget(loom(const {}));
      await tester.pumpAndSettle();
      expect(tester.hasRunningAnimations, isFalse);

      await tester.pumpWidget(loom(const {}, focus: 'b'));
      expect(tester.hasRunningAnimations, isTrue, reason: '淡化的過場');
      await tester.pumpAndSettle();
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('減少動態效果時完全不動，打緯也不動', (tester) async {
      final beat = _Beat();
      addTearDown(beat.dispose);
      final loom = WeaveLoom(layout: layout(), dyes: light, height: 180, active: const {'a', 'c'}, beat: beat);
      await tester.pumpWidget(app(loom, calm: true));
      expect(tester.hasRunningAnimations, isFalse);
      beat.hit();
      expect(tester.hasRunningAnimations, isFalse);
      await tester.pumpWidget(app(loom));
      expect(tester.hasRunningAnimations, isTrue);
      await tester.pumpWidget(app(loom, calm: true));
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('頁面看不見時停下，回來接著織', (tester) async {
      final beat = _Beat();
      addTearDown(beat.dispose);
      final loom = WeaveLoom(layout: layout(), dyes: light, height: 180, active: const {'a'}, beat: beat);
      await tester.pumpWidget(app(TickerMode(enabled: false, child: loom)));
      expect(tester.hasRunningAnimations, isFalse);
      beat.hit();
      expect(tester.hasRunningAnimations, isFalse);
      await tester.pumpWidget(app(TickerMode(enabled: true, child: loom)));
      expect(tester.hasRunningAnimations, isTrue);
    });

    testWidgets('沒有人在織時合入也打緯一次，打完就停', (tester) async {
      final beat = _Beat();
      addTearDown(beat.dispose);
      await tester.pumpWidget(app(WeaveLoom(layout: layout(), dyes: light, height: 180, beat: beat)));
      double bar() {
        final spy = _Rods();
        loomPaint(tester).painter!.paint(spy, const Size(450, 180));
        return spy.rods.first;
      }

      final rest = bar();
      beat.hit();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      await tester.pump(const Duration(milliseconds: 40));
      final going = bar();
      expect(going, greaterThan(rest));
      beat.hit(); // 還在往下：不重來
      await tester.pump(const Duration(milliseconds: 40));
      await tester.pump(const Duration(milliseconds: 40));
      expect(bar(), greaterThan(going));
      expect(bar(), closeTo(rest + 50, 6), reason: '壓到織口附近');
      await tester.pumpAndSettle();
      expect(bar(), rest);
      expect(tester.hasRunningAnimations, isFalse);
    });
  });

  // 織機、線頭與布疊在一起：給 WEAVE_SHOTS 時存成圖片
  Future<void> scene(
    WidgetTester tester,
    String name, {
    bool dark = false,
    bool phone = false,
    bool beating = false,
  }) async {
    final metrics = phone ? const WeaveMetrics.compact() : const WeaveMetrics(width: 450);
    final l = layoutWeave(weaveSampleInput(), metrics);
    final dyes = WeaveDyes(dark: dark, brand: dark ? 0x8F88F2 : 0x5E56DE);
    final bolt = (await tester.runAsync(() => YarnBolt.weave(weaveCloth(l, dyes, motifs: motifs()))))!;
    addTearDown(bolt.dispose);
    final beat = _Beat();
    addTearDown(beat.dispose);
    final head = phone ? 140.0 : 186.0, pad = phone ? 14.0 : 34.0;
    final size = phone ? const Size(390, 560) : const Size(900, 620);
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = size * 2;
    addTearDown(tester.view.reset);
    final asker = LoomGeometry(l, zoom: 1, height: head).span(l.columnOf('c')).$2;
    final end = phone ? Offset(pad + 145, 34) : Offset(pad + 500, 74);
    final key = GlobalKey();
    await tester.pumpWidget(
      app(
        size: size,
        RepaintBoundary(
          key: key,
          child: ColoredBox(
            color: dark ? const Color(0xFF0E0F14) : const Color(0xFFFFFFFF),
            child: SizedBox.fromSize(
              size: size,
              child: Stack(
                clipBehavior: Clip.hardEdge,
                children: [
                  Positioned(
                    left: pad,
                    top: 20,
                    child: WeaveLoom(layout: l, dyes: dyes, height: head, active: const {'a', 'c'}, beat: beat),
                  ),
                  Positioned(
                    left: pad,
                    top: 20 + head,
                    height: l.height,
                    child: YarnCloth(bolt: bolt, viewport: ValueNotifier((0, size.height))),
                  ),
                  Positioned(
                    left: end.dx + (phone ? 9 : 14),
                    top: end.dy - 12,
                    child: Text(
                      '搜索结果每页显示几条？',
                      style: TextStyle(
                        fontFamily: 'NotoSansSC',
                        fontSize: phone ? 14 : 17,
                        color: dark ? const Color(0xFFECEAF2) : const Color(0xFF1B1A1E),
                      ),
                    ),
                  ),
                  Positioned.fill(
                    child: WeaveRope(
                      start: Offset(pad + asker - 7, 20 + head + 6),
                      end: end,
                      color: dark ? const Color(0xFFE3A23C) : const Color(0xFFD98A0C),
                      width: phone ? 3 : 3.6,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    for (var n = 0; n < 45; n++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    if (beating) {
      beat.hit();
      for (var n = 0; n < 8; n++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
    }
    final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 2);
      expect(image.width, size.width * 2);
      if (shots != null) {
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        File('$shots/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
      }
      image.dispose();
    });
    expect(tester.takeException(), isNull);
  }

  group('疊在一起', () {
    testWidgets('電腦淺色', (tester) => scene(tester, 'loom-desktop-light'));
    testWidgets('電腦深色', (tester) => scene(tester, 'loom-desktop-dark', dark: true));
    testWidgets('手機淺色', (tester) => scene(tester, 'loom-phone-light', phone: true));
    testWidgets('打緯中途', (tester) => scene(tester, 'loom-beat', beating: true));
  });
}

/// 只記下綜絖的高度。
class _Rods implements Canvas {
  final List<double> rods = [];

  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #drawLine) rods.add((i.positionalArguments[0] as Offset).dy);
    return null;
  }
}
