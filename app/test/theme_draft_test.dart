// 主題的掛勾 draft（新会话頁 `.draft` 那一層的底，lib/pages/new_draft.dart 的 DraftSurface）與它用到的 background 寫法
// （lib/ui/css_paint.dart）：
// - background 簡寫的每一層：位置（1 到 4 個值）、大小（cover、contain、長度、auto）、重複（no-repeat、repeat-x、round），
//   長度的 calc()、min()、max()、clamp()，px 照電腦版換算（乘 13/14），背景色畫在所有的圖底下。
// - 跟網頁端比：test/fixtures/theme_draft.json（tool/spec/theme-draft.mjs 在 Chromium 量的：Stripe 风格的格線與淡光、视差滚动
//   的星空與白雲；手機 402×874、電腦 1280×860，淺色、深色）每隔 17 個像素一點；App 在同一個視窗、同一個位置畫同樣大小的
//   DraftSurface（電腦版照 main.dart 放大 14/13），底下一樣墊黑色。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/theme_check.dart';
import 'package:tap_code/pages/new_draft.dart' show DraftSurface;
import 'package:tap_code/state/theme_images.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/theme/theme_css.dart' show appliedThemeParts, themePartLabels;
import 'package:tap_code/ui/css_paint.dart';
import 'package:tap_code/ui/ui_scale.dart';

final _draft = jsonDecode(File('test/fixtures/theme_draft.json').readAsStringSync()) as Map<String, dynamic>;
final _themes =
    (jsonDecode(File('test/fixtures/theme_css.json').readAsStringSync()) as Map<String, dynamic>)['themes']
        as Map<String, dynamic>;

ThemePack _pack(String id) => ThemePack(
  id: id,
  hash: 'test',
  build: checkTheme(id, _themes[id]['manifest'], css: _themes[id]['css'] as String),
);

/// 把一個 background 的值畫成 [width]×[height] 的圖（底下墊黑色），傳回 RGBA。
Future<ByteData> _paint(
  WidgetTester tester,
  String value, {
  int width = 100,
  int height = 100,
  double px = 1,
  CssImageLookup? image,
  Color backdrop = const Color(0xff000000),
}) async {
  final paint = CssPaint.background(value);
  expect(paint, isNotNull, reason: value);
  final bytes = await tester.runAsync(() async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final rect = Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble());
    canvas.drawRect(rect, Paint()..color = backdrop);
    paint!.paint(canvas, rect, const Size(400, 800), image: image, px: px);
    final picture = await recorder.endRecording().toImage(width, height);
    final data = await picture.toByteData();
    picture.dispose();
    return data!;
  });
  return bytes!;
}

/// (x, y) 那一點的 RGB。
List<int> _rgb(ByteData bytes, int width, int x, int y) {
  final at = (y * width + x) * 4;
  return [bytes.getUint8(at), bytes.getUint8(at + 1), bytes.getUint8(at + 2)];
}

bool _red(ByteData bytes, int x, int y, {int width = 100}) => _rgb(bytes, width, x, y)[0] > 200;

void main() {
  tearDown(() {
    TapThemeScope.debugPack = null;
    TapThemeScope.debugHarness = null;
    ThemeImages.shared.debugReset();
  });

  group('background 簡寫的每一層', () {
    test('讀得到位置、大小與重複；顏色只能是最後一層，可以跟圖寫在一起；寫錯的整個不收', () {
      const stripe =
          'radial-gradient(40% min(240px, 45vw) at 36% 0%, rgb(99 91 255 / 0.15), transparent 70%), '
          'radial-gradient(ellipse 70% 60% at 50% 38%, transparent 25%, #ffffff 80%), '
          'linear-gradient(to right, rgb(99 91 255 / 0.1) 1px, transparent 1px) center top / 40px 40px, '
          'linear-gradient(to bottom, rgb(99 91 255 / 0.1) 1px, transparent 1px) center top / 40px 40px, #ffffff';
      expect(CssPaint.background(stripe), isNotNull);
      expect(CssPaint.background(stripe)!.opaque, isTrue);
      expect(CssPaint.background("url('./assets/stars.svg') center top / max(100%, 1100px) auto no-repeat"), isNotNull);
      expect(CssPaint.background('url(./assets/a.png) right 10px bottom 20px / cover repeat-x fixed #000'), isNotNull);
      expect(
        CssPaint.background('linear-gradient(#f00, #00f) 0 0 / calc(50% - 10px) clamp(10px, 20%, 40px)'),
        isNotNull,
      );
      // 只鋪一格的漸層蓋不滿整塊：不算不透明。
      expect(CssPaint.background('linear-gradient(#f00, #00f) center / 10px 10px no-repeat')!.opaque, isFalse);
      // 同一個值拿到同一個物件（InsetDecoration 照 identical 比，建畫面時不重畫）。
      expect(identical(CssPaint.background(stripe), CssPaint.background(stripe)), isTrue);
      for (final wrong in [
        '#fff, linear-gradient(#f00, #00f)',
        'linear-gradient(#f00, #00f) / 10px',
        'linear-gradient(#f00, #00f) center / 10px 10px 10px',
        'linear-gradient(#f00, #00f) center / cover 10px',
        'linear-gradient(#f00, #00f) repeat-x no-repeat',
        'linear-gradient(#f00, #00f) center top left bottom right',
        'linear-gradient(#f00, #00f) center / calc(10px + 2)',
        'linear-gradient(#f00, #00f) center / min(10px, 2)',
        'linear-gradient(#f00, #00f) wobble',
      ]) {
        expect(CssPaint.background(wrong), isNull, reason: wrong);
      }
    });

    testWidgets('位置與大小：百分比照「整塊減一格」的空間；3、4 個值是邊加上距離', (tester) async {
      const red = 'linear-gradient(#f00, #f00)';
      // 右邊 10、下面 20：格子是 30×40，左上角在 (60, 40)。
      var bytes = await _paint(tester, '$red right 10px bottom 20px / 30px 40px no-repeat');
      expect(_red(bytes, 60, 40), isTrue);
      expect(_red(bytes, 89, 79), isTrue);
      expect(_red(bytes, 59, 40), isFalse);
      expect(_red(bytes, 90, 50), isFalse);
      expect(_red(bytes, 70, 80), isFalse);
      // center top：橫向置中（(100 − 40) / 2 = 30），貼著上緣。
      bytes = await _paint(tester, '$red center top / 40px 10px no-repeat');
      expect(_red(bytes, 30, 0), isTrue);
      expect(_red(bytes, 69, 9), isTrue);
      expect(_red(bytes, 29, 0), isFalse);
      expect(_red(bytes, 70, 0), isFalse);
      expect(_red(bytes, 50, 10), isFalse);
      // 25% 75%：(100 − 20) × 25% = 20、(100 − 20) × 75% = 60。
      bytes = await _paint(tester, '$red 25% 75% / 20px 20px no-repeat');
      expect(_red(bytes, 20, 60), isTrue);
      expect(_red(bytes, 39, 79), isTrue);
      expect(_red(bytes, 19, 60), isFalse);
      expect(_red(bytes, 20, 59), isFalse);
      // 只寫 bottom：橫向置中。
      bytes = await _paint(tester, '$red bottom / 20px 20px no-repeat');
      expect(_red(bytes, 40, 80), isTrue);
      expect(_red(bytes, 59, 99), isTrue);
      expect(_red(bytes, 39, 99), isFalse);
    });

    testWidgets('calc()、min()、max()、clamp() 與 px 的換算（電腦版一個 CSS 像素是 13/14）', (tester) async {
      const red = 'linear-gradient(#f00, #f00)';
      var bytes = await _paint(tester, '$red 0 0 / calc(50% - 10px) 100% no-repeat');
      expect(_red(bytes, 39, 50), isTrue);
      expect(_red(bytes, 40, 50), isFalse);
      bytes = await _paint(tester, '$red 0 0 / max(30%, 12px) min(100%, 50px) no-repeat');
      expect(_red(bytes, 29, 49), isTrue);
      expect(_red(bytes, 30, 49), isFalse);
      expect(_red(bytes, 10, 50), isFalse);
      bytes = await _paint(tester, '$red 0 0 / clamp(10px, 80%, 25px) calc((100% - 20px) / 2) no-repeat');
      expect(_red(bytes, 24, 39), isTrue);
      expect(_red(bytes, 25, 10), isFalse);
      expect(_red(bytes, 10, 40), isFalse);
      // vw 照畫面（400 寬：5vw = 20）。
      bytes = await _paint(tester, '$red 0 0 / min(5vw, 50px) 100% no-repeat');
      expect(_red(bytes, 19, 50), isTrue);
      expect(_red(bytes, 20, 50), isFalse);
      // px 照換算：28px × 0.5 = 14；百分比不受影響。
      bytes = await _paint(tester, '$red 0 0 / 28px 50% no-repeat', px: 0.5);
      expect(_red(bytes, 13, 49), isTrue);
      expect(_red(bytes, 14, 10), isFalse);
      expect(_red(bytes, 10, 50), isFalse);
    });

    testWidgets('重複：一格一格鋪、只鋪一個方向、round 照整數格縮放；沿著軸的網格線整排照週期畫', (tester) async {
      // 10×10 的格子裡左上角 2×2 是紅的（放射漸層要一格一格畫）。
      const dot = 'radial-gradient(circle 1px at 1px 1px, #f00 99%, transparent 100%)';
      var bytes = await _paint(tester, '$dot 0 0 / 10px 10px');
      expect(_red(bytes, 0, 0), isTrue);
      expect(_red(bytes, 90, 90), isTrue);
      expect(_red(bytes, 95, 95), isFalse);
      bytes = await _paint(tester, '$dot 0 0 / 10px 10px repeat-x');
      expect(_red(bytes, 90, 0), isTrue);
      expect(_red(bytes, 0, 10), isFalse);
      // round：100 寬放 30 的格子，照放得下的 3 格縮成 33.33（線在 0、33.33、66.67 起 1 寬）。
      bytes = await _paint(tester, 'linear-gradient(to right, #f00 1px, transparent 1px) 0 0 / 30px 100% round');
      expect(_red(bytes, 33, 50), isTrue);
      expect(_red(bytes, 30, 50), isFalse);
      expect(_red(bytes, 67, 50), isTrue);
      expect(_red(bytes, 60, 50), isFalse);
      // 網格線：40 的格子、置中，線在 (100 − 40) / 2 = 30 往兩邊每 40 一條。
      bytes = await _paint(tester, 'linear-gradient(to right, #f00 1px, transparent 1px) center top / 40px 40px');
      for (final x in [30, 70]) {
        expect(_red(bytes, x, 50), isTrue, reason: '$x');
      }
      expect(_red(bytes, 31, 50), isFalse);
      expect(_red(bytes, 29, 50), isFalse);
      bytes = await _paint(tester, 'linear-gradient(to bottom, #f00 1px, transparent 1px) center top / 40px 40px');
      expect(_red(bytes, 50, 0), isTrue);
      expect(_red(bytes, 50, 40), isTrue);
      expect(_red(bytes, 50, 80), isTrue);
      expect(_red(bytes, 50, 1), isFalse);
    });

    testWidgets('從透明淡到 oklch 的顏色：照 CSS 預乘之後混，白底上不混出一圈灰', (tester) async {
      // Stripe 风格的 `radial-gradient(… transparent 25%, var(--bg) 80%)`（--bg 是 oklch(1 0 0)）：白底上整片都是白的。
      final bytes = await _paint(
        tester,
        'linear-gradient(to right, transparent, oklch(1 0 0))',
        backdrop: const Color(0xffffffff),
      );
      for (var x = 0; x < 100; x++) {
        expect(_rgb(bytes, 100, x, 50), everyElement(greaterThanOrEqualTo(254)), reason: '$x');
      }
    });

    testWidgets('圖檔：大小只寫寬時高照比例，cover、contain；不重複時只畫一格', (tester) async {
      // 4×2 的圖（CSS 像素），整張紅色。
      final tile = await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 4, 2), Paint()..color = const Color(0xffff0000));
        return recorder.endRecording().toImage(4, 2);
      });
      final image = CssImage(tile!, const Size(4, 2));
      CssImage? lookup(String url) => url == './assets/a.png' ? image : null;
      // 寬 max(100%, 120px) = 120、高照比例 60，置中貼上緣：x 從 −10 起。
      var bytes = await _paint(
        tester,
        "url('./assets/a.png') center top / max(100%, 120px) auto no-repeat",
        image: lookup,
      );
      expect(_red(bytes, 0, 0), isTrue);
      expect(_red(bytes, 99, 59), isTrue);
      expect(_red(bytes, 50, 60), isFalse);
      // contain：100×100 放 2:1 的圖是 100×50，置中。
      bytes = await _paint(tester, 'url(./assets/a.png) center / contain no-repeat', image: lookup);
      expect(_red(bytes, 50, 25), isTrue);
      expect(_red(bytes, 50, 74), isTrue);
      expect(_red(bytes, 50, 24), isFalse);
      expect(_red(bytes, 50, 75), isFalse);
      // 沒寫大小：照原本的大小（4×2），從左上角起重複。
      bytes = await _paint(tester, 'url(./assets/a.png)', image: lookup);
      expect(_red(bytes, 99, 99), isTrue);
      // 底色畫在圖底下：還沒讀到圖時照樣有底色。
      bytes = await _paint(tester, 'url(./assets/b.png) 0 0 / 10px 10px no-repeat #00ff00');
      expect(_rgb(bytes, 100, 50, 50), [0, 255, 0]);
      tile.dispose();
    });
  });

  test('主題頁：draft 已經接上（Stripe 风格、视差滚动不再列「新会话页的样式」）', () {
    expect(appliedThemeParts, contains('draft'));
    for (final id in ['stripe-style', 'parallax-sections']) {
      final build = checkTheme(id, _themes[id]['manifest'], css: _themes[id]['css'] as String);
      expect(build.sheet!.parts, contains('draft'));
      expect(unappliedParts(build), isNot(contains('${themePartLabels['draft']}的样式')));
    }
  });

  group('跟網頁端比（Chromium 畫的 .draft 那一層）', () {
    for (final entry in (_draft['cases'] as List).cast<Map<String, dynamic>>()) {
      final theme = entry['theme'] as String;
      final scheme = entry['scheme'] as String;
      final size = entry['size'] as String;
      testWidgets('$theme $scheme $size', (tester) async {
        final viewport = (entry['viewport'] as List).cast<num>();
        final rect = (entry['rect'] as List).cast<num>();
        final step = entry['step'] as int;
        final expected = base64Decode(entry['pixels'] as String);
        tester.view.physicalSize = Size(viewport[0].toDouble(), viewport[1].toDouble());
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        TapThemeScope.debugPack = _pack(theme);
        TapThemeScope.debugHarness = 'claude';
        // 主題的圖檔（视差滚动的星空、白雲）先解碼好放進去。
        final assets = (_draft['assets'] as Map<String, dynamic>)[theme] as Map<String, dynamic>? ?? const {};
        for (final MapEntry(key: path, value: svg) in assets.entries) {
          final decoded = await tester.runAsync(
            () => decodeThemeImage(Uint8List.fromList(utf8.encode(svg as String)), svg: true),
          );
          ThemeImages.shared.debugPut(theme, './$path', decoded!);
        }
        final desktop = size == 'desktop';
        // 電腦版整個畫面放大 14/13：裡面的位置與大小照 CSS 像素乘 13/14。
        final k = desktop ? desktopPx : 1.0;
        final shot = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            home: RepaintBoundary(
              key: shot,
              child: UiScale(
                touch: !desktop,
                child: TapThemeScope(
                  brightness: scheme == 'dark' ? Brightness.dark : Brightness.light,
                  child: Stack(
                    children: [
                      const Positioned.fill(child: ColoredBox(color: Color(0xff000000))),
                      Positioned(
                        left: rect[0] * k,
                        top: rect[1] * k,
                        width: rect[2] * k,
                        height: rect[3] * k,
                        child: const DraftSurface(child: SizedBox.expand()),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(shot));
        final pixels = await tester.runAsync(() async {
          final image = await boundary.toImage();
          final data = await image.toByteData();
          final width = image.width;
          image.dispose();
          return (data: data!, width: width);
        });
        // 漸層與網格線（Stripe 风格）：每一點每個色版差 2 以內（以前淡到 --bg 的那一層混出一圈淡灰，差 4）。SVG（视差滚动的
        // 星點與雲的邊；flutter_svg 先畫成 3 倍的點陣圖再縮小）：差 6 以內，邊上容許 1% 的點不同。
        final svg = theme == 'parallax-sections';
        final limit = svg ? 6 : 2;
        var index = 0;
        var far = 0;
        var total = 0;
        var sum = 0;
        final worst = <String>[];
        for (var y = 0; y < rect[3]; y += step) {
          for (var x = 0; x < rect[2]; x += step) {
            final got = _rgb(pixels!.data, pixels.width, rect[0].toInt() + x, rect[1].toInt() + y);
            var diff = 0;
            for (var c = 0; c < 3; c++) {
              diff = diff > (got[c] - expected[index + c]).abs() ? diff : (got[c] - expected[index + c]).abs();
            }
            index += 3;
            total++;
            sum += diff;
            if (diff > limit) {
              far++;
              if (worst.length < 8) worst.add('($x, $y) App $got 網頁端 ${expected.sublist(index - 3, index)}');
            }
          }
        }
        expect(index, expected.length);
        expect(
          far,
          lessThanOrEqualTo(svg ? total * 0.01 : 0),
          reason: '差超過 $limit 的有 $far／$total 點：${worst.join('；')}',
        );
        expect(sum / total, lessThan(svg ? 0.5 : 0.2), reason: '平均差 ${sum / total}');
      });
    }
  });
}
