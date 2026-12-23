// 截下整個 App 的畫面（lib/ui/app_shot.dart，「标注这个画面…」用）：照 AppShot 那一層截，大小是視窗的邏輯像素乘像素比
// （最多 2 倍，跟網頁端一樣）；平台的框（PlatformViewLayer：WKWebView、Flutter 網頁版的 iframe）截不到，照圖層樹找出看得到的
// 那一塊，蓋上淡灰底與「无法截取网页内容」；被裁掉的只蓋看得到的部分，藏起來（Offstage）、整層透明的不蓋。
// 畫成圖、編碼要真的時間：在 tester.runAsync 裡等。截圖之前等畫面穩定（settleForShot）：輸入框失焦、鍵盤收完、焦點沒有
// 回到輸入框，維持一段時間才截。
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/app_shot.dart';
import 'package:tap_code/ui/performance_monitor.dart';

/// 假的平台框：跟 WKWebView、iframe 一樣只在圖層樹裡放一個 PlatformViewLayer（截圖裡沒有它的內容）。
class _FakeView extends LeafRenderObjectWidget {
  const _FakeView();

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderFakeView();
}

class _RenderFakeView extends RenderBox {
  @override
  bool get sizedByParent => true;

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;

  @override
  bool get alwaysNeedsCompositing => true;

  @override
  void paint(PaintingContext context, Offset offset) {
    context.addLayer(PlatformViewLayer(rect: offset & size, viewId: 7));
  }
}

const _bg = Color(0xff336699);

/// 整片底色，[children] 疊在上面。
Widget _scene(List<Widget> children) => AppShot(
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: Stack(
      children: [
        const Positioned.fill(child: ColoredBox(color: _bg)),
        ...children,
      ],
    ),
  ),
);

/// 截一張（真的畫成圖、編碼），解回像素。
Future<({AppShotImage shot, ui.Image image, ByteData pixels})> _capture(
  WidgetTester tester, {
  TapColors colors = TapColors.light,
}) async {
  final pending = captureAppShot(devicePixelRatio: tester.view.devicePixelRatio, colors: colors);
  await tester.pump();
  final shot = (await tester.runAsync(() => pending))!;
  final image = (await tester.runAsync(() async {
    final codec = await ui.instantiateImageCodec(shot.png);
    final frame = await codec.getNextFrame();
    codec.dispose();
    return frame.image;
  }))!;
  final pixels = (await tester.runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
  return (shot: shot, image: image, pixels: pixels);
}

/// 第 (x, y) 個像素（ARGB）。
Color _at(({AppShotImage shot, ui.Image image, ByteData pixels}) taken, int x, int y) =>
    _pixel(taken.image, taken.pixels, x, y);

Color _pixel(ui.Image image, ByteData p, int x, int y) {
  final at = (y * image.width + x) * 4;
  return Color.fromARGB(p.getUint8(at + 3), p.getUint8(at), p.getUint8(at + 1), p.getUint8(at + 2));
}

/// 螢幕上現在的樣子：直接照 AppShot 那一層的圖層樹畫（不經 captureAppShot，截圖裡不畫的照樣畫）。
Future<({ui.Image image, ByteData pixels})> _screen(WidgetTester tester) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byType(AppShot));
  final image = (await tester.runAsync(() => boundary.toImage()))!;
  final pixels = (await tester.runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
  return (image: image, pixels: pixels);
}

/// 每隔 [step] 個像素看一次，傳回不是 [color] 的那些位置。
List<(int, int)> _differs(ui.Image image, ByteData pixels, Color color, {int step = 4}) => [
  for (var y = 0; y < image.height; y += step)
    for (var x = 0; x < image.width; x += step)
      if (_pixel(image, pixels, x, y) != color) (x, y),
];

/// 報一秒 60 格的畫格（效能監看有讀數才畫精簡的那個數字）。
void _reportFrames(WidgetTester tester) {
  tester.binding.platformDispatcher.onReportTimings!([
    for (var index = 0; index < 61; index++)
      ui.FrameTiming(
        vsyncStart: index * 16667,
        buildStart: index * 16667,
        buildFinish: index * 16667 + 1000,
        rasterStart: index * 16667 + 1000,
        rasterFinish: index * 16667 + 3000,
        rasterFinishWallTime: index * 16667 + 3000,
      ),
  ]);
}

void main() {
  testWidgets('照裝置的像素比截整個視窗，最多 2 倍；視口是邏輯像素', (tester) async {
    tester.view.physicalSize = const Size(1206, 2622);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_scene(const []));
    final taken = await _capture(tester);
    expect((taken.shot.width, taken.shot.height), (402, 874));
    // iPhone 的 3 倍截成 2 倍（網頁端 Math.min(2, devicePixelRatio)）。
    expect((taken.image.width, taken.image.height), (804, 1748));
    expect(_at(taken, 400, 900), _bg);
    taken.image.dispose();
    expect(shotRatio(1), 1);
    expect(shotRatio(1.5), 1.5);
    expect(shotRatio(2), 2);
    expect(shotRatio(3), 2);
  });

  for (final brightness in Brightness.values) {
    testWidgets('平台的框蓋上淡灰底、細框與「无法截取网页内容」，其他地方照原樣（${brightness.name}）', (tester) async {
      tester.view.physicalSize = const Size(804, 1748);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      final colors = brightness == Brightness.dark ? TapColors.dark : TapColors.light;
      await tester.pumpWidget(
        _scene(const [Positioned(left: 20, top: 100, width: 300, height: 200, child: _FakeView())]),
      );
      final taken = await _capture(tester, colors: colors);
      // 框的範圍（2 倍）：x 40–640、y 200–600。
      expect(_at(taken, 30, 300), _bg);
      expect(_at(taken, 650, 300), _bg);
      // 細框（1 個邏輯像素）與裡面的淡灰底。
      expect(_at(taken, 40, 300), colors.border);
      expect(_at(taken, 60, 220), colors.muted);
      // 中間寫著字：中線那一列有不是底色的像素。
      final row = [for (var x = 200; x < 480; x++) _at(taken, x, 400)];
      expect(row.any((color) => color != colors.muted), isTrue, reason: '框中間沒有字');
      // 截圖本身（2 倍，照原尺寸畫回畫面上）：看蓋上去的樣子。
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: RawImage(image: taken.image, scale: 2, alignment: Alignment.topLeft),
        ),
      );
      await expectLater(find.byType(RawImage), matchesGoldenFile('goldens/app_shot_hole_${brightness.name}.png'));
      await tester.pumpWidget(const SizedBox());
      taken.image.dispose();
    });
  }

  testWidgets('被裁掉、跟著變換的框只蓋看得到的那一塊；藏起來、整層透明的不蓋', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _scene([
        // 捲動區這類：框比裁切的範圍大，只露出 x 0–100 那一段。
        Positioned(
          left: 0,
          top: 0,
          width: 100,
          height: 100,
          child: ClipRect(
            child: OverflowBox(
              alignment: Alignment.topLeft,
              maxWidth: 300,
              maxHeight: 100,
              child: const SizedBox(width: 300, height: 100, child: _FakeView()),
            ),
          ),
        ),
        // 電腦版整個畫面放大過（UiScale 的 FittedBox）：框跟著放大。
        Positioned(
          left: 200,
          top: 0,
          width: 200,
          height: 200,
          child: Transform.scale(
            scale: 2,
            alignment: Alignment.topLeft,
            child: const Align(
              alignment: Alignment.topLeft,
              child: SizedBox(width: 50, height: 50, child: _FakeView()),
            ),
          ),
        ),
        // 收起的預覽（Offstage）與淡出到底的不蓋。
        const Positioned(left: 0, top: 300, width: 100, height: 100, child: Offstage(child: _FakeView())),
        const Positioned(left: 0, top: 500, width: 100, height: 100, child: Opacity(opacity: 0, child: _FakeView())),
      ]),
    );
    final taken = await _capture(tester);
    expect(_at(taken, 50, 50), TapColors.light.muted);
    expect(_at(taken, 150, 50), _bg, reason: '裁掉的那一段不蓋');
    expect(_at(taken, 290, 90), TapColors.light.muted, reason: '放大 2 倍：x 200–300、y 0–100');
    expect(_at(taken, 310, 90), _bg);
    expect(_at(taken, 50, 350), _bg, reason: '藏起來的不蓋');
    expect(_at(taken, 50, 550), _bg, reason: '透明的不蓋');
    taken.image.dispose();
  });

  testWidgets('截圖裡不畫 AppShotHidden 裡的（效能監看的浮窗），裡面的平台框也不蓋；畫面上照常有它，截完放回去', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const monitor = Color(0xffe5484d);
    await tester.pumpWidget(
      _scene(const [
        Positioned(
          left: 10,
          top: 10,
          width: 100,
          height: 100,
          child: AppShotHidden(child: ColoredBox(color: monitor)),
        ),
        Positioned(left: 200, top: 10, width: 100, height: 100, child: AppShotHidden(child: _FakeView())),
        Positioned(left: 10, top: 300, width: 100, height: 100, child: _FakeView()),
      ]),
    );
    for (var round = 0; round < 2; round++) {
      final taken = await _capture(tester);
      expect(_at(taken, 50, 50), _bg, reason: '截圖裡沒有浮窗（第 ${round + 1} 次）');
      expect(_at(taken, 250, 50), _bg, reason: '浮窗裡的平台框不蓋');
      expect(_at(taken, 50, 350), TapColors.light.muted, reason: '其他的平台框照舊蓋');
      taken.image.dispose();
      // 畫面上照舊：截圖只在組畫面的那一下藏起來，組好就放回去。
      final screen = await _screen(tester);
      expect(_pixel(screen.image, screen.pixels, 50, 50), monitor);
      screen.image.dispose();
      await tester.pump();
    }
  });

  for (final compact in [false, true]) {
    testWidgets('開著「显示性能监看」（${compact ? '精簡' : '完整'}）時截下的 App 畫面裡沒有那個浮窗', (tester) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        AppShot(
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: TapThemeScope(
              brightness: Brightness.light,
              child: PerformanceMonitor(
                enabled: true,
                compact: compact,
                child: const ColoredBox(color: _bg),
              ),
            ),
          ),
        ),
      );
      _reportFrames(tester);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text(compact ? '60' : '渲染 60 FPS'), findsOneWidget);
      final screen = await _screen(tester);
      expect(_differs(screen.image, screen.pixels, _bg), isNotEmpty, reason: '畫面上有浮窗');
      screen.image.dispose();
      final taken = await _capture(tester);
      expect(_differs(taken.image, taken.pixels, _bg), isEmpty, reason: '截圖裡沒有浮窗');
      taken.image.dispose();
      expect(find.text(compact ? '60' : '渲染 60 FPS'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('沒有 AppShot 時截不到（null）', (tester) async {
    await tester.pumpWidget(const ColoredBox(color: _bg));
    final pending = captureAppShot(devicePixelRatio: 1, colors: TapColors.light);
    await tester.pump();
    expect(await tester.runAsync(() => pending), isNull);
  });

  group('截圖前等畫面穩定（settleForShot）', () {
    /// 一個拿著焦點的輸入框（EditableText，跟輸入卡一樣是 TextInputClient）。
    Future<(FocusNode, BuildContext)> field(WidgetTester tester) async {
      final node = FocusNode();
      final controller = TextEditingController();
      addTearDown(node.dispose);
      addTearDown(controller.dispose);
      late BuildContext context;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Builder(
            builder: (inner) {
              context = inner;
              return EditableText(
                controller: controller,
                focusNode: node,
                style: const TextStyle(fontSize: 14),
                cursorColor: const Color(0xff000000),
                backgroundCursorColor: const Color(0xff888888),
              );
            },
          ),
        ),
      );
      node.requestFocus();
      await tester.pump();
      expect(node.hasFocus, isTrue);
      return (node, context);
    }

    /// 一格一格推時間到 [settling] 結束，傳回推了多久。
    Future<Duration> run(WidgetTester tester, Future<void> settling) async {
      var done = false;
      unawaited(settling.then((_) => done = true));
      var spent = Duration.zero;
      while (!done && spent < const Duration(seconds: 3)) {
        await tester.pump(const Duration(milliseconds: 10));
        spent += const Duration(milliseconds: 10);
      }
      expect(done, isTrue);
      return spent;
    }

    testWidgets('讓輸入框失焦，鍵盤收完、沒有輸入框拿著焦點的樣子維持一段時間才截', (tester) async {
      final (node, context) = await field(tester);
      final spent = await run(tester, settleForShot(context));
      expect(node.hasFocus, isFalse);
      // 等選單收完 280、失焦後 220，再穩定 150（每 50 毫秒看一次）。
      expect(spent, greaterThanOrEqualTo(const Duration(milliseconds: 650)));
      expect(spent, lessThan(const Duration(milliseconds: 700)));
    });

    testWidgets('失焦後焦點又回到輸入框（模擬器上遇過一次）：再讓它離開，重新等穩定才截', (tester) async {
      final (node, context) = await field(tester);
      var returned = 0;
      void back() {
        // 第一次失焦之後 200 毫秒，焦點又回到輸入框（鍵盤重新升起）。
        if (node.hasFocus || returned > 0) return;
        returned++;
        Future<void>.delayed(const Duration(milliseconds: 200), node.requestFocus);
      }

      node.addListener(back);
      addTearDown(() => node.removeListener(back));
      final spent = await run(tester, settleForShot(context));
      expect(returned, 1);
      expect(node.hasFocus, isFalse, reason: '截圖時輸入框不在焦點上');
      // 500 毫秒時看到焦點回去了，讓它離開，之後重新穩定 150。
      expect(spent, greaterThanOrEqualTo(const Duration(milliseconds: 700)));
    });

    testWidgets('鍵盤一直收不下去時，最多等到上限照樣截', (tester) async {
      final (node, context) = await field(tester);
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      addTearDown(tester.view.reset);
      final spent = await run(tester, settleForShot(context));
      expect(node.hasFocus, isFalse);
      final limit = const Duration(milliseconds: 280) + shotSettleLimit;
      expect(spent, greaterThanOrEqualTo(limit));
      expect(spent, lessThan(limit + const Duration(milliseconds: 100)));
    });
  });
}
