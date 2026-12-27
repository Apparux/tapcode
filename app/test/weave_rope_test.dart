// 等你決定的線頭：物理（lib/ui/weave/rope.dart 的 RopeSim）與拉動、捲動、收回。
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/weave/rope.dart';

const _start = Offset(60, 200), _end = Offset(150, 110);

RopeSim _sim() => RopeSim(_start.dx, _start.dy, _end.dx, _end.dy);

List<(double, double)> _points(RopeSim s) => [for (var i = 0; i < RopeSim.nodes; i++) s.at(i)];

/// 折得最厲害的地方轉了多少度。
double _fold(RopeSim s) {
  final p = [for (final (x, y) in _points(s)) Offset(x, y)];
  var most = 0.0;
  for (var i = 2; i < p.length; i++) {
    final turn = ((p[i] - p[i - 1]).direction - (p[i - 1] - p[i - 2]).direction).abs();
    most = math.max(most, math.min(turn, 2 * math.pi - turn));
  }
  return most * 180 / math.pi;
}

/// 一格一格走，直到靜止或走滿 [seconds]；每一格呼叫 [each]。傳回走了幾秒。
double _run(RopeSim s, {double seconds = 5, double frame = 1 / 60, void Function()? each}) {
  var t = 0.0;
  while (t < seconds && !s.asleep) {
    s.advance(frame);
    each?.call();
    t += frame;
  }
  return t;
}

void main() {
  group('物理', () {
    test('一開始就垂好：靜止、接著兩端、往下垂、沒有打結', () {
      final s = _sim(), p = _points(s);
      expect(s.asleep, isTrue);
      expect(p.first, (_start.dx, _start.dy));
      expect(p.last, (_end.dx, _end.dy));
      expect(p.map((v) => v.$2).reduce(math.max), greaterThan(_start.dy + 4), reason: '最低點比布上的起點還低');
      for (var i = 1; i < p.length; i++) {
        expect(p[i].$1, greaterThan(p[i - 1].$1 - 0.5), reason: '橫向一路往問題的方向走，不打折');
      }
      expect(s.measured, closeTo(s.restLength, s.restLength * 0.02));

      // 這就是平衡位置：推一下之後會回到同一個樣子
      s.sway(40);
      expect(_run(s), lessThan(4));
      final back = _points(s);
      for (var i = 0; i < p.length; i++) {
        expect(back[i].$1, closeTo(p[i].$1, 0.6));
        expect(back[i].$2, closeTo(p[i].$2, 0.6));
      }
    });

    test('兩端幾乎同高、上下對齊或疊在一起時也垂得好', () {
      for (final end in const [Offset(200, 200), Offset(60, 90), Offset(60, 320), Offset(60, 200), Offset(-40, 110)]) {
        final s = RopeSim(_start.dx, _start.dy, end.dx, end.dy);
        expect(s.asleep, isTrue);
        expect(_points(s).every((p) => p.$1.isFinite && p.$2.isFinite), isTrue);
        expect(s.measured, closeTo(s.length, s.length * 0.03), reason: '終點在 $end');
      }
    });

    test('怎麼拉都不會超過放出來的長度，抽到底就拉不動', () {
      final s = _sim();
      s.grab();
      final random = math.Random(3);
      for (var n = 0; n < 240; n++) {
        if (n % 12 == 0) s.drag(_end.dx + random.nextDouble() * 900 - 300, _end.dy + random.nextDouble() * 900 - 450);
        s.advance(1 / 60);
        expect(s.length, lessThanOrEqualTo(s.restLength + RopeSim.spare + 0.01));
        expect(s.measured, lessThanOrEqualTo(s.length * 1.03 + 0.5));
      }
      s.drag(5000, 110);
      s.advance(1 / 60);
      expect((Offset(s.bead.$1, s.bead.$2) - _start).distance, lessThan(s.restLength + RopeSim.spare));
    });

    test('放開之後彈回原位並靜止', () {
      final s = _sim();
      s
        ..grab()
        ..drag(_end.dx + 40, _end.dy - 30);
      for (var n = 0; n < 20; n++) {
        s.advance(1 / 60);
      }
      expect(s.pull, closeTo(50, 0.01));
      s.release();
      expect(_run(s), lessThan(4));
      expect(s.asleep, isTrue);
      expect(s.bead.$1, closeTo(_end.dx, 0.1));
      expect(s.bead.$2, closeTo(_end.dy, 0.1));
      expect(s.length, closeTo(s.restLength, 0.2));
    });

    test('拉開再放開的途中不會折成尖角，也不在圓珠旁邊捲成一團', () {
      // 沒有彎折限制時會對折（將近 180 度）；有限制時最多 60 度出頭
      final s = _sim()..grab();
      for (var n = 1; n <= 10; n++) {
        s
          ..drag(_end.dx + 5.0 * n, _end.dy - 4.0 * n)
          ..advance(1 / 60);
        expect(_fold(s), lessThan(75));
      }
      s.release();
      _run(s, each: () => expect(_fold(s), lessThan(75)));
      expect(s.asleep, isTrue);
    });

    test('收回時尾端沿著線跟進布裡：不往下掉，也不甩到起點的另一邊', () {
      final s = _sim(), low = _points(s).map((p) => p.$2).reduce(math.max);
      s.retract();
      _run(
        s,
        each: () {
          for (final (x, y) in _points(s)) {
            expect(x, greaterThan(_start.dx - 1));
            expect(y, lessThan(low + 2));
          }
        },
      );
      expect(s.state, RopeState.gone);
    });

    test('收回後長度趨近 0，途中只會變短', () {
      final s = _sim()..retract();
      var last = s.length;
      final seconds = _run(
        s,
        each: () {
          expect(s.length, lessThanOrEqualTo(last));
          expect(s.measured, lessThanOrEqualTo(last * 1.03 + 0.5));
          last = s.length;
        },
      );
      expect(seconds, closeTo(RopeSim.retractSeconds, 0.05));
      expect(s.length, 0);
      expect(s.state, RopeState.gone);
    });

    test('同樣的輸入得到同樣的結果', () {
      List<(double, double)> play() {
        final s = _sim()
          ..grab()
          ..drag(230, 60);
        for (var n = 0; n < 9; n++) {
          s.advance(1 / 60);
        }
        s
          ..release()
          ..sway(30);
        for (var n = 0; n < 14; n++) {
          s.advance(1 / 60);
        }
        return _points(s);
      }

      expect(play(), play());
    });

    test('畫面更新率不同，走過同樣的時間位置就一樣', () {
      List<(double, double)> play(int fps) {
        final s = _sim()
          ..grab()
          ..drag(200, 80);
        s.release();
        for (var n = 0; n < fps ~/ 4; n++) {
          s.advance(1 / fps);
        }
        return _points(s);
      }

      final slow = play(60), fast = play(120);
      for (var i = 0; i < slow.length; i++) {
        expect(slow[i].$1, closeTo(fast[i].$1, 1.5));
        expect(slow[i].$2, closeTo(fast[i].$2, 1.5));
      }
    });
  });

  group('元件', () {
    late List<String> haptics;

    setUp(() {
      haptics = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'HapticFeedback.vibrate') haptics.add('${call.arguments}');
          return null;
        },
      );
    });
    tearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    Widget app(Widget child, {bool calm = false}) => Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: MediaQueryData(size: const Size(800, 600), disableAnimations: calm),
        child: child,
      ),
    );

    Widget rope({VoidCallback? onPull, WeaveRopeController? controller}) =>
        WeaveRope(start: _start, end: _end, color: const Color(0xFFD98A0C), onPull: onPull, controller: controller);

    testWidgets('拉離 64 以上放開才算數，並有觸覺回饋；不足時彈回，之後停下', (tester) async {
      var pulls = 0;
      await tester.pumpWidget(app(rope(onPull: () => pulls++)));
      expect(tester.hasRunningAnimations, isFalse, reason: '垂著的時候不跑 Ticker');

      Future<void> pull(Offset by, {bool cancel = false}) async {
        final finger = await tester.startGesture(_end + const Offset(6, -4));
        for (var n = 1; n <= 8; n++) {
          await finger.moveBy(by / 8);
          await tester.pump(const Duration(milliseconds: 16));
        }
        await (cancel ? finger.cancel() : finger.up());
        await tester.pumpAndSettle();
        expect(tester.hasRunningAnimations, isFalse);
      }

      await pull(const Offset(62, 0));
      expect(pulls, 0);
      expect(haptics, isEmpty);
      await pull(const Offset(0, -66));
      expect(pulls, 1);
      expect(haptics, ['HapticFeedbackType.selectionClick', 'HapticFeedbackType.lightImpact']);
      await pull(const Offset(90, 0), cancel: true);
      expect(pulls, 1, reason: '手勢被系統收走不算放開');
    });

    testWidgets('抓得到的範圍至少 44×44；其餘的地方照常穿透', (tester) async {
      var under = 0;
      await tester.pumpWidget(
        app(
          Stack(
            fit: StackFit.expand,
            children: [
              GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => under++),
              rope(),
            ],
          ),
        ),
      );
      for (final d in const [Offset(21, 21), Offset(-21, 21), Offset(21, -21), Offset(-21, -21), Offset.zero]) {
        await tester.tapAt(_end + d);
        await tester.pumpAndSettle();
      }
      expect(under, 0);
      await tester.tapAt(_start);
      await tester.tapAt((_start + _end) / 2);
      await tester.tapAt(_end + const Offset(40, 0));
      expect(under, 3);
    });

    testWidgets('在捲動區裡直著拉是拉線頭，不是捲動；捲動時輕輕晃，停了就靜止', (tester) async {
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      var pulls = 0;
      await tester.pumpWidget(
        app(
          SingleChildScrollView(
            controller: scroll,
            child: SizedBox(height: 2000, child: rope(onPull: () => pulls++)),
          ),
        ),
      );
      await tester.dragFrom(_end, const Offset(0, 90));
      await tester.pumpAndSettle();
      expect((pulls, scroll.offset), (1, 0));

      await tester.dragFrom(const Offset(500, 500), const Offset(0, -120));
      expect(scroll.offset, greaterThan(0));
      await tester.pump();
      expect(tester.hasRunningAnimations, isTrue);
      await tester.pumpAndSettle();
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('收回：結束時回呼一次，之後抓不到；沒有線時立即回呼', (tester) async {
      final controller = WeaveRopeController();
      var done = 0;
      controller.retract(() => done++);
      expect(done, 1);

      await tester.pumpWidget(app(rope(controller: controller, onPull: () => controller.retract(() => done++))));
      await tester.dragFrom(_end, const Offset(80, 0));
      await tester.pump(const Duration(milliseconds: 16));
      expect(done, 1, reason: '還在收');
      await tester.pumpAndSettle();
      expect(done, 2);
      await tester.dragFrom(_end, const Offset(80, 0));
      await tester.pumpAndSettle();
      expect(done, 2);
    });

    testWidgets('減少動態效果：靜態的曲線，收回立即完成，照樣拉得動', (tester) async {
      final controller = WeaveRopeController();
      var done = 0, pulls = 0;
      await tester.pumpWidget(app(rope(controller: controller, onPull: () => pulls++), calm: true));
      final finger = await tester.startGesture(_end);
      await finger.moveBy(const Offset(70, 0));
      expect(tester.hasRunningAnimations, isFalse);
      await finger.up();
      expect((pulls, tester.hasRunningAnimations), (1, false));
      controller
        ..sway(80)
        ..retract(() => done++);
      expect((done, tester.hasRunningAnimations), (1, false));
      await tester.pump();
    });

    testWidgets('不進讀屏', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(app(rope(onPull: () {})));
      expect(find.byType(WeaveRope), findsOneWidget);
      expect(
        find.descendant(of: find.byType(WeaveRope), matching: find.byWidgetPredicate((w) => w is ExcludeSemantics)),
        findsWidgets,
      );
      expect(tester.renderObject<RenderBox>(find.byType(WeaveRope)).debugSemantics?.childrenCount ?? 0, 0);
      semantics.dispose();
    });
  });
}
