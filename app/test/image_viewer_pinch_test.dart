// 看圖的雙指縮放（ui/image_viewer.dart）：點開後第一次捏合就要能縮放，不必先雙擊。單張與多圖畫廊各跑一次，指法含對稱張開、
// 只有一指移動、先後落下、垂直、斜向、帶一點轉動，以及第一指先滑一小段（已經在切頁或上下滑）才落下第二指。另外釘住：以兩指
// 中心為基準、1–8 倍、捏合途中放開一指不算點擊也不切頁、縮回一倍後可以立即切頁，先前單指拖動的慣性不會把圖拉回去，以及滾輪、
// 雙擊、下滑與點黑底照舊。
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/ui/image_viewer.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;

Uint8List _normal() => File('test/fixtures/normal.png').readAsBytesSync();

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

/// 打開看圖（手機 402×874：640×360 的圖整張是 402×226.1，上下置中，中心 437）。多圖時停在三張的第二張，左右都能切頁。
Future<void> _open(WidgetTester tester, {required bool gallery}) async {
  await phone(tester);
  final entries = [
    for (var i = 1; i <= (gallery ? 3 : 1); i++) ImageViewerEntry(load: () async => _normal(), label: '图 $i'),
  ];
  await tester.pumpWidget(
    wrap(
      Builder(
        builder: (context) => Center(
          child: GestureDetector(
            onTap: () => showImageViewer(context, gallery: entries, initialIndex: gallery ? 1 : 0),
            child: const SizedBox(width: 120, height: 40, child: Text('打开')),
          ),
        ),
      ),
      Brightness.light,
    ),
  );
  await tester.tap(find.text('打开'));
  await _settle(tester);
  expect(_opened(), isTrue);
  expect(_image(tester).width, 402);
}

bool _opened() =>
    find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == '关闭').evaluate().isNotEmpty;

/// 目前這一張圖在畫面上的位置（含縮放與平移）。
Rect _image(WidgetTester tester) =>
    tester.getRect(find.descendant(of: find.byType(InteractiveViewer), matching: find.byType(Image)));

double _scale(WidgetTester tester) => _image(tester).width / 402;

/// 兩指各走一段：[from] 到 [to]，分十步，一步一幀。
Future<void> _spread(
  WidgetTester tester,
  (TestGesture, TestGesture) fingers, {
  required (Offset, Offset) from,
  required (Offset, Offset) to,
}) async {
  for (var i = 1; i <= 10; i++) {
    await fingers.$1.moveTo(Offset.lerp(from.$1, to.$1, i / 10)!);
    await fingers.$2.moveTo(Offset.lerp(from.$2, to.$2, i / 10)!);
    await tester.pump(const Duration(milliseconds: 16));
  }
}

/// 一種指法：第一指落在 [lead]，滑到 [from] 的第一個位置，等 [gap] 之後第二指落下，再各自走到 [to]。
typedef _Way = ({String name, Offset? lead, int gap, (Offset, Offset) from, (Offset, Offset) to});

const _ways = <_Way>[
  (
    name: '對稱張開',
    lead: null,
    gap: 0,
    from: (Offset(161, 437), Offset(241, 437)),
    to: (Offset(121, 437), Offset(281, 437)),
  ),
  (
    name: '只有一指移動',
    lead: null,
    gap: 0,
    from: (Offset(121, 437), Offset(201, 437)),
    to: (Offset(121, 437), Offset(301, 437)),
  ),
  (
    name: '先後落下',
    lead: null,
    gap: 120,
    from: (Offset(161, 437), Offset(241, 437)),
    to: (Offset(121, 437), Offset(281, 437)),
  ),
  (
    name: '垂直張開',
    lead: null,
    gap: 0,
    from: (Offset(201, 397), Offset(201, 477)),
    to: (Offset(201, 337), Offset(201, 537)),
  ),
  (
    name: '斜向張開',
    lead: null,
    gap: 0,
    from: (Offset(171, 467), Offset(231, 407)),
    to: (Offset(121, 517), Offset(281, 357)),
  ),
  (
    name: '張開時帶一點轉動',
    lead: null,
    gap: 0,
    from: (Offset(161, 437), Offset(241, 437)),
    to: (Offset(131, 507), Offset(271, 367)),
  ),
  (
    name: '第一指先橫滑一小段',
    lead: Offset(201, 437),
    gap: 32,
    from: (Offset(151, 437), Offset(231, 437)),
    to: (Offset(111, 437), Offset(271, 437)),
  ),
  (
    name: '第一指先下滑一小段',
    lead: Offset(161, 397),
    gap: 32,
    from: (Offset(161, 447), Offset(241, 447)),
    to: (Offset(121, 447), Offset(281, 447)),
  ),
];

void main() {
  for (final gallery in const [false, true]) {
    final kind = gallery ? '多圖' : '單張';

    for (final way in _ways) {
      testWidgets('$kind，點開後第一次捏合就放大：${way.name}', (tester) async {
        await _open(tester, gallery: gallery);
        final a = await tester.startGesture(way.lead ?? way.from.$1);
        final lead = way.lead;
        if (lead != null) {
          for (var i = 1; i <= 5; i++) {
            await a.moveTo(Offset.lerp(lead, way.from.$1, i / 5)!);
            await tester.pump(const Duration(milliseconds: 16));
          }
        }
        if (way.gap > 0) await _frames(tester, way.gap);
        final b = await tester.startGesture(way.from.$2);
        await _spread(tester, (a, b), from: way.from, to: way.to);
        await _frames(tester, 500);

        // 不等移動門檻：放大的倍數就是兩指距離的比例。
        final expected = (way.to.$2 - way.to.$1).distance / (way.from.$2 - way.from.$1).distance;
        expect(_scale(tester), greaterThan(1.3), reason: '第一次捏合沒有放大');
        expect(_scale(tester), moreOrLessEquals(expected, epsilon: 0.01));
        expect(find.text('${(expected * 100).round()}%'), findsOneWidget);

        await a.up();
        await b.up();
        await _frames(tester, 600);
        expect(_opened(), isTrue);
        expect(_scale(tester), moreOrLessEquals(expected, epsilon: 0.01));
        if (gallery) expect(find.text('2 / 3'), findsOneWidget);
        // 沒停在切到一半、滑到一半的位置：圖左右撐滿畫面，上下比畫面矮時置中。
        final image = _image(tester);
        expect(image.left, lessThanOrEqualTo(0.01));
        expect(image.right, greaterThanOrEqualTo(402 - 0.01));
        expect(image.center.dy, moreOrLessEquals(437, epsilon: 0.01));
      });
    }

    testWidgets('$kind：以兩指中心為基準縮放，兩指一起移動時圖跟著平移', (tester) async {
      await _open(tester, gallery: gallery);
      final a = await tester.startGesture(const Offset(110, 437));
      final b = await tester.startGesture(const Offset(190, 437));
      // 中心 150，距離 80 → 240（三倍）：圖上 150 那一點不動，左緣在 150 - 150×3 = -300。
      await _spread(
        tester,
        (a, b),
        from: (const Offset(110, 437), const Offset(190, 437)),
        to: (const Offset(30, 437), const Offset(270, 437)),
      );
      expect(_scale(tester), moreOrLessEquals(3, epsilon: 0.01));
      expect(_image(tester).left, moreOrLessEquals(-300, epsilon: 0.5));
      // 兩指同時往右 60：倍數不變，圖跟著往右 60。
      await _spread(
        tester,
        (a, b),
        from: (const Offset(30, 437), const Offset(270, 437)),
        to: (const Offset(90, 437), const Offset(330, 437)),
      );
      expect(_scale(tester), moreOrLessEquals(3, epsilon: 0.01));
      expect(_image(tester).left, moreOrLessEquals(-240, epsilon: 0.5));
      await a.up();
      await b.up();
      await _frames(tester, 600);
      expect(_image(tester).left, moreOrLessEquals(-240, epsilon: 0.5));
    });

    testWidgets('$kind：最多 8 倍，不能比整張小', (tester) async {
      await _open(tester, gallery: gallery);
      var a = await tester.startGesture(const Offset(191, 437));
      var b = await tester.startGesture(const Offset(211, 437));
      await _spread(
        tester,
        (a, b),
        from: (const Offset(191, 437), const Offset(211, 437)),
        to: (const Offset(11, 437), const Offset(391, 437)),
      );
      await a.up();
      await b.up();
      await _frames(tester, 400);
      expect(find.text('800%'), findsOneWidget);
      a = await tester.startGesture(const Offset(11, 437));
      b = await tester.startGesture(const Offset(391, 437));
      await _spread(
        tester,
        (a, b),
        from: (const Offset(11, 437), const Offset(391, 437)),
        to: (const Offset(196, 437), const Offset(206, 437)),
      );
      await a.up();
      await b.up();
      await _frames(tester, 400);
      expect(_image(tester).width, moreOrLessEquals(402, epsilon: 0.01));
      expect(_image(tester).center.dy, moreOrLessEquals(437, epsilon: 0.01));
      expect(_opened(), isTrue);
    });

    testWidgets('$kind：捏合途中放開一指，剩下那一指只平移：不算點擊、不切頁、不關閉', (tester) async {
      await _open(tester, gallery: gallery);
      final a = await tester.startGesture(const Offset(161, 437));
      final b = await tester.startGesture(const Offset(241, 437));
      await _spread(
        tester,
        (a, b),
        from: (const Offset(161, 437), const Offset(241, 437)),
        to: (const Offset(121, 437), const Offset(281, 437)),
      );
      expect(_scale(tester), moreOrLessEquals(2, epsilon: 0.01));
      final before = _image(tester);
      await b.up();
      await tester.pump(const Duration(milliseconds: 16));
      // 放開時不跳動；剩下的那一指往右 30，圖跟著往右 30。
      expect(_image(tester), rectMoreOrLessEquals(before, epsilon: 0.01));
      for (var i = 0; i < 5; i++) {
        await a.moveBy(const Offset(6, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(_image(tester).left, moreOrLessEquals(before.left + 30, epsilon: 0.01));
      // 再往左、往下甩很遠：停在圖的邊上。
      for (var i = 0; i < 10; i++) {
        await a.moveBy(const Offset(-60, 40));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await a.up();
      await _frames(tester, 800);
      expect(_opened(), isTrue);
      expect(_scale(tester), moreOrLessEquals(2, epsilon: 0.01));
      expect(_image(tester).right, moreOrLessEquals(402, epsilon: 0.01));
      if (gallery) expect(find.text('2 / 3'), findsOneWidget);
    });

    testWidgets('$kind：沒放大時放開一指，剩下那一指怎麼滑都不關閉、不切頁', (tester) async {
      await _open(tester, gallery: gallery);
      for (final step in const [Offset(0, 30), Offset(-30, 0)]) {
        final a = await tester.startGesture(const Offset(161, 437));
        final b = await tester.startGesture(const Offset(241, 437));
        await tester.pump(const Duration(milliseconds: 30));
        await b.up();
        for (var i = 0; i < 10; i++) {
          await a.moveBy(step);
          await tester.pump(const Duration(milliseconds: 16));
        }
        await a.up();
        await _frames(tester, 600);
        expect(_opened(), isTrue);
        expect(_image(tester), rectMoreOrLessEquals(Rect.fromLTWH(0, 437 - 402 * 360 / 640 / 2, 402, 402 * 360 / 640)));
        if (gallery) expect(find.text('2 / 3'), findsOneWidget);
      }
    });

    testWidgets('$kind：先前單指拖動的慣性，不會在捏合之後把圖拉回去', (tester) async {
      await _open(tester, gallery: gallery);
      var a = await tester.startGesture(const Offset(161, 437));
      var b = await tester.startGesture(const Offset(241, 437));
      await _spread(
        tester,
        (a, b),
        from: (const Offset(161, 437), const Offset(241, 437)),
        to: (const Offset(41, 437), const Offset(361, 437)),
      );
      await a.up();
      await b.up();
      await _frames(tester, 400);
      expect(_scale(tester), moreOrLessEquals(4, epsilon: 0.01));
      // 單指快速拖動途中落下第二指，兩指都不再移動就放開。
      a = await tester.startGesture(const Offset(201, 437));
      for (var i = 0; i < 6; i++) {
        await a.moveBy(const Offset(20, 0), timeStamp: Duration(milliseconds: 16 * (i + 1)));
        await tester.pump(const Duration(milliseconds: 16));
      }
      b = await tester.startGesture(const Offset(121, 437));
      await tester.pump(const Duration(milliseconds: 16));
      final held = _image(tester);
      await a.up();
      await b.up();
      await _frames(tester, 1200);
      expect(_image(tester), rectMoreOrLessEquals(held, epsilon: 0.01));
      // 之後的單指拖動照舊。
      a = await tester.startGesture(const Offset(201, 437));
      for (var i = 0; i < 6; i++) {
        await a.moveBy(const Offset(-10, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(_image(tester).left, lessThan(held.left - 20));
      await a.up();
      await _frames(tester, 600);
    });

    testWidgets('$kind：滾輪照舊縮放，捏合過之後也接得上', (tester) async {
      await _open(tester, gallery: gallery);
      Future<void> wheel(double dy) async {
        await tester.sendEventToBinding(
          PointerScrollEvent(position: const Offset(201, 437), scrollDelta: Offset(0, dy)),
        );
        await tester.pump();
      }

      // 往上捲 400 放大 e^0.88 倍，捲回來是整張。
      await wheel(-400);
      expect(_scale(tester), moreOrLessEquals(math.exp(0.88), epsilon: 0.01));
      await wheel(400);
      expect(_scale(tester), moreOrLessEquals(1, epsilon: 0.01));
      final a = await tester.startGesture(const Offset(161, 437));
      final b = await tester.startGesture(const Offset(241, 437));
      await _spread(
        tester,
        (a, b),
        from: (const Offset(161, 437), const Offset(241, 437)),
        to: (const Offset(121, 437), const Offset(281, 437)),
      );
      await a.up();
      await b.up();
      await _frames(tester, 400);
      await wheel(-400);
      expect(_scale(tester), moreOrLessEquals(2 * math.exp(0.88), epsilon: 0.01));
    });
  }

  testWidgets('多圖：雙擊放大與還原、下滑關閉、點黑底關閉都照舊', (tester) async {
    await _open(tester, gallery: true);
    Future<void> doubleTap() async {
      await tester.tapAt(const Offset(201, 437));
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tapAt(const Offset(201, 437));
      await _frames(tester, 400);
    }

    await doubleTap();
    expect(find.text('200%'), findsOneWidget);
    await doubleTap();
    expect(_scale(tester), moreOrLessEquals(1, epsilon: 0.01));
    await tester.timedDragFrom(const Offset(200, 400), const Offset(0, 60), const Duration(milliseconds: 600));
    await _frames(tester, 400);
    expect(_opened(), isTrue);
    await tester.timedDragFrom(const Offset(200, 400), const Offset(0, 180), const Duration(milliseconds: 600));
    await _frames(tester, 400);
    expect(_opened(), isFalse);

    await _open(tester, gallery: true);
    await tester.tapAt(const Offset(200, 150));
    await _frames(tester, 400);
    expect(_opened(), isFalse);
  });

  testWidgets('多圖：捏合縮回一倍後，可以立即左右切頁', (tester) async {
    await _open(tester, gallery: true);
    final a = await tester.startGesture(const Offset(161, 437));
    final b = await tester.startGesture(const Offset(241, 437));
    await _spread(
      tester,
      (a, b),
      from: (const Offset(161, 437), const Offset(241, 437)),
      to: (const Offset(121, 437), const Offset(281, 437)),
    );
    expect(_scale(tester), greaterThan(1.3));
    await _spread(
      tester,
      (a, b),
      from: (const Offset(121, 437), const Offset(281, 437)),
      to: (const Offset(181, 437), const Offset(221, 437)),
    );
    await a.up();
    await b.up();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.timedDragFrom(const Offset(320, 437), const Offset(-260, 0), const Duration(milliseconds: 200));
    await _settle(tester);
    await _frames(tester, 400);
    expect(find.text('3 / 3'), findsOneWidget);
    expect(_image(tester).width, moreOrLessEquals(402, epsilon: 0.01));
  });

  testWidgets('多圖：切頁滑到一半落下第二指，回到原本這一頁再縮放，不停在兩頁中間', (tester) async {
    await _open(tester, gallery: true);
    final a = await tester.startGesture(const Offset(300, 437));
    for (var i = 0; i < 8; i++) {
      await a.moveBy(const Offset(-20, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    // 已經拖開一段：圖的右緣離開畫面右邊。
    expect(_image(tester).right, lessThan(402 - 60));
    final b = await tester.startGesture(const Offset(220, 437));
    await tester.pump(const Duration(milliseconds: 16));
    // 平順歸位：下一格還在途中，不是一下跳回去。
    expect(_image(tester).right, lessThan(402));
    await _frames(tester, 300);
    expect(_image(tester).left, moreOrLessEquals(0, epsilon: 0.01));
    await a.up();
    await b.up();
    await _frames(tester, 400);
    expect(find.text('2 / 3'), findsOneWidget);
    expect(_opened(), isTrue);
  });

  for (final gallery in const [false, true]) {
    testWidgets('${gallery ? '多圖' : '單張'}：下滑超過關閉的距離才落下第二指：圖平順彈回，不關閉', (tester) async {
      await _open(tester, gallery: gallery);
      final a = await tester.startGesture(const Offset(161, 300));
      for (var i = 0; i < 10; i++) {
        await a.moveBy(const Offset(0, 18));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(_image(tester).center.dy, greaterThan(437 + 110));
      final b = await tester.startGesture(const Offset(241, 480));
      await tester.pump(const Duration(milliseconds: 16));
      expect(_image(tester).center.dy, greaterThan(437));
      await _frames(tester, 400);
      expect(_image(tester).center.dy, moreOrLessEquals(437, epsilon: 0.01));
      await a.up();
      await b.up();
      await _frames(tester, 400);
      expect(_opened(), isTrue);
    });
  }
}
