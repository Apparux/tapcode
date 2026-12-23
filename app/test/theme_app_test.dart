// 主題的掛勾 app（整個工作區 `.app` 那一層的底，lib/ui/theme_surface.dart 的 AppSurface）與 card（設定頁的卡片
// `.settings-card`、`.agent-paths`，lib/ui/agent_pages.dart 的 CardFrame）：
// - 跟網頁端比：test/fixtures/theme_app.json（tool/spec/theme-app.mjs 在 Chromium 量的「视差滚动」：手機 390×844、電腦
//   1280×860，淺色、深色）。app 那一層每隔 17 個像素一點，App 在同一個視窗、同一個位置畫同樣大小的 AppSurface（電腦版照
//   main.dart 放大 14/13），底下一樣墊黑色；card 比算好的底色、框、圓角，與半透明的底疊在底色上的顏色（框外的陰影不透進來）。
// - 主題頁不再列「整个界面的样式」「设置页的卡片的样式」；官方的「默认」照原本的畫法（不畫山脊，卡片是不透明的 --bg）。
// - 手機鍵盤打開時，焦點在 KeyboardLift 裡（會話輸入區、終端、新会话頁的輸入卡）山脊整個往上移一個鍵盤高，其他
//   欄位不移；收起時跟著鍵盤下去，鍵盤開著時換區照網頁端 160ms 滑過去。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/theme_check.dart';
import 'package:tap_code/state/theme_images.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/theme/theme_css.dart' show appliedThemeParts, themePartLabels;
import 'package:tap_code/ui/agent_pages.dart' show CardFrame, SettingsCard;
import 'package:tap_code/ui/keyboard_bar.dart' show KeyboardLift;
import 'package:tap_code/ui/theme_surface.dart' show AppSurface;
import 'package:tap_code/ui/ui_scale.dart';

final _fixture = jsonDecode(File('test/fixtures/theme_app.json').readAsStringSync()) as Map<String, dynamic>;
final _themes =
    (jsonDecode(File('test/fixtures/theme_css.json').readAsStringSync()) as Map<String, dynamic>)['themes']
        as Map<String, dynamic>;

ThemePack _pack(String id) => ThemePack(
  id: id,
  hash: 'test',
  build: checkTheme(id, _themes[id]['manifest'], css: _themes[id]['css'] as String),
);

/// 主題的圖檔（「视差滚动」的山脊）先解碼好放進去。
Future<void> _assets(WidgetTester tester, String theme) async {
  final assets = (_fixture['assets'] as Map<String, dynamic>)[theme] as Map<String, dynamic>? ?? const {};
  for (final MapEntry(key: path, value: svg) in assets.entries) {
    final decoded = await tester.runAsync(
      () => decodeThemeImage(Uint8List.fromList(utf8.encode(svg as String)), svg: true),
    );
    ThemeImages.shared.debugPut(theme, './$path', decoded!);
  }
}

/// 畫面上 (x, y) 那一點的 RGB。
List<int> _rgb(ByteData bytes, int width, int x, int y) {
  final at = (y * width + x) * 4;
  return [bytes.getUint8(at), bytes.getUint8(at + 1), bytes.getUint8(at + 2)];
}

/// `rgba(r, g, b, a)`、`rgb(r, g, b)` 換成顏色。
Color _css(String value) {
  final parts = RegExp(r'[\d.]+').allMatches(value).map((m) => double.parse(m[0]!)).toList();
  return Color.from(
    alpha: parts.length > 3 ? parts[3] : 1,
    red: parts[0] / 255,
    green: parts[1] / 255,
    blue: parts[2] / 255,
  );
}

/// 截下 [key] 那一塊的像素。
Future<({ByteData data, int width})> _shot(WidgetTester tester, GlobalKey key) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
  final pixels = await tester.runAsync(() async {
    final image = await boundary.toImage();
    final data = await image.toByteData();
    final width = image.width;
    image.dispose();
    return (data: data!, width: width);
  });
  return pixels!;
}

void main() {
  tearDown(() {
    TapThemeScope.debugPack = null;
    TapThemeScope.debugHarness = null;
    ThemeImages.shared.debugReset();
  });

  test('主題頁：app、card 已經接上（视差滚动不再列「整个界面的样式」「设置页的卡片的样式」）', () {
    expect(appliedThemeParts, containsAll(['app', 'card']));
    final build = checkTheme(
      'parallax-sections',
      _themes['parallax-sections']['manifest'],
      css: _themes['parallax-sections']['css'] as String,
    );
    expect(build.sheet!.parts, containsAll(['app', 'card']));
    final missing = unappliedParts(build);
    expect(missing, isNot(contains('${themePartLabels['app']}的样式')));
    expect(missing, isNot(contains('${themePartLabels['card']}的样式')));
    // 视差滚动用到的掛勾都接上了：主題頁不再寫「此应用尚未套用…」。
    expect(missing, isEmpty);
  });

  group('掛勾 app：跟網頁端比（Chromium 畫的 .app 那一層）', () {
    for (final entry in (_fixture['cases'] as List).cast<Map<String, dynamic>>()) {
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
        await _assets(tester, theme);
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
                        child: const AppSurface(child: SizedBox.expand()),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final pixels = await _shot(tester, shot);
        // SVG 的山脊（flutter_svg 先畫成點陣圖再縮放）：每一點每個色版差 6 以內，山脊的邊與亮線上容許 1% 的點不同。
        const limit = 6;
        var index = 0;
        var far = 0;
        var total = 0;
        var sum = 0;
        var ridge = 0;
        final worst = <String>[];
        for (var y = 0; y < rect[3]; y += step) {
          for (var x = 0; x < rect[2]; x += step) {
            final got = _rgb(pixels.data, pixels.width, rect[0].toInt() + x, rect[1].toInt() + y);
            final want = expected.sublist(index, index + 3);
            var diff = 0;
            for (var c = 0; c < 3; c++) {
              final d = (got[c] - want[c]).abs();
              if (d > diff) diff = d;
            }
            if (want.any((v) => v > 8)) ridge++;
            index += 3;
            total++;
            sum += diff;
            if (diff > limit) {
              far++;
              if (worst.length < 8) worst.add('($x, $y) App $got 網頁端 $want');
            }
          }
        }
        expect(index, expected.length);
        // 有畫到東西：網頁端山脊那一段（底部約四分之一）有顏色。
        expect(ridge, greaterThan(total ~/ 10));
        expect(far, lessThanOrEqualTo(total * 0.01), reason: '差超過 $limit 的有 $far／$total 點：${worst.join('；')}');
        expect(sum / total, lessThan(0.5), reason: '平均差 ${sum / total}');
      });
    }
  });

  // 手機鍵盤打開時。iPhone 主畫面 App 裡的網頁端：焦點在會話輸入卡、終端、新会话頁的輸入卡時山脊的底邊貼著鍵盤上緣，
  // 其他欄位（搜尋、設定頁）不移、被鍵盤蓋住。App 照焦點在不在 KeyboardLift 裡決定移不移，移多少照 MediaQuery 的 viewInsets。
  group('掛勾 app：手機鍵盤打開時跟著上移', () {
    const height = 874;
    final shot = GlobalKey();
    late FocusNode lifted;
    late FocusNode plain;

    /// 「视差滚动」深色的工作區（402×874，黑底）：[lifted] 的欄位包在 KeyboardLift 裡，[plain] 的沒有。
    Future<void> open(WidgetTester tester, {bool themed = true}) async {
      tester.view.physicalSize = const Size(402, 874);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      if (themed) {
        TapThemeScope.debugPack = _pack('parallax-sections');
        await _assets(tester, 'parallax-sections');
      }
      lifted = FocusNode();
      plain = FocusNode();
      final controllers = [TextEditingController(), TextEditingController()];
      addTearDown(() {
        lifted.dispose();
        plain.dispose();
        for (final controller in controllers) {
          controller.dispose();
        }
      });
      Widget field(FocusNode node, TextEditingController controller) => SizedBox(
        width: 120,
        height: 20,
        child: EditableText(
          controller: controller,
          focusNode: node,
          style: const TextStyle(fontSize: 12),
          cursorColor: const Color(0xff000000),
          backgroundCursorColor: const Color(0xff000000),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          home: RepaintBoundary(
            key: shot,
            child: UiScale(
              touch: true,
              child: TapThemeScope(
                brightness: Brightness.dark,
                child: Stack(
                  children: [
                    const Positioned.fill(child: ColoredBox(color: Color(0xff000000))),
                    Positioned.fill(
                      child: AppSurface(
                        child: Align(
                          alignment: Alignment.topLeft,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              field(plain, controllers[0]),
                              KeyboardLift(child: field(lifted, controllers[1])),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    Future<void> keyboard(WidgetTester tester, double bottom) async {
      tester.view.viewInsets = FakeViewPadding(bottom: bottom);
      await tester.pump();
    }

    /// 山脊的底邊（x = 201 那一行由下往上第一個不是黑底的點；沒有山脊時是 -1）與它往上幾列、每隔 40 個點的顏色。
    Future<({int bottom, List<List<int>> rows})> ridges(WidgetTester tester) async {
      final pixels = await _shot(tester, shot);
      var bottom = -1;
      for (var y = height - 1; y >= 0; y--) {
        if (_rgb(pixels.data, pixels.width, 201, y).any((v) => v > 4)) {
          bottom = y;
          break;
        }
      }
      final rows = [
        if (bottom >= 0)
          for (final up in [0, 30, 60, 90, 120, 150, 180])
            for (var x = 0; x < 402; x += 40) _rgb(pixels.data, pixels.width, x, bottom - up),
      ];
      return (bottom: bottom, rows: rows);
    }

    testWidgets('焦點在 KeyboardLift 裡：山脊整個往上移，底邊貼著鍵盤上緣，每一格跟著鍵盤', (tester) async {
      await open(tester);
      final rest = await ridges(tester);
      expect(rest.bottom, height - 1);
      lifted.requestFocus();
      await tester.pump();
      // 鍵盤升起的途中（引擎每一格交來的高）與升好之後：底邊都在鍵盤上緣，山脊的樣子不變。
      for (final inset in [120.0, 300.0]) {
        await keyboard(tester, inset);
        final now = await ridges(tester);
        expect(now.bottom, height - 1 - inset.toInt(), reason: '鍵盤 $inset');
        expect(now.rows, rest.rows, reason: '鍵盤 $inset');
      }
    });

    testWidgets('焦點在其他欄位：不移，留在畫面底部（被鍵盤蓋住）', (tester) async {
      await open(tester);
      plain.requestFocus();
      await tester.pump();
      await keyboard(tester, 300);
      expect((await ridges(tester)).bottom, height - 1);
    });

    testWidgets('焦點離開輸入框、鍵盤往下收：跟著鍵盤下去；收完之後再打開照新的焦點', (tester) async {
      await open(tester);
      lifted.requestFocus();
      await tester.pump();
      await keyboard(tester, 300);
      expect((await ridges(tester)).bottom, height - 301);
      // 點「收起键盘」：焦點先離開，鍵盤才往下收。
      lifted.unfocus();
      await tester.pump();
      expect((await ridges(tester)).bottom, height - 301);
      await keyboard(tester, 150);
      expect((await ridges(tester)).bottom, height - 151);
      await keyboard(tester, 0);
      expect((await ridges(tester)).bottom, height - 1);
      // 鍵盤收完，焦點不在 KeyboardLift 裡：下一次打開不移。
      plain.requestFocus();
      await tester.pump();
      await keyboard(tester, 300);
      expect((await ridges(tester)).bottom, height - 1);
    });

    testWidgets('鍵盤開著時焦點換區：照網頁端 160ms ease-out 滑過去', (tester) async {
      await open(tester);
      lifted.requestFocus();
      await tester.pump();
      await keyboard(tester, 300);
      expect((await ridges(tester)).bottom, height - 301);
      plain.requestFocus();
      // 第一格套用焦點（FocusManager 在微任務裡通知），第二格是動畫的起點。
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final halfway = (await ridges(tester)).bottom;
      expect(halfway, inExclusiveRange(height - 301, height - 1));
      await tester.pump(const Duration(milliseconds: 120));
      expect((await ridges(tester)).bottom, height - 1);
      lifted.requestFocus();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect((await ridges(tester)).bottom, height - 301);
    });

    testWidgets('官方的「默认」：沒有山脊，鍵盤打開也不畫', (tester) async {
      await open(tester, themed: false);
      lifted.requestFocus();
      await tester.pump();
      await keyboard(tester, 300);
      expect((await ridges(tester)).bottom, -1);
    });
  });

  group('掛勾 card：設定頁的卡片', () {
    for (final entry in (_fixture['cards'] as List).cast<Map<String, dynamic>>()) {
      final scheme = entry['scheme'] as String;
      final size = entry['size'] as String;
      testWidgets('${entry['theme']} $scheme $size：底色照主題，半透明的底疊在下面的顏色上，陰影只在框外', (tester) async {
        tester.view.physicalSize = const Size(400, 300);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        TapThemeScope.debugPack = _pack(entry['theme'] as String);
        final desktop = size == 'desktop';
        final k = desktop ? desktopPx : 1.0;
        // 墊一塊灰底（網頁端卡片後面是設定頁的面板；這裡只看卡片自己那一層）。
        const backdrop = Color(0xff808080);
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
                  child: const ColoredBox(
                    color: backdrop,
                    child: Padding(
                      padding: EdgeInsets.all(40),
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: SizedBox(width: 300, child: SettingsCard(children: [SizedBox(height: 120)])),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final frame = tester.widget<Container>(
          find.descendant(of: find.byType(CardFrame), matching: find.byType(Container)).first,
        );
        final decoration = frame.decoration!;
        final box = decoration is InsetDecoration ? decoration.box : decoration as BoxDecoration;
        final want = _css(entry['backgroundColor'] as String);
        expect(box.color, isSameColorAs(want));
        // 框、圓角照設計變數（網頁端算好的 1px、16px 的 rgba）。
        final border = box.border! as Border;
        expect(border.top.color, isSameColorAs(_css(entry['borderColor'] as String)));
        expect(border.top.width, moreOrLessEquals(k));
        expect(
          (box.borderRadius! as BorderRadius).topLeft.x,
          moreOrLessEquals(double.parse((entry['borderRadius'] as String).replaceAll('px', '')) * k),
        );
        // 卡片裡面：半透明的底疊在灰底上（Flutter 的 BoxShadow 連框底下也畫，深色的陰影不能透進來）。
        final pixels = await _shot(tester, shot);
        final rect = tester.getRect(find.byType(CardFrame));
        final inside = _rgb(pixels.data, pixels.width, rect.center.dx.round(), rect.center.dy.round());
        final blended = Color.alphaBlend(want, backdrop);
        for (final (c, value) in [blended.r, blended.g, blended.b].indexed) {
          expect(inside[c], closeTo(value * 255, 1.5), reason: '色版 $c：$inside');
        }
      });
    }

    testWidgets('官方內建：卡片使用不透明 --panel-bg（不經過主題的掛勾）', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: TapThemeScope(
            brightness: Brightness.dark,
            child: const SettingsCard(children: [SizedBox(height: 40)]),
          ),
        ),
      );
      final frame = tester.widget<Container>(
        find.descendant(of: find.byType(CardFrame), matching: find.byType(Container)).first,
      );
      final box = frame.decoration! as BoxDecoration;
      expect(box.color!.a, 1);
      expect(box.color, isSameColorAs(TapTheme.colorsOf(tester.element(find.byType(CardFrame))).panelBg));
    });
  });
}
