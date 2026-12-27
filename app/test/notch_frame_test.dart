// 電腦版外框的那條線（lib/ui/notch_frame.dart）：兩處突出的位置照同一格的版面、換會話時滑過去、捲動與裁切、底色的差別。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/notch_frame.dart';
import 'package:tap_code/ui/ui_scale.dart';

const _tone = (chrome: Color(0xfff0f0f0), page: Color(0xffffffff), line: Color(0xffd0d0d0));

/// 會話欄 200 寬（一列 40 高、左右留 8），標籤列 46 高。[same] 裡的列也是目前的會話（列在兩個地方）。
class _Board extends StatefulWidget {
  const _Board({super.key, required this.scroll});

  final ScrollController scroll;

  @override
  State<_Board> createState() => _BoardState();
}

class _BoardState extends State<_Board> {
  int? active = 1;
  var same = <int>{};
  var gap = 0.0;
  var bar = 46.0;
  NotchTone? tone = _tone;
  var still = false;
  var lifted = false;

  void change(VoidCallback change) => setState(change);

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.ltr,
    child: MediaQuery(
      data: MediaQueryData(size: const Size(800, 600), disableAnimations: still),
      child: TapThemeScope(
        brightness: Brightness.light,
        child: UiScale(
          touch: true,
          child: NotchFrame(
            tone: tone,
            side: 200,
            active: active,
            lifted: lifted,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: 200,
                  child: Column(
                    children: [
                      const SizedBox(height: 100),
                      Expanded(
                        child: ListView(
                          controller: widget.scroll,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          children: [
                            SizedBox(height: gap),
                            for (var at = 0; at < 30; at++)
                              NotchAnchor(
                                key: ValueKey('row$at'),
                                slot: NotchSlot.row,
                                active: at == active || same.contains(at),
                                child: SizedBox(height: 40, child: Text('$at')),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: NotchPage(
                    bar: bar,
                    color: const Color(0xffffffff),
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: SizedBox(
                        height: 46,
                        child: Row(
                          children: [
                            const SizedBox(width: 16),
                            for (var at = 0; at < 4; at++)
                              Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: NotchAnchor(
                                  slot: NotchSlot.tab,
                                  active: at == active,
                                  child: const SizedBox(width: 100, height: 40),
                                ),
                              ),
                          ],
                        ),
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
}

void main() {
  late ScrollController scroll;
  final board = GlobalKey<_BoardState>();
  setUp(() => scroll = ScrollController());
  tearDown(() => scroll.dispose());

  Future<void> open(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(800, 600)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_Board(key: board, scroll: scroll));
  }

  RenderNotchFrame frame(WidgetTester tester) => tester.allRenderObjects.whereType<RenderNotchFrame>().toSet().single;

  testWidgets('兩處突出照目前的列與標籤，線在會話欄與標籤列的最後 1px', (tester) async {
    await open(tester);
    final shape = frame(tester).debugShape;
    expect(shape.x, 199.5);
    expect(shape.y, 45.5);
    expect(
      [shape.row!.start, shape.row!.end, shape.row!.depth],
      [closeTo(140, 0.51), closeTo(180, 0.51), closeTo(191, 0.51)],
    );
    expect([shape.tab!.start, shape.tab!.end], [closeTo(316, 0.51), closeTo(416, 0.51)]);
    expect(shape.tab!.depth, closeTo(39, 0.5));
  });

  testWidgets('換會話時從原來的位置滑過去，減少動態效果時直接到位', (tester) async {
    await open(tester);
    board.currentState!.change(() => board.currentState!.active = 3);
    await tester.pump();
    expect(frame(tester).debugShape.row!.start, closeTo(140, 1));
    await tester.pump(const Duration(milliseconds: 60));
    final half = frame(tester).debugShape;
    expect(half.row!.start, allOf(greaterThan(145), lessThan(219)));
    expect(half.tab!.start, allOf(greaterThan(320), lessThan(515)));
    await tester.pump(const Duration(milliseconds: 240));
    expect(frame(tester).debugShape.row!.start, closeTo(220, 0.5));

    board.currentState!.change(() => board.currentState!.still = true);
    await tester.pump();
    board.currentState!.change(() => board.currentState!.active = 0);
    await tester.pump();
    expect(frame(tester).debugShape.row!.start, closeTo(100, 0.5));
  });

  testWidgets('捲動與上面多出內容時，同一格就在新的位置；捲出去就不突出', (tester) async {
    await open(tester);
    scroll.jumpTo(20);
    await tester.pump();
    expect(frame(tester).debugShape.row!.start, closeTo(120, 0.5));
    board.currentState!.change(() => board.currentState!.gap = 30);
    await tester.pump();
    expect(frame(tester).debugShape.row!.start, closeTo(150, 0.5));
    // 上緣捲出去一半：裁在清單的上緣。
    scroll.jumpTo(90);
    await tester.pump();
    final cut = frame(tester).debugShape.row!;
    expect([cut.start, cut.end], [closeTo(100, 0.5), closeTo(120, 0.5)]);
    scroll.jumpTo(105);
    await tester.pump();
    expect(frame(tester).debugShape.row, isNull);
  });

  testWidgets('同一個會話列在兩處：上面那一列突出，另一列只鋪淡底', (tester) async {
    await open(tester);
    board.currentState!.change(() => board.currentState!.same = {4});
    await tester.pump();
    final shape = frame(tester).debugShape;
    expect(shape.row!.start, closeTo(140, 0.5));
    expect(shape.echo!.top, closeTo(260, 0.5));
  });

  testWidgets('沒有標籤列的頁面只留會話欄那一條線；看不到目前的會話時沒有突出', (tester) async {
    await open(tester);
    board.currentState!.change(() {
      board.currentState!
        ..bar = 0
        ..active = null;
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final shape = frame(tester).debugShape;
    expect(shape.y, lessThan(0));
    expect((shape.row, shape.tab), (null, null));
  });

  testWidgets('總覽打開時線照離開前的形狀淡出，收起總覽時頁面回到原位才淡入', (tester) async {
    await open(tester);
    final before = frame(tester).debugShape;
    expect(before.seen, 1);
    // 頁面縮進卡片：標籤列不在原位了，形狀不跟著亂動。
    board.currentState!.change(() {
      board.currentState!
        ..lifted = true
        ..bar = 0;
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final going = frame(tester).debugShape;
    expect(going.seen, allOf(greaterThan(0), lessThan(1)));
    expect([going.tab, going.row], [before.tab, before.row]);
    await tester.pump(const Duration(milliseconds: 100));
    expect(frame(tester).debugShape.seen, 0);

    board.currentState!.change(() {
      board.currentState!
        ..lifted = false
        ..bar = 46;
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(frame(tester).debugShape.seen, 0, reason: '頁面還在放大');
    await tester.pump(const Duration(milliseconds: 200));
    expect(frame(tester).debugShape.seen, 1);

    board.currentState!.change(() => board.currentState!.still = true);
    await tester.pump();
    board.currentState!.change(() => board.currentState!.lifted = true);
    await tester.pump();
    expect(frame(tester).debugShape.seen, 0, reason: '減少動態效果時直接收起');
  });

  testWidgets('主題自己畫時不用外框，換主題不重建頁面', (tester) async {
    await open(tester);
    final page = tester.state(find.byType(NotchPage));
    board.currentState!.change(() => board.currentState!.tone = null);
    await tester.pump();
    expect(tester.state(find.byType(NotchPage)), same(page));
    expect(tester.takeException(), isNull);
  });

  test('外面的底色跟頁面差得夠開，已經夠開的不動', () {
    double level(Color color) => (color.r + color.g + color.b) / 3;
    const page = Color(0xfffaf9f5);
    final pushed = notchChrome(const Color(0xfff5f4ee), page);
    expect(level(page) - level(pushed), closeTo(0.042, 0.004));
    const dark = Color(0xff141413);
    expect(notchChrome(const Color(0xff1d1d1b), dark), const Color(0xff1d1d1b));
    expect(level(notchChrome(const Color(0xff000000), const Color(0xff000000))), greaterThan(0.025));
    expect(level(notchChrome(const Color(0xffffffff), const Color(0xffffffff))), closeTo(0.958, 0.004));
  });

  test('輪廓：圓角不互相重疊，兩處突出都包在裡面', () {
    const size = Size(800, 600);
    final path = notchPath(
      size: size,
      x: 200,
      y: 46,
      row: const NotchLip(140, 180, 191),
      tab: const NotchLip(216, 316, 40),
    );
    expect(path.contains(const Offset(100, 160)), isTrue);
    expect(path.contains(const Offset(260, 20)), isTrue);
    expect(path.contains(const Offset(400, 300)), isTrue);
    expect(path.contains(const Offset(100, 300)), isFalse);
    expect(path.contains(const Offset(400, 20)), isFalse);
    // 突出的外角是圓的，與線相接處是往外的內圓角。
    expect(path.contains(const Offset(10, 141)), isFalse);
    expect(path.contains(const Offset(198, 182)), isTrue);
    expect(notchCorner(x: 200, y: 46, tab: const NotchLip(216, 316, 40)), 8);
    expect(notchCorner(x: 200, y: 46, tab: const NotchLip(400, 500, 40)), 9);
    expect(notchCorner(x: 200, y: -20), 0);
  });
}
