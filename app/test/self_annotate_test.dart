// 「标注这个画面…」（lib/pages/self_annotate.dart）：頂欄「⋯」裡的入口（CLI 在跑才有，在「预览开发服务器…」後面），點了先收起
// 選單、等它收完才截圖（截圖裡沒有這個選單），真的截下整個畫面（ui/app_shot.dart）交給圖片標注；按「完成」交出截圖與那段話
// （logic/self_annotate.dart：哪個畫面、深淺色、視口、手機版），畫了記號的檔名是 preview-标注.png，沒畫的是原來的
// preview.png；按「取消」什麼都不交；不收的原因寫在標注的畫面上；截不成時提醒「截图失败」。
// 截圖：選單打開時（手機與電腦、淺色與深色）、標注打開時（同上；中間是截下來的畫面）。截圖、解碼要真的時間：在
// tester.runAsync 裡等。
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/preview_feedback.dart' show ComposerFeedback;
import 'package:tap_code/pages/self_annotate.dart';
import 'package:tap_code/pages/session/image_markup.dart';
import 'package:tap_code/pages/session/more_menu.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/app_shot.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;

/// 截下來的那個畫面：頂欄（標題、「⋯」）、兩張卡片、底下一塊輸入卡，選單底下是空的底色。
class _Screen extends StatelessWidget {
  const _Screen({required this.running, required this.onFeedback});

  final bool running;
  final Future<void> Function(ComposerFeedback feedback) onFeedback;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    Widget card(String text, double height) => Container(
      height: height,
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(text, style: TapText.sans(13, height: 19.5, color: c.fg)),
    );
    return ColoredBox(
      color: c.sessionBg,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 46,
              child: Row(
                children: [
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text('跑一下测试，看看哪里有问题', style: TapText.sans(14, height: 21, color: c.fg)),
                  ),
                  MoreMenu(
                    running: running,
                    transcript: true,
                    fontSize: 12,
                    onFontSize: (_) {},
                    onCopyTerminal: () {},
                    onTerminate: () async {},
                    onMissing: (_) {},
                    onAnnotate: () => showSelfAnnotate(context, session: 's1', onFeedback: onFeedback),
                  ),
                  const SizedBox(width: 6),
                ],
              ),
            ),
            // 選單打開時蓋住的那一塊（右上）是空的底色：截圖裡那裡要是底色，不是選單。
            const Expanded(child: SizedBox()),
            card('胶囊挡住了宠物', 72),
            card('这两个元素间距太大', 120),
            card('输入卡', 74),
          ],
        ),
      ),
    );
  }
}

Widget _app({
  required bool touch,
  Brightness brightness = Brightness.light,
  bool running = true,
  required Future<void> Function(ComposerFeedback feedback) onFeedback,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  // 跟 main.dart 一樣：AppShot 在最外層（UiScale 外面），截的是整個視窗。
  builder: (context, child) => AppShot(
    child: UiScale(
      touch: touch,
      child: TapThemeScope(
        brightness: brightness,
        child: DefaultTextStyle.merge(
          style: const TextStyle(fontFamily: testSans, leadingDistribution: TextLeadingDistribution.even),
          child: child!,
        ),
      ),
    ),
  ),
  home: _Screen(running: running, onFeedback: onFeedback),
);

/// 手機 402×874 或電腦 1280×860，1 倍。
void _size(WidgetTester tester, {required bool touch}) {
  tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 等真的非同步工作（截圖、編碼、解碼）與計時（等選單收完）走完：每次讓出 30 毫秒再往前畫 30 毫秒，直到 [until] 成立。
Future<void> _settle(WidgetTester tester, bool Function() until) async {
  for (var round = 0; round < 200 && !until(); round++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump(const Duration(milliseconds: 30));
  }
  expect(until(), isTrue);
}

bool _markupOpen() => find.bySemanticsLabel('图片').evaluate().isNotEmpty;

/// 打開「⋯」。
Future<void> _openMenu(WidgetTester tester) async {
  await tester.tap(find.bySemanticsLabel('更多操作'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

/// 從「⋯」點「标注这个画面…」，等截好、標注打開、圖讀好。
Future<void> _annotate(WidgetTester tester) async {
  await _openMenu(tester);
  await tester.tap(find.text('标注这个画面…'));
  await tester.pump();
  // 選單馬上收起（choose），之後才截圖。
  expect(find.text('标注这个画面…'), findsNothing);
  await _settle(tester, _markupOpen);
  await tester.pump(const Duration(milliseconds: 300));
}

/// 解回圖的像素（ARGB）。
Future<({int width, int height, ByteData pixels})> _decode(WidgetTester tester, Uint8List png) async =>
    (await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(png);
      final frame = await codec.getNextFrame();
      codec.dispose();
      final data = await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final size = (width: frame.image.width, height: frame.image.height, pixels: data!);
      frame.image.dispose();
      return size;
    }))!;

Color _pixel(({int width, int height, ByteData pixels}) image, Offset at) {
  final index = (at.dy.round() * image.width + at.dx.round()) * 4;
  final p = image.pixels;
  return Color.fromARGB(p.getUint8(index + 3), p.getUint8(index), p.getUint8(index + 1), p.getUint8(index + 2));
}

void main() {
  tearDown(() => debugSelfShot = null);

  for (final touch in [true, false]) {
    final device = touch ? 'phone' : 'desktop';
    for (final brightness in Brightness.values) {
      testWidgets('「⋯」裡的「标注这个画面…」、截下的畫面打開標注，「完成」交出截圖與那段話（$device，${brightness.name}）', (tester) async {
        _size(tester, touch: touch);
        final got = <ComposerFeedback>[];
        await tester.pumpWidget(
          _app(touch: touch, brightness: brightness, onFeedback: (feedback) async => got.add(feedback)),
        );
        await tester.pump();
        await _openMenu(tester);
        // 在「预览开发服务器…」後面、「会话用量」前面（網頁端 SessionView 的順序）。
        final labels = [
          for (final text in ['预览开发服务器…', '标注这个画面…', '会话用量']) tester.getRect(find.text(text)).top,
        ];
        expect(labels, orderedEquals([...labels]..sort()));
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/self_annotate_menu_${device}_${brightness.name}.png'),
        );
        // 選單上那一項的位置：截圖裡那裡要是底色（選單收完才截）。
        final item = tester.getRect(find.text('标注这个画面…')).center;
        await tester.tap(find.text('标注这个画面…'));
        await tester.pump();
        expect(find.text('标注这个画面…'), findsNothing);
        await _settle(tester, _markupOpen);
        await tester.pump(const Duration(milliseconds: 300));
        await expectLater(
          find.byType(ImageMarkup),
          matchesGoldenFile('goldens/self_annotate_markup_${device}_${brightness.name}.png'),
        );

        // 沒畫記號就按「完成」：交出原來的截圖。
        await tester.tap(find.bySemanticsLabel('完成'));
        await _settle(tester, () => got.isNotEmpty && !_markupOpen());
        final feedback = got.single;
        expect((feedback.name, feedback.type), ('preview.png', 'image/png'));
        final shot = await _decode(tester, feedback.image!);
        expect((shot.width, shot.height), touch ? (402, 874) : (1280, 860));
        final colors = brightness == Brightness.dark ? TapColors.dark : TapColors.light;
        expect(_pixel(shot, item), colors.sessionBg, reason: '截圖裡有「⋯」的選單');
        expect(
          feedback.compose('@.tap-code/uploads/preview-1a2b3c.png'),
          [
            '界面反馈：见下面标出的地方',
            '画面：Tap-Code /s/s1，${brightness == Brightness.dark ? '深色' : '浅色'}'
                '（视口 ${touch ? '402×874，手机尺寸' : '1280×860'}）',
            '截图：@.tap-code/uploads/preview-1a2b3c.png',
          ].join('\n'),
        );
      });
    }
  }

  testWidgets('會話不在跑時「⋯」裡沒有「标注这个画面…」', (tester) async {
    _size(tester, touch: true);
    await tester.pumpWidget(_app(touch: true, running: false, onFeedback: (_) async {}));
    await tester.pump();
    await _openMenu(tester);
    expect(find.text('设置'), findsOneWidget);
    expect(find.text('标注这个画面…'), findsNothing);
  });

  testWidgets('按「取消」什麼都不交', (tester) async {
    _size(tester, touch: true);
    final got = <ComposerFeedback>[];
    await tester.pumpWidget(_app(touch: true, onFeedback: (feedback) async => got.add(feedback)));
    await tester.pump();
    await _annotate(tester);
    await tester.tap(find.bySemanticsLabel('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(_markupOpen(), isFalse);
    expect(got, isEmpty);
  });

  testWidgets('畫了記號再按「完成」：交出畫好的圖（preview-标注.png）', (tester) async {
    _size(tester, touch: true);
    final got = <ComposerFeedback>[];
    await tester.pumpWidget(_app(touch: true, onFeedback: (feedback) async => got.add(feedback)));
    await tester.pump();
    await _annotate(tester);
    await tester.tap(find.bySemanticsLabel('方框'));
    await tester.pump();
    final box = tester.getRect(find.bySemanticsLabel('图片'));
    final gesture = await tester.startGesture(box.topLeft + Offset(box.width * 0.2, box.height * 0.6));
    await tester.pump();
    await gesture.moveTo(box.topLeft + Offset(box.width * 0.8, box.height * 0.8));
    await tester.pump();
    await gesture.up();
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('完成'));
    await _settle(tester, () => got.isNotEmpty && !_markupOpen());
    expect((got.single.name, got.single.type), ('preview-标注.png', 'image/png'));
  });

  testWidgets('不收的原因（會話已結束）寫在標注的畫面上，標注留著', (tester) async {
    _size(tester, touch: true);
    await tester.pumpWidget(_app(touch: true, onFeedback: (_) async => throw const MarkupRefused('会话已经结束，没有输入框可以放')));
    await tester.pump();
    await _annotate(tester);
    await tester.tap(find.bySemanticsLabel('完成'));
    await _settle(tester, () => find.text('会话已经结束，没有输入框可以放').evaluate().isNotEmpty);
    expect(_markupOpen(), isTrue);
  });

  testWidgets('截不成時提醒「截图失败」，不打開標注', (tester) async {
    _size(tester, touch: true);
    debugSelfShot = (_) async => null;
    await tester.pumpWidget(_app(touch: true, onFeedback: (_) async {}));
    await tester.pump();
    await _openMenu(tester);
    await tester.tap(find.text('标注这个画面…'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('截图失败'), findsOneWidget);
    expect(_markupOpen(), isFalse);
    await tester.pump(const Duration(seconds: 5));
  });
}
