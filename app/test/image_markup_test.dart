// 圖片標注（lib/pages/session/image_markup.dart）：讀圖、畫筆與形狀跟著手指、文字、撤銷與重做、放棄的確認、完成時
// 交出畫好的圖（PNG 照原格式、JPEG 照原格式）、上傳失敗寫在畫面上（輸入卡的小膠囊見 composer_pills_test.dart）。
// 解碼與畫成圖要真的時間：在 tester.runAsync 裡等。
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/pages/session/image_markup.dart';

import 'login_test.dart' show phone, wrap;

/// 一張 600×400 的假截圖：淺灰底，上面一條深色的標題列與兩塊色塊。
Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(const Rect.fromLTWH(0, 0, 600, 400), Paint()..color = const Color(0xffeef0f3));
  canvas.drawRect(const Rect.fromLTWH(0, 0, 600, 56), Paint()..color = const Color(0xff2b2f36));
  canvas.drawRect(const Rect.fromLTWH(40, 100, 240, 120), Paint()..color = const Color(0xff7c8cff));
  canvas.drawRect(const Rect.fromLTWH(320, 100, 240, 240), Paint()..color = const Color(0xffffffff));
  final image = await recorder.endRecording().toImage(600, 400);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

typedef _Done = ({Uint8List bytes, String name, String type});

/// 等真的非同步工作（解碼、畫成圖、編碼）做完：每次讓出 30 毫秒再往前畫 30 毫秒（淡入的過場也跟著走完：透明度還是 0
/// 時底下沒有無障礙節點），直到 [until] 成立。
Future<void> _settle(WidgetTester tester, bool Function() until) async {
  for (var round = 0; round < 100 && !until(); round++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump(const Duration(milliseconds: 30));
  }
  expect(until(), isTrue);
}

/// 打開標注（[name] 是原檔名），等圖讀好。
Future<List<_Done>> _open(WidgetTester tester, {String name = 'shot-1a2b3c.png', Object? fail}) async {
  await phone(tester);
  final png = (await tester.runAsync(_png))!;
  final done = <_Done>[];
  await tester.pumpWidget(
    wrap(
      Builder(
        builder: (context) => Center(
          child: GestureDetector(
            onTap: () => showImageMarkup(
              context,
              load: () async => png,
              name: name,
              onDone: (bytes, name, type) async {
                if (fail != null) throw fail;
                done.add((bytes: bytes, name: name, type: type));
              },
            ),
            child: const Text('打开'),
          ),
        ),
      ),
      Brightness.light,
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pump();
  await _settle(
    tester,
    () => find.bySemanticsLabel('图片').evaluate().isNotEmpty || find.text('无法读取图片').evaluate().isNotEmpty,
  );
  expect(find.text('无法读取图片'), findsNothing);
  await tester.pump(const Duration(milliseconds: 300));
  return done;
}

/// 圖在畫面上的範圍。
Rect _picture(WidgetTester tester) => tester.getRect(find.bySemanticsLabel('图片'));

/// 在圖上從 [from] 拖到 [to]（圖的比例位置），中間經過幾個點。
Future<void> _drag(WidgetTester tester, Offset from, Offset to, {List<Offset> through = const []}) async {
  final box = _picture(tester);
  Offset at(Offset ratio) => box.topLeft + Offset(box.width * ratio.dx, box.height * ratio.dy);
  final gesture = await tester.startGesture(at(from));
  await tester.pump();
  for (final point in [...through, to]) {
    await gesture.moveTo(at(point));
    await tester.pump();
  }
  await gesture.up();
  await tester.pump();
}

bool _enabled(WidgetTester tester, String label) =>
    tester.getSemantics(find.bySemanticsLabel(label)).flagsCollection.isEnabled.toString().endsWith('isTrue');

void main() {
  testWidgets('打開：上面取消、标注、完成，整張圖放進中間，下面工具（画笔選著）、顏色（红色選著）、撤銷與重做', (tester) async {
    await _open(tester);
    expect(find.text('标注'), findsOneWidget);
    final box = _picture(tester);
    // 402 寬的手機：左右各留 12，600×400 的圖縮成 378×252。
    expect(box.size, const Size(378, 252));
    expect(_enabled(tester, '撤销'), isFalse);
    expect(_enabled(tester, '重做'), isFalse);
    await expectLater(find.byType(ImageMarkup), matchesGoldenFile('goldens/image_markup.png'));
  });

  testWidgets('畫筆、方框、箭頭、文字；撤銷與重做；完成時交出原格式的 PNG（畫布大小）', (tester) async {
    final done = await _open(tester);
    await _drag(
      tester,
      const Offset(0.1, 0.7),
      const Offset(0.4, 0.8),
      through: [const Offset(0.2, 0.9), const Offset(0.3, 0.75)],
    );
    expect(_enabled(tester, '撤销'), isTrue);
    await tester.tap(find.bySemanticsLabel('方框'));
    await tester.pump();
    await _drag(tester, const Offset(0.5, 0.2), const Offset(0.95, 0.6));
    // 拖不到 4 像素的形狀當成誤觸。
    await _drag(tester, const Offset(0.5, 0.5), const Offset(0.501, 0.501));
    await tester.tap(find.bySemanticsLabel('箭头'));
    await tester.tap(find.bySemanticsLabel('黄色'));
    await tester.pump();
    await _drag(tester, const Offset(0.1, 0.1), const Offset(0.45, 0.35));
    // 文字：點哪裡寫在哪裡，打字時上面浮著輸入框。
    await tester.tap(find.bySemanticsLabel('文字'));
    await tester.tap(find.bySemanticsLabel('白色'));
    await tester.pump();
    final box = _picture(tester);
    await tester.tapAt(box.topLeft + Offset(box.width * 0.55, box.height * 0.7));
    await tester.pump();
    expect(find.text('输入文字；点图片换位置'), findsOneWidget);
    expect(_enabled(tester, '好'), isFalse);
    await tester.enterText(find.byType(EditableText), '这里对不齐');
    await tester.pump();
    expect(_enabled(tester, '好'), isTrue);
    // 換工具、顏色的過場（150 毫秒）走完再截。
    await tester.pump(const Duration(milliseconds: 200));
    await expectLater(find.byType(ImageMarkup), matchesGoldenFile('goldens/image_markup_marks.png'));
    await tester.tap(find.bySemanticsLabel('好'));
    await tester.pump();
    expect(find.text('输入文字；点图片换位置'), findsNothing);
    // 撤銷拿掉最後一筆（文字），重做放回去。
    await tester.tap(find.bySemanticsLabel('撤销'));
    await tester.pump();
    expect(_enabled(tester, '重做'), isTrue);
    await tester.tap(find.bySemanticsLabel('重做'));
    await tester.pump();
    expect(_enabled(tester, '重做'), isFalse);
    await tester.tap(find.bySemanticsLabel('完成'));
    await tester.pump();
    await _settle(tester, () => done.isNotEmpty);
    await tester.pumpAndSettle();
    expect((done.single.name, done.single.type), ('shot-标注.png', 'image/png'));
    final size = await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(done.single.bytes);
      final frame = await codec.getNextFrame();
      return Size(frame.image.width.toDouble(), frame.image.height.toDouble());
    });
    expect(size, const Size(600, 400));
    expect(find.byType(ImageMarkup), findsNothing);
  });

  testWidgets('原圖是 JPEG：標好的照樣存成 JPEG', (tester) async {
    final done = await _open(tester, name: 'IMG_0001-1a2b3c.JPG');
    await _drag(tester, const Offset(0.2, 0.2), const Offset(0.8, 0.8));
    await tester.tap(find.bySemanticsLabel('完成'));
    await tester.pump();
    await _settle(tester, () => done.isNotEmpty);
    await tester.pumpAndSettle();
    expect((done.single.name, done.single.type), ('IMG_0001-标注.jpg', 'image/jpeg'));
    expect(done.single.bytes.sublist(0, 2), [0xff, 0xd8]);
  });

  testWidgets('上傳失敗：照後端說的寫在畫面上，留在標注裡', (tester) async {
    await _open(tester, fail: const ApiError('文件太大', 413));
    await _drag(tester, const Offset(0.2, 0.2), const Offset(0.8, 0.8));
    await tester.tap(find.bySemanticsLabel('完成'));
    await tester.pump();
    await _settle(tester, () => find.text('文件太大').evaluate().isNotEmpty);
    expect(find.byType(ImageMarkup), findsOneWidget);
    expect(_enabled(tester, '完成'), isTrue);
  });

  testWidgets('沒畫東西：取消、完成都直接關上，什麼都不交出', (tester) async {
    final done = await _open(tester);
    await tester.tap(find.bySemanticsLabel('完成'));
    await tester.pumpAndSettle();
    expect(find.byType(ImageMarkup), findsNothing);
    expect(done, isEmpty);
  });

  testWidgets('畫了東西才取消：先問「放弃这些标注？」，「继续标注」回去，「放弃」關上', (tester) async {
    final done = await _open(tester);
    await _drag(tester, const Offset(0.2, 0.2), const Offset(0.8, 0.8));
    await tester.tap(find.bySemanticsLabel('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('放弃这些标注？'), findsOneWidget);
    await expectLater(find.byType(ImageMarkup), matchesGoldenFile('goldens/image_markup_confirm.png'));
    await tester.tap(find.bySemanticsLabel('继续标注'));
    await tester.pump();
    expect(find.text('放弃这些标注？'), findsNothing);
    await tester.tap(find.bySemanticsLabel('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.bySemanticsLabel('放弃'));
    await tester.pumpAndSettle();
    expect(find.byType(ImageMarkup), findsNothing);
    expect(done, isEmpty);
  });
}
