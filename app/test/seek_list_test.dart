// 能直接跳到很遠一項的清單（ui/seek_list.dart）：跳過去只建出附近的項目、捲回起點不跳動、總長照給的高度估。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/seek_list.dart';

/// 每一項都估 [each] 高；真的是 [real]。
class _Guess implements SeekExtents {
  _Guess(this.count, this.real);

  final int count;
  final double Function(int index) real;
  final seen = <int, double>{};
  double each = 100;

  @override
  double before(int index) {
    var total = 0.0;
    for (var i = 0; i < index; i++) {
      total += seen[i] ?? each;
    }
    return total;
  }

  @override
  void measured(int index, double extent) => seen[index] = extent;
}

void main() {
  late _Guess guess;
  late SeekListController list;
  late ScrollController scroll;
  late Set<int> built;

  Future<void> show(WidgetTester tester, {int count = 1000, double Function(int)? real}) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    guess = _Guess(count, real ?? (index) => 60.0 + index % 7 * 20);
    list = SeekListController();
    scroll = ScrollController();
    addTearDown(scroll.dispose);
    built = {};
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: CustomScrollView(
          controller: scroll,
          reverse: true,
          slivers: [
            SeekSliverList(
              controller: list,
              extents: guess,
              delegate: SliverChildBuilderDelegate((context, index) {
                built.add(index);
                return SizedBox(height: guess.real(index), child: Text('$index'));
              }, childCount: count),
            ),
          ],
        ),
      ),
    );
  }

  double bottomOf(WidgetTester tester, int index) => tester.getRect(find.text('$index')).bottom;

  testWidgets('跳到很遠的一項：只建出附近的，那一項就在算出來的位置', (tester) async {
    await show(tester);
    built.clear();
    expect(list.seek(700), isTrue);
    scroll.jumpTo(guess.before(700) - 200);
    await tester.pump();
    expect(bottomOf(tester, 700), closeTo(600 - 200, 0.01));
    expect(built.length, lessThan(30));
    // 已經建出來的不必跳。
    expect(list.seek(700), isFalse);
  });

  testWidgets('跳了之後、排版前估的高度又補算過：照跳的當下算出來的位置停，不會停到別處', (tester) async {
    await show(tester);
    expect(list.seek(700), isTrue);
    scroll.jumpTo(guess.before(700) - 200);
    guess.each = 140;
    await tester.pump();
    expect(bottomOf(tester, 700), closeTo(600 - 200, 0.01));
  });

  testWidgets('從估的位置捲回起點：每一格都只動捲的那麼多，起點剛好在 0', (tester) async {
    await show(tester);
    // 起點附近的都比估的高，照估的位置捲回去會提早撞到起點。
    list.seek(40);
    scroll.jumpTo(guess.before(40));
    await tester.pump();
    for (var i = 0; i < 400 && find.text('0').evaluate().isEmpty; i++) {
      final marker = find.byType(Text).evaluate().first.widget as Text;
      final before = bottomOf(tester, int.parse(marker.data!));
      scroll.position.pointerScroll(-40);
      await tester.pump();
      final after = find.text(marker.data!);
      if (after.evaluate().isEmpty) continue;
      expect(tester.getRect(after).bottom - before, closeTo(-40, 0.01), reason: '第 $i 格');
    }
    scroll.jumpTo(0);
    await tester.pump();
    await tester.pump();
    expect(bottomOf(tester, 0), closeTo(600, 0.01));
    expect(scroll.offset, 0);
  });

  testWidgets('總長：建出來的照真的，其他照估的', (tester) async {
    await show(tester, count: 50, real: (_) => 200);
    final laid = guess.seen.length;
    expect(scroll.position.maxScrollExtent, closeTo(laid * 200 + (50 - laid) * 100 - 600, 0.01));
  });

  testWidgets('跳到不存在的一項照原本的位置排，不出錯', (tester) async {
    await show(tester, count: 20);
    list.seek(500);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('0'), findsOneWidget);
  });
}
