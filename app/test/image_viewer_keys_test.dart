// 看圖的細節（ui/image_viewer.dart，對應網頁端 web/src/ImageViewer.tsx 與 styles.css）：
// - 鍵盤（onKeyDown）：+ 或 = 放大 1.5 倍、- 縮小、0 回到整張（以畫面中央為中心，1–8 倍），放大時方向鍵一次移 80，
//   整張時方向鍵不接；照按出來的字判斷、不管修飾鍵（⌘、Ctrl 加 + 也放大），按住會重複。
// - 放大後拖動停在圖的邊上（clamp）：比畫面大的那一軸不露出圖外的黑底，比畫面小的那一軸置中。
// - 電腦上關閉鍵 40 見方、離邊 12，提示高 30、字 12（CSS 像素，跟網頁端一樣大，不再多放大 14/13）；滑過時底色變深。
// - SVG：對話裡的放大到整張放得下、襯格子底；右側欄「文件」的照瀏覽器原本的大小、襯深色底。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart' show RenderParagraph, RendererBinding;
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart' show SvgBytesLoader, SvgPicture;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/ui/image_size.dart';
import 'package:tap_code/ui/image_viewer.dart';

import 'composer_test.dart' show phone;
import 'inspector_test.dart' show desktopView, desktopWrap;
import 'login_test.dart' show wrap;

Uint8List _normal() => File('test/fixtures/normal.png').readAsBytesSync();

/// 寬 200、高 100 的 SVG，透明的底上一個圓。
final _svg = Uint8List.fromList(
  utf8.encode(
    '<svg xmlns="http://www.w3.org/2000/svg" width="200" height="100" viewBox="0 0 200 100">'
    '<circle cx="100" cy="50" r="40" fill="#5b5bd6"/></svg>',
  ),
);

/// 一頁上面一顆「打开」鍵：按了看圖。
Widget _host(Future<Uint8List> Function() load, {bool vector = true}) => Builder(
  builder: (context) => Center(
    child: GestureDetector(
      onTap: () => showImageViewer(context, load: load, label: 'shot.png', vector: vector),
      child: const SizedBox(width: 120, height: 40, child: Text('打开')),
    ),
  ),
);

/// 讀圖與解碼要在真的時間裡跑。
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 一幀一幀往前推（縮放、平移的動畫 220ms）。
Future<void> _frames(WidgetTester tester, int ms) async {
  for (var i = 0; i < ms ~/ 20; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Finder _named(String label) =>
    find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == label);

/// 從位元組畫的 SVG（圖示也是 SvgPicture，用字串畫）。
final _picture = find.byWidgetPredicate((widget) => widget is SvgPicture && widget.bytesLoader is SvgBytesLoader);

/// 看圖裡的圖（畫面上的位置，含縮放與平移）。
Rect _image(WidgetTester tester) => tester.getRect(find.byType(Image));

/// 按一個鍵（含按住重複的那幾次），等動畫跑完。
Future<void> _press(WidgetTester tester, LogicalKeyboardKey key, {String? character, int repeat = 0}) async {
  await tester.sendKeyDownEvent(key, character: character);
  for (var i = 0; i < repeat; i++) {
    await tester.sendKeyRepeatEvent(key, character: character);
  }
  await tester.sendKeyUpEvent(key);
  await _frames(tester, 300);
}

MouseCursor? _cursor() => RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1);

void main() {
  group('clampView（網頁端的 clamp）', () {
    // 畫面 400×800，整張時圖 400×200（置中，上下各留 300）。
    const stage = Size(400, 800);
    const image = Size(400, 200);
    Matrix4 view(double scale, double x, double y) => Matrix4.identity()
      ..translateByDouble(x, y, 0, 1)
      ..scaleByDouble(scale, scale, 1, 1);
    Offset at(Matrix4 m) => Offset(m.getTranslation().x, m.getTranslation().y);

    test('整張：不動', () {
      expect(at(clampView(view(1, 0, 0), stage, image)), Offset.zero);
      expect(at(clampView(view(1, 50, -30), stage, image)), Offset.zero);
    });

    test('放大兩倍：比畫面寬的那一軸停在圖的邊上，比畫面矮的那一軸置中', () {
      // 圖 800×400：左右能移 [-400, 0]；高 400 不到 800，置中：圖的上緣在 200，整張時在 300×2 = 600，所以平移 -400。
      expect(at(clampView(view(2, 300, 90), stage, image)), const Offset(0, -400));
      expect(at(clampView(view(2, -900, 0), stage, image)), const Offset(-400, -400));
      expect(at(clampView(view(2, -150, 0), stage, image)), const Offset(-150, -400));
    });

    test('放大五倍：上下也比畫面高，停在圖的上下緣', () {
      // 圖 2000×1000：圖的上緣整張時在 300×5 = 1500；能移 [800 - 1000 - 1500, -1500] = [-1700, -1500]。
      expect(at(clampView(view(5, 0, 0), stage, image)).dy, -1500);
      expect(at(clampView(view(5, 0, -5000), stage, image)).dy, -1700);
      expect(at(clampView(view(5, 0, -1600), stage, image)).dy, -1600);
    });

    test('還沒排版時不限制', () {
      expect(at(clampView(view(2, 300, 90), Size.zero, image)), const Offset(300, 90));
    });
  });

  group('viewerKey（照按出來的字，不管修飾鍵）', () {
    KeyEvent down(LogicalKeyboardKey key, [String? character]) => KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.keyA,
      logicalKey: key,
      character: character,
      timeStamp: Duration.zero,
    );

    test('字：+、= 放大，- 縮小，0 回到整張；Shift+0（右括號）、Shift+-（底線）不算', () {
      expect(viewerKey(down(LogicalKeyboardKey.equal, '=')), ViewerKey.zoomIn);
      expect(viewerKey(down(LogicalKeyboardKey.equal, '+')), ViewerKey.zoomIn);
      expect(viewerKey(down(LogicalKeyboardKey.numpadAdd, '+')), ViewerKey.zoomIn);
      expect(viewerKey(down(LogicalKeyboardKey.minus, '-')), ViewerKey.zoomOut);
      expect(viewerKey(down(LogicalKeyboardKey.numpadSubtract, '-')), ViewerKey.zoomOut);
      expect(viewerKey(down(LogicalKeyboardKey.digit0, '0')), ViewerKey.fit);
      expect(viewerKey(down(LogicalKeyboardKey.numpad0, '0')), ViewerKey.fit);
      expect(viewerKey(down(LogicalKeyboardKey.digit0, ')')), isNull);
      expect(viewerKey(down(LogicalKeyboardKey.minus, '_')), isNull);
      expect(viewerKey(down(LogicalKeyboardKey.keyA, 'a')), isNull);
    });

    test('帶 ⌘、Ctrl 時平台不給字：照鍵位', () {
      expect(viewerKey(down(LogicalKeyboardKey.equal)), ViewerKey.zoomIn);
      expect(viewerKey(down(LogicalKeyboardKey.minus)), ViewerKey.zoomOut);
      expect(viewerKey(down(LogicalKeyboardKey.digit0)), ViewerKey.fit);
      // 控制字元（Ctrl 加字母時有的平台給的）也照鍵位。
      expect(viewerKey(down(LogicalKeyboardKey.equal, '\x1d')), ViewerKey.zoomIn);
    });

    test('方向鍵', () {
      expect(viewerKey(down(LogicalKeyboardKey.arrowLeft)), ViewerKey.left);
      expect(viewerKey(down(LogicalKeyboardKey.arrowRight)), ViewerKey.right);
      expect(viewerKey(down(LogicalKeyboardKey.arrowUp)), ViewerKey.up);
      expect(viewerKey(down(LogicalKeyboardKey.arrowDown)), ViewerKey.down);
    });
  });

  group('svgNaturalSize（Chromium 的 naturalWidth、naturalHeight）', () {
    ({double width, double height}) of(String attrs) =>
        svgNaturalSize(Uint8List.fromList(utf8.encode('<?xml version="1.0"?>\n<svg $attrs><rect/></svg>')));

    test('寫明寬高：照寫的（px、pt、em 換成 CSS 像素）', () {
      expect(of('width="200" height="100" viewBox="0 0 10 10"'), (width: 200.0, height: 100.0));
      expect(of('width="64px" height="32px"'), (width: 64.0, height: 32.0));
      expect(of('width="72pt" height="36pt"'), (width: 96.0, height: 48.0));
      expect(of('width="10em" height="5em"'), (width: 160.0, height: 80.0));
    });

    test('只寫一邊：另一邊照 viewBox 的比例，沒有 viewBox 時是 300 或 150', () {
      expect(of('width="120" viewBox="0 0 60 30"'), (width: 120.0, height: 60.0));
      expect(of('width="120"'), (width: 120.0, height: 150.0));
      expect(of('height="90" viewBox="0 0 60 30"'), (width: 180.0, height: 90.0));
      expect(of('height="90"'), (width: 300.0, height: 90.0));
    });

    test('都沒寫（或寫百分比）：viewBox 的比例放進 300×150', () {
      expect(of('viewBox="0 0 100 50"'), (width: 300.0, height: 150.0));
      expect(of('viewBox="0 0 24 24"'), (width: 150.0, height: 150.0));
      expect(of('viewBox="0 0 50 100"'), (width: 75.0, height: 150.0));
      expect(of('viewBox="0 0 400 100"'), (width: 300.0, height: 75.0));
      expect(of('viewBox="0,0,30,10"'), (width: 300.0, height: 100.0));
      expect(of('width="100%" height="100%" viewBox="0 0 80 40"'), (width: 300.0, height: 150.0));
      expect(of(''), (width: 300.0, height: 150.0));
    });
  });

  testWidgets('鍵盤：+、= 放大，- 縮小，0 回到整張；整張時方向鍵不接，放大後一次移 80、停在圖的邊上', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_host(() async => _normal()), Brightness.light));
    await tester.tap(find.text('打开'));
    await _settle(tester);
    // 402 寬的手機：整張 402×226.1，上下置中（中心 437）。
    final fit = _image(tester);
    expect(fit.width, 402);

    // 整張時方向鍵不接（網頁端不攔，也不動）。
    await _press(tester, LogicalKeyboardKey.arrowLeft);
    expect(_image(tester), fit);

    // = 放大 1.5 倍、以畫面中央為中心：圖 603 寬，左右各超出 100.5；高 339.2 不到畫面，仍上下置中。
    await _press(tester, LogicalKeyboardKey.equal, character: '=');
    expect(find.text('150%'), findsOneWidget);
    var image = _image(tester);
    expect(image.width, moreOrLessEquals(603, epsilon: 0.01));
    expect(image.left, moreOrLessEquals(-100.5, epsilon: 0.01));
    expect(image.center.dy, moreOrLessEquals(437, epsilon: 0.01));

    // 左鍵一次移 80（往右看左邊）；再按一次只到圖的左緣（0），不露出黑底。
    await _press(tester, LogicalKeyboardKey.arrowLeft);
    expect(_image(tester).left, moreOrLessEquals(-20.5, epsilon: 0.01));
    await _press(tester, LogicalKeyboardKey.arrowLeft);
    expect(_image(tester).left, moreOrLessEquals(0, epsilon: 0.01));
    // 上下比畫面矮：上鍵不動。
    await _press(tester, LogicalKeyboardKey.arrowUp);
    expect(_image(tester).center.dy, moreOrLessEquals(437, epsilon: 0.01));
    // 右鍵按住（重複三次，共四次）：到圖的右緣為止。
    await _press(tester, LogicalKeyboardKey.arrowRight, repeat: 3);
    expect(_image(tester).right, moreOrLessEquals(402, epsilon: 0.01));

    // + 再放大 1.5 倍（225%），- 縮回 150%，0 回到整張。
    await _press(tester, LogicalKeyboardKey.equal, character: '+');
    expect(find.text('225%'), findsOneWidget);
    expect(_image(tester).right, greaterThanOrEqualTo(402 - 0.01));
    expect(_image(tester).left, lessThanOrEqualTo(0.01));
    await _press(tester, LogicalKeyboardKey.minus, character: '-');
    expect(find.text('150%'), findsOneWidget);
    // Shift+0 是右括號：不算。
    await _press(tester, LogicalKeyboardKey.digit0, character: ')');
    expect(find.text('150%'), findsOneWidget);
    await _press(tester, LogicalKeyboardKey.digit0, character: '0');
    expect(find.text('150%'), findsNothing);
    expect(_image(tester), fit);

    // 帶 Ctrl 也放大（網頁端不管修飾鍵，頁面不跟著縮放）；最多 8 倍，再按也停在 800%。
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await _press(tester, LogicalKeyboardKey.equal, character: '=');
    expect(find.text('150%'), findsOneWidget);
    await _press(tester, LogicalKeyboardKey.equal, character: '=', repeat: 8);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(find.text('800%'), findsOneWidget);
    // - 最少回到整張。
    await _press(tester, LogicalKeyboardKey.minus, character: '-', repeat: 8);
    expect(find.text('800%'), findsNothing);
    expect(_image(tester), rectMoreOrLessEquals(fit));

    // Esc 照舊關閉。
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _frames(tester, 400);
    expect(_named('关闭').evaluate(), isEmpty);
  });

  testWidgets('放大後拖動：停在圖的邊上，上下比畫面矮時置中，不露出旁邊的黑底', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_host(() async => _normal()), Brightness.light));
    await tester.tap(find.text('打开'));
    await _settle(tester);
    // 雙擊畫面中央：放大兩倍（804×452.2），左右各超出 201。
    final center = _image(tester).center;
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(center);
    await _frames(tester, 400);
    expect(find.text('200%'), findsOneWidget);
    expect(_image(tester).left, moreOrLessEquals(-201, epsilon: 0.01));

    // 往右下拖很遠：左緣停在畫面的左邊，上下仍置中（以前 InteractiveViewer 的範圍是整個畫面，拖得到旁邊的黑底）。
    await tester.timedDragFrom(center, const Offset(300, 250), const Duration(milliseconds: 500));
    await _frames(tester, 600);
    var image = _image(tester);
    expect(image.left, moreOrLessEquals(0, epsilon: 0.01));
    expect(image.center.dy, moreOrLessEquals(437, epsilon: 0.01));
    // 往左上甩：右緣停在畫面的右邊（放開的慣性也不會越過）。
    await tester.fling(find.byType(InteractiveViewer), const Offset(-500, -300), 2000);
    await _frames(tester, 1200);
    image = _image(tester);
    expect(image.right, moreOrLessEquals(402, epsilon: 0.01));
    expect(image.center.dy, moreOrLessEquals(437, epsilon: 0.01));

    // 雙指縮小不能比整張小（網頁端 MIN 1）。
    final a = await tester.startGesture(const Offset(150, 437));
    final b = await tester.startGesture(const Offset(250, 437));
    for (var i = 1; i <= 10; i++) {
      await a.moveTo(Offset(150.0 + i * 4.5, 437));
      await b.moveTo(Offset(250.0 - i * 4.5, 437));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await a.up();
    await b.up();
    await _frames(tester, 600);
    image = _image(tester);
    expect(image.width, moreOrLessEquals(402, epsilon: 0.01));
    expect(image.left, moreOrLessEquals(0, epsilon: 0.01));
    expect(image.center.dy, moreOrLessEquals(437, epsilon: 0.01));
  });

  for (final brightness in Brightness.values) {
    testWidgets('電腦：關閉鍵 40 見方、離邊 12，提示高 30、字 12；滑過時底色變深，Tab 移得到（${brightness.name}）', (tester) async {
      desktopView(tester);
      await tester.pumpWidget(desktopWrap(_host(() async => _normal()), brightness));
      await tester.tap(find.text('打开'));
      await _settle(tester);
      // 網頁端（1280×860）：關閉鍵 [1228,12 40×40]，提示高 30、離底 18，字 12（以前照觸控的大小再放大 14/13：43、12.9）。
      expect(tester.getRect(_named('关闭')), rectMoreOrLessEquals(const Rect.fromLTWH(1228, 12, 40, 40)));
      final hint = find.text('滚轮缩放 · 双击放大');
      final pill = tester.getRect(find.ancestor(of: hint, matching: find.byType(AnimatedContainer)));
      expect(pill.height, moreOrLessEquals(30, epsilon: 0.01));
      expect(pill.bottom, moreOrLessEquals(860 - 18, epsilon: 0.01));
      expect(
        tester.renderObject<RenderParagraph>(hint).text.style!.fontSize! * 14 / 13,
        moreOrLessEquals(12, epsilon: 0.01),
      );

      Color fill() =>
          (tester
                      .widget<AnimatedContainer>(
                        find.descendant(of: _named('关闭'), matching: find.byType(AnimatedContainer)),
                      )
                      .decoration!
                  as BoxDecoration)
              .color!;
      expect(fill(), const Color(0x9e15151a));
      // 滑過：底換成 oklch(0.2 0.01 285 / 0.8)，游標是手指。
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(640, 700));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(const Offset(1248, 32));
      await _frames(tester, 200);
      expect(fill(), const Color(0xcc15151a));
      expect(_cursor(), SystemMouseCursors.click);

      // 放大（滾輪以外的鍵盤），Tab 移到關閉鍵、再到倍數（網頁端照 DOM：關閉、倍數）；Enter 按倍數回到整張。
      await _press(tester, LogicalKeyboardKey.equal, character: '=');
      expect(find.text('150%'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/image_viewer_desktop_${brightness.name}.png'),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await _frames(tester, 300);
      expect(find.text('150%'), findsNothing);
      // 焦點在按鈕上時仍接看圖的鍵（網頁端的 keydown 冒泡到對話框）。
      await _press(tester, LogicalKeyboardKey.equal, character: '=');
      expect(find.text('150%'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _frames(tester, 400);
      expect(_named('关闭').evaluate(), isEmpty);
    });
  }

  testWidgets('SVG：對話裡的放大到整張放得下、襯格子底；右側欄「文件」的照原本的大小、襯深色底', (tester) async {
    desktopView(tester);
    await tester.pumpWidget(desktopWrap(_host(() async => _svg), Brightness.light));
    await tester.tap(find.text('打开'));
    await _settle(tester);
    // 對話裡的（網頁端給 vector、backdrop）：1280×860 四邊留 40，放大到 1200×600。
    var svg = tester.getRect(_picture);
    expect(svg.width, moreOrLessEquals(1200, epsilon: 0.01));
    expect(svg.height, moreOrLessEquals(600, epsilon: 0.01));
    expect(find.byWidgetPredicate((w) => w is CustomPaint && w.painter is Checkerboard), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _frames(tester, 400);

    await tester.pumpWidget(desktopWrap(_host(() async => _svg, vector: false), Brightness.light));
    await tester.tap(find.text('打开'));
    await _settle(tester);
    // 右側欄的（網頁端不給）：照原本的 200×100，置中，沒有格子底。
    svg = tester.getRect(_picture);
    expect(svg, rectMoreOrLessEquals(Rect.fromCenter(center: const Offset(640, 430), width: 200, height: 100)));
    expect(find.byWidgetPredicate((w) => w is CustomPaint && w.painter is Checkerboard), findsNothing);
    // 鍵盤也能縮放：放大兩次 225%，比畫面小的兩軸都置中。
    await _press(tester, LogicalKeyboardKey.equal, character: '=', repeat: 1);
    expect(find.text('225%'), findsOneWidget);
    svg = tester.getRect(_picture);
    expect(svg.center, offsetMoreOrLessEquals(const Offset(640, 430)));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _frames(tester, 400);
  });
}
