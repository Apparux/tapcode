// 主題第三步（ui/css_paint.dart 的 CssPaint.background、theme/theme_paint.dart、ui/theme_surface.dart、state/theme_images.dart）：
// - paint 型別的值怎麼解：none、顏色（只能在最後一層）、三種漸層與重複的、主題自己的圖檔；認不得的整個不收（照官方的顏色）。
// - 漸層照 CSS 的規則混色：都是舊式的 sRGB 顏色時預乘之後在 sRGB 裡混，其他寫法在 oklab 裡混，`in <空間>` 指定；轉折點；
//   重複的照第一個到最後一個色標那一段；色標的位置照 CSS 補齊。
// - 液态玻璃整頁的底跟網頁端在 Chromium 量的一樣（app/tool/spec/measure.mjs 的 home、session 情境加 `THEME_CSS=0`，
//   手機 402×874、電腦 1280×860，深色與浅色；每個色版差 2 以內）。
// - 圖檔照原本的大小、從左上角起往兩個方向重複；沒讀到時照官方的顏色。
// - --panel-backdrop 的濾鏡；ThemePaints 照主題解出哪幾個。
// - 元件：surfaceDecoration（官方與不透明的照舊是 BoxDecoration，半透明時外面的陰影只畫在框外）、PanelBackdrop（有毛玻璃時
//   才多一層，淡入放在毛玻璃裡面）、ComposerRing（聚焦時 400ms 淡入到 0.9）、GreetingText（漸層只畫在字上）。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/theme_check.dart';
import 'package:tap_code/state/theme_images.dart';
import 'package:tap_code/theme/css_value.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/theme/theme_paint.dart';
import 'package:tap_code/ui/css_paint.dart';
import 'package:tap_code/ui/theme_surface.dart';

final _fixture = jsonDecode(File('test/fixtures/theme_tokens.json').readAsStringSync()) as Map<String, dynamic>;

Map<String, dynamic> _manifest(String id) =>
    ((_fixture['themes'] as Map)[id] as Map)['manifest'] as Map<String, dynamic>;

ThemePack _pack(String id) => ThemePack(id: id, hash: 'test', build: checkTheme(id, _manifest(id)));

/// 把一個底畫成 [size] 的圖，讀那幾點（不預乘的 RGBA）。
Future<List<List<int>>> _pixels(
  WidgetTester tester,
  CssPaint paint,
  Size size,
  List<Offset> points, {
  Size? viewport,
  CssImageLookup? image,
  Color? under,
}) async {
  final bytes = await tester.runAsync(() async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final rect = Offset.zero & size;
    if (under != null) canvas.drawRect(rect, Paint()..color = under);
    paint.paint(canvas, rect, viewport ?? size, image: image);
    final picture = recorder.endRecording();
    final rendered = await picture.toImage(size.width.ceil(), size.height.ceil());
    final data = await rendered.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
    rendered.dispose();
    picture.dispose();
    return data!;
  });
  return [
    for (final point in points)
      [
        for (var i = 0; i < 4; i++)
          bytes!.getUint8(((point.dy.floor() * size.width.ceil()) + point.dx.floor()) * 4 + i),
      ],
  ];
}

Widget _ltr(Widget child) => Directionality(textDirection: TextDirection.ltr, child: child);

/// 兩個顏色每個色版差多少（最大的那一個）。
int _gap(List<int> a, List<int> b) => [for (var i = 0; i < 3; i++) (a[i] - b[i]).abs()].reduce((x, y) => x > y ? x : y);

List<int> _rgba(Color color) => [
  (color.r * 255).round(),
  (color.g * 255).round(),
  (color.b * 255).round(),
  (color.a * 255).round(),
];

/// 網頁端（Chromium）量的液态玻璃整頁的底：只套設計變數（`THEME_CSS=0`），會話區、首頁是透明的，看到的就是 --app-bg。
/// 點都在空白的地方（沒有字、按鈕、輸入卡）。電腦版左邊 272 是會話欄（--sidebar-bg 疊在上面），另外比。
const _webPhone = {
  'dark': {
    (20, 200): [51, 39, 89],
    (380, 200): [25, 43, 69],
    (200, 300): [23, 31, 58],
    (50, 600): [22, 32, 61],
    (380, 600): [18, 23, 47],
    (200, 690): [31, 27, 55],
  },
  'light': {
    (20, 200): [235, 222, 252],
    (380, 200): [230, 237, 247],
    (200, 300): [243, 241, 251],
    (50, 600): [242, 240, 251],
    (380, 600): [244, 241, 250],
    (200, 690): [244, 233, 246],
  },
};

const _webDesk = {
  'dark': {
    (300, 450): [23, 31, 57],
    (1220, 300): [21, 32, 55],
    (700, 600): [20, 29, 56],
    (900, 650): [39, 26, 57],
    (300, 800): [21, 32, 61],
    (1250, 120): [26, 49, 71],
  },
  'light': {
    (300, 450): [243, 241, 252],
    (1220, 300): [236, 239, 247],
    (700, 600): [243, 240, 250],
    (900, 650): [244, 227, 243],
    (300, 800): [242, 240, 251],
    (1250, 120): [219, 236, 242],
  },
};

/// 電腦版會話欄（x < 272）：--app-bg 上面疊一層 --sidebar-bg（深色 rgb(255 255 255 / 0.07)、浅色 0.5）。
const _webSidebar = {
  'dark': {
    (150, 500): [39, 45, 69],
    (150, 700): [39, 46, 71],
  },
  'light': {
    (150, 500): [250, 249, 254],
    (150, 700): [249, 248, 253],
  },
};

void main() {
  tearDown(ThemeImages.shared.debugReset);

  group('paint 的寫法', () {
    test('none、顏色、漸層、圖檔；顏色只能在最後一層；認不得的整個不收', () {
      expect(CssPaint.background('none')!.empty, isTrue);
      expect(CssPaint.background('none')!.color, isNull);
      expect(CssPaint.background('#ff0000')!.color, const Color(0xffff0000));
      expect(CssPaint.background('rgb(255 255 255 / 0.07)')!.color!.a, closeTo(0.07, 0.001));
      expect(CssPaint.background('color-mix(in srgb, red 50%, blue)')!.color, isNotNull);
      final layers = CssPaint.background(
        'linear-gradient(90deg, red, blue), radial-gradient(circle, red, blue), #000',
      )!;
      expect(layers.color, isNull);
      expect(layers.opaque, isTrue);
      // 顏色只能是最後一層；漸層裡認不得的寫法、不是漸層的函式都不收。
      expect(CssPaint.background('red, linear-gradient(red, blue)'), isNull);
      expect(CssPaint.background('linear-gradient(red, nope)'), isNull);
      // 色標的位置可以是 calc() 這類算式，但長度不能跟沒有單位的數相加。
      expect(CssPaint.background('linear-gradient(red calc(10% + 2), blue)'), isNull);
      expect(CssPaint.background('linear-gradient(to left right, red, blue)'), isNull);
      expect(CssPaint.background('linear-gradient(30%, red, blue)'), isNull);
      expect(CssPaint.background('element(#x)'), isNull);
      // 三種漸層、重複的、轉折點、in <空間>、色標裡的 color-mix() 與 light-dark()。
      for (final ok in [
        'radial-gradient(42vmax 42vmax at 10% 14%, rgb(168 85 247 / 0.2), transparent 62%)',
        'radial-gradient(circle at right top, red, blue 80%)',
        'radial-gradient(ellipse closest-side at 30% 40%, red, blue)',
        'conic-gradient(from 90deg at 50% 50%, red 0deg, blue 180deg, red 1turn)',
        'repeating-linear-gradient(45deg, #000 0 10px, #fff 10px 20px)',
        'repeating-radial-gradient(circle, red 0 4px, blue 4px 8px)',
        'linear-gradient(in oklch longer hue, red, blue)',
        'linear-gradient(to right in oklab, red, blue)',
        'linear-gradient(red, 30%, blue)',
        'linear-gradient(red calc(10% + 2px), blue)',
        'linear-gradient(color-mix(in oklch, red 50%, blue), light-dark(white, black))',
      ]) {
        expect(CssPaint.background(ok), isNotNull, reason: ok);
      }
      // 圖檔：照寫的路徑記下來（不重複）。
      final image = CssPaint.background(
        'url(./assets/noise.png), url("./assets/noise.png"), linear-gradient(red, blue)',
      )!;
      expect(image.urls, ['./assets/noise.png']);
      expect(image.ready(null), isFalse);
      expect(image.opaque, isTrue);
      expect(CssPaint.background('url(./assets/noise.png)')!.opaque, isFalse);
      // 主題商店的小預覽（CssPaint.parse）照舊不收圖檔。
      expect(CssPaint.parse('url(x.png)'), isNull);
    });

    test('主題的圖檔路徑：只收 assets 裡的；SVG 寫了寬高才有原本的大小', () {
      expect(themeAssetPath('./assets/bg.png'), 'assets/bg.png');
      expect(themeAssetPath('assets/noise.webp'), 'assets/noise.webp');
      expect(themeAssetPath('../secret.png'), isNull);
      expect(themeAssetPath('https://example.com/x.png'), isNull);
      expect(svgHasSize('<svg xmlns="http://www.w3.org/2000/svg" width="24" height="12" viewBox="0 0 24 12">'), isTrue);
      expect(svgHasSize('<svg viewBox="0 0 24 12">'), isFalse);
      expect(svgHasSize('<svg width="100%" height="100%" viewBox="0 0 24 12">'), isFalse);
    });
  });

  group('畫法', () {
    testWidgets('液态玻璃整頁的底：跟網頁端（Chromium）每個點的每個色版差 2 以內', (tester) async {
      for (final dark in [true, false]) {
        final scheme = dark ? 'dark' : 'light';
        final look = _pack('liquid-glass').look(dark: dark);
        final app = ThemePaints.forLook(look).app!;
        for (final (size, expected) in [
          (const Size(402, 874), _webPhone[scheme]!),
          (const Size(1280, 860), _webDesk[scheme]!),
        ]) {
          final points = expected.keys.toList();
          final got = await _pixels(tester, app, size, [for (final (x, y) in points) Offset(x + 0.5, y + 0.5)]);
          for (final (index, point) in points.indexed) {
            expect(
              _gap(got[index], expected[point]!),
              lessThanOrEqualTo(2),
              reason: '$scheme $size $point：${got[index]}',
            );
          }
        }
        // 會話欄：--app-bg 上面疊 --sidebar-bg（半透明的顏色，第一步解好的）。
        final sidebar = look.colors.sidebarBg;
        final points = _webSidebar[scheme]!.keys.toList();
        final base = await _pixels(tester, app, const Size(1280, 860), [
          for (final (x, y) in points) Offset(x + 0.5, y + 0.5),
        ]);
        for (final (index, point) in points.indexed) {
          final mixed = Color.alphaBlend(sidebar, Color.fromARGB(255, base[index][0], base[index][1], base[index][2]));
          expect(_gap(_rgba(mixed), _webSidebar[scheme]![point]!), lessThanOrEqualTo(2), reason: '$scheme 會話欄 $point');
        }
      }
    });

    testWidgets('混色：舊式的 sRGB 顏色預乘之後混（半透明的兩端不變灰）、其他寫法在 oklab 裡混、in <空間> 指定', (tester) async {
      const size = Size(101, 4);
      Future<List<int>> middle(String text) async =>
          (await _pixels(tester, CssPaint.background(text)!, size, const [Offset(50.5, 2)])).single;
      // rgb 的兩端透明度不同：照預乘混（紅 0.5 透明、藍不透明，中間的透明度 0.75、紅藍 1:2）。
      final half = await middle('linear-gradient(90deg, rgb(255 0 0 / 0.5), rgb(0 0 255))');
      expect(half[3], closeTo(191, 2));
      expect(half[0], closeTo(85, 3));
      expect(half[2], closeTo(170, 3));
      // 淡到透明：顏色不變灰。
      final fade = await middle('linear-gradient(90deg, #ff0000, transparent)');
      expect(fade[0], greaterThan(250));
      expect(fade[3], closeTo(128, 3));
      // oklch 寫的兩端：在 oklab 裡混（跟 color-mix(in oklab, …) 一樣），跟 sRGB 直接混的差很多。
      final oklab = await middle('linear-gradient(90deg, oklch(0.7 0.15 30), oklch(0.7 0.15 250))');
      final expected = _rgba(
        mixCss(
          parseCssColor('oklch(0.7 0.15 30)')!,
          0.5,
          parseCssColor('oklch(0.7 0.15 250)')!,
          space: CssSpace.oklab,
        ).toColor(),
      );
      expect(_gap(oklab, expected), lessThanOrEqualTo(2));
      // in oklch：色相照 shorter 走（紅到藍經過紫），跟 oklab 混的不一樣。
      final polar = await middle('linear-gradient(90deg in oklch, oklch(0.7 0.15 30), oklch(0.7 0.15 250))');
      final viaHue = _rgba(
        mixCss(
          parseCssColor('oklch(0.7 0.15 30)')!,
          0.5,
          parseCssColor('oklch(0.7 0.15 250)')!,
          space: CssSpace.oklch,
        ).toColor(),
      );
      expect(_gap(polar, viaHue), lessThanOrEqualTo(2));
      expect(_gap(polar, oklab), greaterThan(10));
    });

    testWidgets('轉折點、色標的位置照 CSS 補齊、重複的漸層照第一個到最後一個色標那一段', (tester) async {
      const size = Size(100, 4);
      Future<List<List<int>>> at(String text, List<double> xs) =>
          _pixels(tester, CssPaint.background(text)!, size, [for (final x in xs) Offset(x, 2)]);
      // 轉折點在 25%：那裡剛好混一半。
      final hint = await at('linear-gradient(90deg, #000000, 25%, #ffffff)', [25.5, 75.5]);
      expect(hint[0][0], closeTo(128, 4));
      expect(hint[1][0], greaterThan(220));
      // 往回寫的位置拉到前面最大的（硬邊）：40% 之前黑、之後白。
      final hard = await at('linear-gradient(90deg, #000 40%, #fff 20%)', [38.5, 41.5]);
      expect(hard[0][0], lessThan(5));
      expect(hard[1][0], greaterThan(250));
      // 每 20px 一個週期：0–10 黑、10–20 白。
      final stripes = await at('repeating-linear-gradient(90deg, #000 0 10px, #fff 10px 20px)', [5, 15, 25, 35, 45]);
      expect([for (final p in stripes) p[0] > 128], [false, true, false, true, false]);
    });

    testWidgets('圖檔：原本的大小、從左上角起往兩個方向重複；疊在下面的漸層照畫', (tester) async {
      final tile = await tester.runAsync(() async {
        // 2×2：左上紅、其他透明。
        final recorder = ui.PictureRecorder();
        Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 1, 1), Paint()..color = const Color(0xffff0000));
        return recorder.endRecording().toImage(2, 2);
      });
      final paint = CssPaint.background('url(./assets/dot.png), linear-gradient(#0000ff, #0000ff)')!;
      CssImage? lookup(String url) => url == './assets/dot.png' ? CssImage(tile!, const Size(2, 2)) : null;
      expect(paint.ready(lookup), isTrue);
      final got = await _pixels(tester, paint, const Size(8, 8), const [
        Offset(0.5, 0.5),
        Offset(2.5, 0.5),
        Offset(4.5, 2.5),
        Offset(1.5, 0.5),
        Offset(0.5, 1.5),
      ], image: lookup);
      expect(got[0].sublist(0, 3), [255, 0, 0]);
      expect(got[1].sublist(0, 3), [255, 0, 0]);
      expect(got[2].sublist(0, 3), [255, 0, 0]);
      expect(got[3].sublist(0, 3), [0, 0, 255]);
      expect(got[4].sublist(0, 3), [0, 0, 255]);
      tile!.dispose();
    });
  });

  group('毛玻璃與主題的表面', () {
    test('--panel-backdrop：blur 與顏色矩陣照寫的順序；none 與認不得的是 null', () {
      expect(ThemeBackdrop.parse('none'), isNull);
      expect(ThemeBackdrop.parse('blur(20px) sepia(1)'), isNull);
      expect(ThemeBackdrop.parse('blur(2em)'), isNull);
      final glass = ThemeBackdrop.parse('blur(24px) saturate(1.6)')!;
      expect(glass.steps, [('blur', 24.0), ('saturate', 1.6)]);
      expect(ThemeBackdrop.parse('saturate(140%) brightness(0.9) contrast(1.1)')!.steps, [
        ('saturate', 1.4),
        ('brightness', 0.9),
        ('contrast', 1.1),
      ]);
      // 照順序套用（先模糊、再加飽和），解得出濾鏡；淡入到一半時模糊與飽和都一半。
      const context = ImageFilterContext(bounds: Rect.fromLTWH(0, 0, 100, 60));
      expect(glass.config().resolve(context), isA<ui.ImageFilter>());
      expect(glass.config(strength: 0.5).resolve(context), isA<ui.ImageFilter>());
      // saturate 的矩陣（Filter Effects 1）：灰色不變，飽和 1 是原樣。
      final identity = backdropMatrix('saturate', 1);
      expect(identity.sublist(0, 3), [closeTo(1, 1e-9), closeTo(0, 1e-9), closeTo(0, 1e-9)]);
      final gray = backdropMatrix('saturate', 1.6);
      expect(gray[0] + gray[1] + gray[2], closeTo(1, 1e-9));
      // contrast 的位移是 0–255。
      expect(backdropMatrix('contrast', 2)[4], closeTo(-127.5, 1e-9));
    });

    test('ThemePaints：液态玻璃的底、光圈、漸層字與毛玻璃；只寫顏色的主題與官方的都是 null', () {
      final glass = ThemePaints.forLook(_pack('liquid-glass').look(dark: true));
      expect(glass.app, isNotNull);
      expect(glass.app!.opaque, isTrue);
      // 會話區是 transparent、側欄與面板是半透明的顏色：照 TapColors 畫（這裡是 null）。
      expect(glass.session, isNull);
      expect(glass.sidebar, isNull);
      expect(glass.panel, isNull);
      expect(glass.composerRing, isNotNull);
      expect(glass.greeting, isNotNull);
      expect(glass.backdrop!.steps, [('blur', 24.0), ('saturate', 1.6)]);
      final claude = ThemePaints.forLook(_pack('claude').look(dark: false));
      expect(
        [claude.app, claude.session, claude.panel, claude.composerRing, claude.greeting, claude.backdrop],
        [null, null, null, null, null, null],
      );
    });

    testWidgets('官方的「默认」：每一項都是 null，surfaceDecoration 照舊是同一個 BoxDecoration', (tester) async {
      late BuildContext captured;
      await tester.pumpWidget(
        TapThemeScope(
          brightness: Brightness.light,
          child: Builder(
            builder: (context) {
              captured = context;
              return const SizedBox();
            },
          ),
        ),
      );
      final paints = ThemePaints.of(captured);
      expect(identical(paints, ThemePaints.official), isTrue);
      final shadow = [const BoxShadow(color: Color(0x33000000), blurRadius: 4)];
      expect(
        surfaceDecoration(captured, paint: null, color: TapColors.light.panelBg, boxShadow: shadow),
        BoxDecoration(color: TapColors.light.panelBg, boxShadow: shadow),
      );
      expect(panelGlass(captured), isFalse);
    });

    testWidgets('主題包：半透明的底有陰影時換成 InsetDecoration（陰影只畫在框外），不透明的照舊', (tester) async {
      late BuildContext captured;
      await tester.pumpWidget(
        TapThemeScope(
          brightness: Brightness.dark,
          pack: _pack('liquid-glass'),
          child: Builder(
            builder: (context) {
              captured = context;
              return const SizedBox();
            },
          ),
        ),
      );
      final c = TapTheme.colorsOf(captured);
      final shadow = [const BoxShadow(color: Color(0xff000000), blurRadius: 4, spreadRadius: 2)];
      expect(surfaceDecoration(captured, paint: null, color: c.panelBg, boxShadow: shadow), isA<InsetDecoration>());
      expect(surfaceDecoration(captured, paint: null, color: c.bg, boxShadow: shadow), isA<BoxDecoration>());
      expect(surfaceDecoration(captured, paint: null, color: c.sidebarBg), isA<BoxDecoration>());
      expect(panelGlass(captured), isTrue);

      // 畫出來：框裡是半透明的底疊在白色上（沒有陰影），框外有陰影。
      final decoration = surfaceDecoration(
        captured,
        paint: null,
        color: const Color(0x80ff0000),
        borderRadius: BorderRadius.circular(4),
        boxShadow: shadow,
      );
      final bytes = await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder)..drawRect(const Rect.fromLTWH(0, 0, 40, 40), Paint()..color = Colors.white);
        decoration
            .createBoxPainter(() {})
            .paint(canvas, const Offset(10, 10), const ImageConfiguration(size: Size(20, 20)));
        final image = await recorder.endRecording().toImage(40, 40);
        return image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      });
      List<int> pixel(int x, int y) => [for (var i = 0; i < 3; i++) bytes!.getUint8((y * 40 + x) * 4 + i)];
      // 框的中間：紅色一半疊在白色上（255, 127, 127），沒有被陰影弄暗。
      expect(pixel(20, 20), [255, closeTo(127, 2), closeTo(127, 2)]);
      // 框外貼著邊：陰影把白色弄暗。
      expect(pixel(8, 20)[0], lessThan(200));
    });

    testWidgets('PanelBackdrop：有毛玻璃時多一層裁成面板形狀的濾鏡，淡入放在毛玻璃裡面；官方的不加圖層', (tester) async {
      Widget panel(ThemePack? pack, {double opacity = 1}) => _ltr(
        TapThemeScope(
          brightness: Brightness.dark,
          pack: pack,
          child: Center(
            child: PanelBackdrop(
              borderRadius: BorderRadius.circular(12),
              opacity: opacity,
              child: const SizedBox(width: 100, height: 60),
            ),
          ),
        ),
      );
      await tester.pumpWidget(panel(null));
      expect(tester.layers.whereType<BackdropFilterLayer>(), isEmpty);
      await tester.pumpWidget(panel(_pack('liquid-glass')));
      final filter = tester.layers.whereType<BackdropFilterLayer>().single;
      expect(filter.filter, isNotNull);
      expect(tester.layers.whereType<ClipRRectLayer>().single.clipRRect!.tlRadius, const Radius.circular(12));
      // 淡入到一半：面板本身在毛玻璃裡面淡入（OpacityLayer 在濾鏡後面）。
      await tester.pumpWidget(panel(_pack('liquid-glass'), opacity: 0.5));
      expect(tester.layers.whereType<OpacityLayer>().single.alpha, 128);
      // 完全淡出：什麼都不畫。
      await tester.pumpWidget(panel(_pack('liquid-glass'), opacity: 0));
      expect(tester.layers.whereType<BackdropFilterLayer>(), isEmpty);
    });

    testWidgets('ComposerRing：聚焦時沿著邊框淡入到 0.9（400ms），失焦時淡出；沒寫 --composer-ring 時不畫', (tester) async {
      Widget card(ThemePack? pack, bool focused) => _ltr(
        TapThemeScope(
          brightness: Brightness.dark,
          pack: pack,
          child: Center(
            child: RepaintBoundary(
              child: ComposerRing(
                focused: focused,
                borderRadius: BorderRadius.circular(14),
                child: const SizedBox(width: 200, height: 60),
              ),
            ),
          ),
        ),
      );
      CustomPaint ring() => tester.widget<CustomPaint>(
        find.descendant(of: find.byType(ComposerRing), matching: find.byType(CustomPaint)).first,
      );
      await tester.pumpWidget(card(null, true));
      expect(ring().foregroundPainter, isNull);
      await tester.pumpWidget(card(_pack('liquid-glass'), false));
      expect(ring().foregroundPainter, isNotNull);
      await tester.pumpWidget(card(_pack('liquid-glass'), true));
      await tester.pump(const Duration(milliseconds: 400));
      // 上緣的中間：彩虹的中段（第三個色標 #6bcb77 一帶）照 0.9 疊在透明上。
      final image = await tester.runAsync(() async {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.descendant(of: find.byType(Center), matching: find.byType(RepaintBoundary)).first,
        );
        final rendered = await boundary.toImage();
        final data = await rendered.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
        return (data!, rendered.width);
      });
      final (data, width) = image!;
      List<int> pixel(int x, int y) => [for (var i = 0; i < 4; i++) data.getUint8((y * width + x) * 4 + i)];
      expect(pixel(100, 0)[3], closeTo(230, 3));
      expect(pixel(100, 30)[3], 0);
      expect(pixel(0, 30)[3], closeTo(230, 3));
    });

    testWidgets('GreetingText：漸層照字的框鋪在字上（background-clip: text），字本身照 --greeting-fg；沒寫時就是一般的字', (tester) async {
      Widget hello(ThemePack? pack) => _ltr(
        TapThemeScope(
          brightness: Brightness.dark,
          pack: pack,
          child: Center(
            child: Builder(
              builder: (context) =>
                  GreetingText('早上好', style: TapText.sans(28, color: TapTheme.colorsOf(context).greetingFg)),
            ),
          ),
        ),
      );
      await tester.pumpWidget(hello(null));
      expect(find.byType(Text), findsOneWidget);
      await tester.pumpWidget(hello(_pack('liquid-glass')));
      // 兩份字：底下是漸層的遮罩（不念出來），上面是 --greeting-fg（transparent）。
      expect(find.byType(Text), findsNWidgets(2));
      expect(find.bySemanticsLabel('早上好'), findsOneWidget);
      final shown = tester.widgetList<Text>(find.byType(Text)).last;
      expect(shown.style!.color!.a, 0);
    });
  });

  testWidgets('ThemeImages：讀不到時是 null（畫的地方照官方的顏色）；放進來的圖照主題與路徑找得到', (tester) async {
    final tile = await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 1, 1), Paint()..color = const Color(0xff00ff00));
      return recorder.endRecording().toImage(1, 1);
    });
    // 不是主題資料夾裡的路徑：不讀。
    expect(ThemeImages.shared.lookup('t1', 'https://example.com/x.png'), isNull);
    ThemeImages.shared.debugPut('t1', './assets/dot.png', CssImage(tile!, const Size(1, 1)));
    expect(ThemeImages.shared.lookup('t1', './assets/dot.png'), isNotNull);
    expect(ThemeImages.shared.lookup('t1', 'assets/dot.png'), isNotNull);
    expect(ThemeImages.shared.lookup('t2', './assets/dot.png'), isNull);
    // 點陣圖照原本的像素大小（1 個像素是 1 個 CSS 像素）。
    final decoded = await tester.runAsync(() async {
      final png = await tile.toByteData(format: ui.ImageByteFormat.png);
      return decodeThemeImage(png!.buffer.asUint8List(), svg: false);
    });
    expect(decoded!.size, const Size(1, 1));
    // SVG 寫了寬高：照寫的大小；沒寫：只有比例。
    final svg = await tester.runAsync(
      () => decodeThemeImage(
        Uint8List.fromList(
          utf8.encode(
            '<svg xmlns="http://www.w3.org/2000/svg" width="6" height="4"><rect width="6" height="4"/></svg>',
          ),
        ),
        svg: true,
      ),
    );
    expect(svg!.size, const Size(6, 4));
    expect(svg.image.width, 18);
  });
}
