// 看圖點圖片以外的黑底關閉（ui/image_viewer.dart，對應網頁端 web/src/ImageViewer.tsx 的 tap 與 onPointerUp）：
// - 沒放大時點黑底立刻關閉（不等雙擊的時間）；還在載入、讀不到時點哪裡都關（網頁端還沒量到圖的大小，onImage 一律不算）。
// - 不關的：點到圖本身（含邊上）、放大時點黑底、拖動之後放開（移動 8 以上）、雙指縮放之後放開（含剩下那一指）、
//   300ms 內 30 以內的第二下（是雙擊）、滑鼠的右鍵；電腦上滑鼠拖動也不算上下滑（網頁端只給手指）。
// - 關閉的過場裡再點黑底不會多退一頁。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/ui/image_viewer.dart';

import 'composer_test.dart' show phone;
import 'inspector_test.dart' show desktopView, desktopWrap;
import 'login_test.dart' show wrap;

Uint8List _normal() => File('test/fixtures/normal.png').readAsBytesSync();

/// 一頁上面一顆「打开」鍵：按了看圖。
Widget _host(Future<Uint8List> Function() load) => Builder(
  builder: (context) => Center(
    child: GestureDetector(
      onTap: () => showImageViewer(context, load: load, label: 'shot.png'),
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

/// 一幀一幀往前推。
Future<void> _frames(WidgetTester tester, int ms) async {
  for (var i = 0; i < ms ~/ 20; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

bool _open() =>
    find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == '关闭').evaluate().isNotEmpty;

/// 打開看圖（手機 402×874：640×360 的圖整張是 402×226.1，上下置中，上緣約 323.9、下緣約 550.1）。
Future<void> _openPhone(WidgetTester tester, {Future<Uint8List> Function()? load}) async {
  await phone(tester);
  await tester.pumpWidget(wrap(_host(load ?? () async => _normal()), Brightness.light));
  await tester.tap(find.text('打开'));
  await _settle(tester);
  expect(_open(), isTrue);
}

/// 等過雙擊的時間（下一下不會被當成雙擊的第二下），動畫也跑完。
Future<void> _rest(WidgetTester tester) => _frames(tester, 400);

void main() {
  testWidgets('沒放大時點黑底：立刻關閉（上面、下面、左右都算）', (tester) async {
    for (final at in const [Offset(200, 150), Offset(200, 750)]) {
      await _openPhone(tester);
      await tester.tapAt(at);
      // 不等雙擊的 300ms：關閉的過場（160ms）跑完就關了。
      await _frames(tester, 200);
      expect(_open(), isFalse, reason: '$at');
      expect(find.text('打开'), findsOneWidget);
    }
  });

  testWidgets('點到圖本身（含邊上）不關；300ms 內 30 以內再點一下是雙擊（放大），不關', (tester) async {
    await _openPhone(tester);
    final image = tester.getRect(find.byType(Image));
    for (final at in [image.center, image.topLeft + const Offset(1, 1), image.bottomRight - const Offset(1, 1)]) {
      await tester.tapAt(at);
      await _rest(tester);
      expect(_open(), isTrue, reason: '$at');
    }
    // 第一下在圖的下緣裡面、第二下 20 以外落在黑底：還是雙擊，放大到 200%。
    final edge = Offset(image.center.dx, image.bottom - 4);
    await tester.tapAt(edge);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(edge + const Offset(0, 20));
    await _rest(tester);
    expect(_open(), isTrue);
    expect(find.text('200%'), findsOneWidget);
  });

  testWidgets('放大時點黑底不關（放大後圖比畫面寬，上下的黑底照樣不關）', (tester) async {
    await _openPhone(tester);
    final center = tester.getRect(find.byType(Image)).center;
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(center);
    await _rest(tester);
    expect(find.text('200%'), findsOneWidget);
    // 兩倍時圖高 452.2、上緣約 210.9：最上面那一段還是黑底。
    expect(tester.getRect(find.byType(Image)).top, greaterThan(150));
    await tester.tapAt(const Offset(200, 120));
    await _rest(tester);
    expect(_open(), isTrue);
    expect(find.text('200%'), findsOneWidget);
    // 回到整張之後再點黑底就關。
    await tester.tap(find.text('200%'));
    await _rest(tester);
    await tester.tapAt(const Offset(200, 120));
    await _frames(tester, 200);
    expect(_open(), isFalse);
  });

  testWidgets('在黑底上拖動之後放開不關（左右拖、上下拖不到 110 彈回）', (tester) async {
    await _openPhone(tester);
    await tester.timedDragFrom(const Offset(200, 150), const Offset(60, 0), const Duration(milliseconds: 400));
    await _rest(tester);
    expect(_open(), isTrue);
    await tester.timedDragFrom(const Offset(200, 750), const Offset(0, -40), const Duration(milliseconds: 400));
    await _rest(tester);
    expect(_open(), isTrue);
    // 移動不到 8 還算點擊：關閉。
    final gesture = await tester.startGesture(const Offset(200, 150));
    await gesture.moveBy(const Offset(5, 0));
    await tester.pump(const Duration(milliseconds: 30));
    await gesture.up();
    await _frames(tester, 200);
    expect(_open(), isFalse);
  });

  testWidgets('在黑底上雙指縮放之後放開不關（先放開的、剩下的那一指都不算點擊）', (tester) async {
    await _openPhone(tester);
    // 捏小（停在整張）：兩指一起放開。
    var a = await tester.startGesture(const Offset(150, 150));
    var b = await tester.startGesture(const Offset(250, 150));
    for (var i = 1; i <= 6; i++) {
      await a.moveTo(Offset(150.0 + i * 5, 150));
      await b.moveTo(Offset(250.0 - i * 5, 150));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await a.up();
    await b.up();
    await _rest(tester);
    expect(_open(), isTrue);
    // 只是兩指按下、沒移動，先後放開。
    a = await tester.startGesture(const Offset(150, 750));
    b = await tester.startGesture(const Offset(250, 750));
    await tester.pump(const Duration(milliseconds: 30));
    await b.up();
    await tester.pump(const Duration(milliseconds: 30));
    await a.up();
    await _rest(tester);
    expect(_open(), isTrue);
  });

  testWidgets('還在載入、讀不到時點哪裡都關（網頁端還沒量到圖）', (tester) async {
    final loading = Completer<Uint8List>();
    await phone(tester);
    await tester.pumpWidget(wrap(_host(() => loading.future), Brightness.light));
    await tester.tap(find.text('打开'));
    await _frames(tester, 200);
    await tester.tapAt(const Offset(201, 437));
    await _frames(tester, 200);
    expect(_open(), isFalse);

    await _openPhone(tester, load: () async => throw StateError('读不到'));
    expect(find.text('图片无法显示'), findsOneWidget);
    await tester.tapAt(const Offset(201, 437));
    await _frames(tester, 200);
    expect(_open(), isFalse);
    loading.complete(_normal());
  });

  testWidgets('關閉的過場裡再點黑底不會多退一頁', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => Center(
            child: GestureDetector(
              onTap: () => Navigator.of(context).push(
                PageRouteBuilder<void>(
                  pageBuilder: (context, _, _) => ColoredBox(
                    color: const Color(0xffffffff),
                    child: Column(children: [const Text('第二页'), _host(() async => _normal())]),
                  ),
                ),
              ),
              child: const SizedBox(width: 120, height: 40, child: Text('下一页')),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.text('下一页'));
    await _frames(tester, 400);
    await tester.tap(find.text('打开'));
    await _settle(tester);
    await tester.tapAt(const Offset(200, 150));
    await tester.pump(const Duration(milliseconds: 40));
    await tester.tapAt(const Offset(200, 750));
    await _rest(tester);
    expect(_open(), isFalse);
    expect(find.text('第二页'), findsOneWidget);
  });

  testWidgets('電腦：滑鼠點黑底關閉；右鍵不關；滑鼠上下拖不算上下滑', (tester) async {
    desktopView(tester);
    await tester.pumpWidget(desktopWrap(_host(() async => _normal()), Brightness.light));
    await tester.tap(find.text('打开'));
    await _settle(tester);
    // 1280×860：640×360 的圖照原本的大小置中（上緣 250）。
    expect(tester.getRect(find.byType(Image)).top, moreOrLessEquals(250, epsilon: 0.01));
    // 右鍵不算點擊。
    await tester.tapAt(const Offset(640, 100), kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await _rest(tester);
    expect(_open(), isTrue);
    // 滑鼠往下拖 300（網頁端不換成上下滑，也不關）。
    final mouse = await tester.startGesture(const Offset(640, 100), kind: PointerDeviceKind.mouse);
    for (var i = 1; i <= 10; i++) {
      await mouse.moveBy(const Offset(0, 30));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await mouse.up();
    await _rest(tester);
    expect(_open(), isTrue);
    expect(tester.getRect(find.byType(Image)).top, moreOrLessEquals(250, epsilon: 0.01));
    // 點圖不關，點黑底關。
    await tester.tapAt(const Offset(640, 430), kind: PointerDeviceKind.mouse);
    await _rest(tester);
    expect(_open(), isTrue);
    await tester.tapAt(const Offset(640, 100), kind: PointerDeviceKind.mouse);
    await _frames(tester, 200);
    expect(_open(), isFalse);
  });
}
