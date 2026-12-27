// 捲動錨定（ui/scroll_anchor.dart，照 Chromium 的 scroll anchoring；網頁端的會話欄 `.session-nav` 靠它）：
// - 捲過之後上面多了東西、某一項變高：看得到的最上面那一項留在原處，捲動位置補上多出來的高，同一格就到位。
// - 上面少了東西：一樣留在原處；補完不捲到最上面以上。
// - 在最上面（捲動位置 0）時不補：上面多了東西，最上面那一項照樣往下移。
// - 錨點下面多了東西：錨點不動，下面的往下推（錨點是看得到的最上面那一項，不是某一列）。
// - 使用者自己捲動不受影響。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/pull_up.dart';
import 'package:tap_code/ui/scroll_anchor.dart';

/// 200×300 的捲動區，上下留白 2、12（跟會話欄一樣包一層 SliverPadding）；每一項 30 高，名稱 `big` 開頭的 60 高。
Widget _list(List<String> items, ScrollController controller) => Directionality(
  textDirection: TextDirection.ltr,
  child: Align(
    alignment: Alignment.topLeft,
    child: SizedBox(
      width: 200,
      height: 300,
      child: CustomScrollView(
        controller: controller,
        slivers: [
          SliverScrollAnchor(
            sliver: SliverPadding(
              padding: const EdgeInsets.only(top: 2, bottom: 12),
              sliver: SliverList(
                delegate: SliverChildListDelegate([
                  for (final item in items)
                    SizedBox(key: ValueKey(item), height: item.startsWith('big') ? 60 : 30, child: Text(item)),
                ]),
              ),
            ),
          ),
        ],
      ),
    ),
  ),
);

List<String> _items(int count) => [for (var i = 0; i < count; i++) 'i$i'];

/// 清單只有兩項：標題與一個資料夾（一項裡面一列一列，外面包著 Semantics、MouseRegion 這類代理類的方框，像會話欄）。
Widget _folder(List<String> rows, ScrollController controller) => Directionality(
  textDirection: TextDirection.ltr,
  child: Align(
    alignment: Alignment.topLeft,
    child: SizedBox(
      width: 200,
      height: 300,
      child: CustomScrollView(
        controller: controller,
        slivers: [
          SliverScrollAnchor(
            sliver: SliverList(
              delegate: SliverChildListDelegate([
                const SizedBox(key: ValueKey('head'), height: 40),
                Semantics(
                  key: const ValueKey('folder'),
                  container: true,
                  child: MouseRegion(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Column(
                        children: [
                          for (final row in rows)
                            SizedBox(key: ValueKey(row), height: row.startsWith('big') ? 60 : 30, child: Text(row)),
                        ],
                      ),
                    ),
                  ),
                ),
              ]),
            ),
          ),
        ],
      ),
    ),
  ),
);

Rect _at(WidgetTester tester, String item) => tester.getRect(find.byKey(ValueKey(item)));

void main() {
  testWidgets('捲過之後上面多了一項：看得到的那幾項留在原處，捲動位置多補 30（同一格就到位）', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var items = _items(40);
    await tester.pumpWidget(_list(items, controller));
    controller.jumpTo(400);
    await tester.pump();
    final before = {
      for (final item in ['i14', 'i15', 'i20']) item: _at(tester, item),
    };
    items = [...items.take(2), 'new', ...items.skip(2)];
    await tester.pumpWidget(_list(items, controller));
    // 只排一格：已經補好，不必再畫一格。
    for (final MapEntry(key: item, value: rect) in before.entries) {
      expect(_at(tester, item), rect, reason: '$item 留在原處');
    }
    expect(controller.position.pixels, 430);
    // 錨點是看得到的最上面、完整露出的那一項：i13 被切掉 8，往下找到 i14（清單包在它外面的那一層）。
    final anchor = tester.renderObject<RenderSliverScrollAnchor>(find.byType(SliverScrollAnchor)).anchor;
    expect(anchor, isNotNull);
    RenderObject? node = tester.renderObject(find.byKey(const ValueKey('i14')));
    while (node != null && !identical(node, anchor)) {
      node = node.parent;
    }
    expect(node, isNotNull, reason: '錨點是 i14 或包著它的那一層');
  });

  testWidgets('上面的一項變高、少了一項：一樣留在原處；少的比捲過的多時停在最上面', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var items = _items(40);
    await tester.pumpWidget(_list(items, controller));
    controller.jumpTo(100);
    await tester.pump();
    final i10 = _at(tester, 'i10');
    // 上面的 i1 變成 60 高。
    items = [for (final item in items) item == 'i1' ? 'big1' : item];
    await tester.pumpWidget(_list(items, controller));
    expect(_at(tester, 'i10'), i10);
    expect(controller.position.pixels, 130);
    // 拿掉上面的三項（90）：一樣留在原處。
    items = items.where((item) => !{'i0', 'big1', 'i2'}.contains(item)).toList();
    await tester.pumpWidget(_list(items, controller));
    expect(_at(tester, 'i10'), i10);
    expect(controller.position.pixels, 130 - 120);
    // 再拿掉被切掉一部分的 i3（30，錨點是下面的 i4）：只捲得回 10，停在最上面，看得到的往上移 20。
    items = items.where((item) => item != 'i3').toList();
    await tester.pumpWidget(_list(items, controller));
    expect(controller.position.pixels, 0);
    expect(_at(tester, 'i10').top, closeTo(i10.top - 20, 0.01));
  });

  testWidgets('錨點自己被拿掉：不補（跟 Chromium 一樣），之後換成新的錨點', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var items = _items(40);
    await tester.pumpWidget(_list(items, controller));
    controller.jumpTo(400);
    await tester.pump();
    final i20 = _at(tester, 'i20');
    items = items.where((item) => item != 'i14').toList();
    await tester.pumpWidget(_list(items, controller));
    expect(controller.position.pixels, 400);
    expect(_at(tester, 'i20').top, closeTo(i20.top - 30, 0.01));
    // 新的錨點（i15 補上 i14 的位置之後完整露出）照常留在原處。
    final i15 = _at(tester, 'i15');
    items = ['new', ...items];
    await tester.pumpWidget(_list(items, controller));
    expect(_at(tester, 'i15'), i15);
  });

  testWidgets('一項裡面一列一列（像資料夾）：上面的一列變高，看得到的那幾列留在原處（錨點是裡面的那一列，不是整個資料夾）', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var rows = _items(40);
    await tester.pumpWidget(_folder(rows, controller));
    controller.jumpTo(400);
    await tester.pump();
    final i20 = _at(tester, 'i20');
    rows = [for (final row in rows) row == 'i3' ? 'big3' : row];
    await tester.pumpWidget(_folder(rows, controller));
    expect(_at(tester, 'i20'), i20);
    expect(controller.position.pixels, 430);
    // 捲動位置 430 的頂端在 i12（44 + 30 × 12 + 30 = 434 起）之前一點：i11 被切掉一部分，第一個完整露出的是 i12。
    final anchor = tester.renderObject<RenderSliverScrollAnchor>(find.byType(SliverScrollAnchor)).anchor;
    expect(anchor, same(tester.renderObject(find.byKey(const ValueKey('i12')))));
  });

  testWidgets('在最上面時不補：上面多了一項，最上面那幾項照樣往下移（跟 Chromium 一樣）', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var items = _items(40);
    await tester.pumpWidget(_list(items, controller));
    final i0 = _at(tester, 'i0');
    items = ['new', ...items];
    await tester.pumpWidget(_list(items, controller));
    expect(controller.position.pixels, 0);
    expect(_at(tester, 'i0').top, closeTo(i0.top + 30, 0.01));
  });

  testWidgets('錨點下面多了一項：錨點不動，下面的往下推 30', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var items = _items(40);
    await tester.pumpWidget(_list(items, controller));
    controller.jumpTo(400);
    await tester.pump();
    final i14 = _at(tester, 'i14');
    final i20 = _at(tester, 'i20');
    items = [...items.take(18), 'new', ...items.skip(18)];
    await tester.pumpWidget(_list(items, controller));
    expect(controller.position.pixels, 400);
    expect(_at(tester, 'i14'), i14);
    expect(_at(tester, 'i20').top, closeTo(i20.top + 30, 0.01));
  });

  testWidgets('使用者自己捲動不受影響；捲動之後換成新的錨點', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var items = _items(40);
    await tester.pumpWidget(_list(items, controller));
    controller.jumpTo(400);
    await tester.pump();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -200));
    await tester.pumpAndSettle();
    final pixels = controller.position.pixels;
    expect(pixels, greaterThan(400));
    final shown = _at(tester, 'i25');
    // 捲動之後上面多了一項：以新的位置為準留在原處。
    items = ['new', ...items];
    await tester.pumpWidget(_list(items, controller));
    expect(_at(tester, 'i25'), shown);
    expect(controller.position.pixels, pixels + 30);
  });

  group('單次固定（ScrollAnchorController + ScrollAnchorBox，反轉清單）', () {
    Widget reverseList(
      List<({String id, double height, double topPad, bool pullUp})> items,
      ScrollController controller,
      ScrollAnchorController anchor, {
      ScrollPhysics? physics,
      Map<String, GlobalKey>? keys,
    }) => Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 240,
          height: 300,
          child: Align(
            alignment: Alignment.topCenter,
            child: CustomScrollView(
              controller: controller,
              reverse: true,
              shrinkWrap: true,
              physics: physics,
              slivers: [
                SliverScrollAnchor(
                  minScrollOffset: 48,
                  controller: anchor,
                  sliver: SliverPadding(
                    padding: const EdgeInsets.only(top: 10, bottom: 10),
                    sliver: SliverList(
                      delegate: SliverChildListDelegate([
                        for (final item in items)
                          ScrollAnchorBox(
                            key: ValueKey('box:${item.id}'),
                            controller: anchor,
                            tag: item.id,
                            topInset: item.pullUp ? -4.0 : item.topPad,
                            child: item.pullUp
                                ? PullUp(
                                    by: 4,
                                    child: SizedBox(
                                      key: keys?[item.id] ?? ValueKey(item.id),
                                      height: item.height,
                                      child: Text(item.id),
                                    ),
                                  )
                                : Padding(
                                    padding: EdgeInsets.only(top: item.topPad),
                                    child: SizedBox(
                                      key: keys?[item.id] ?? ValueKey(item.id),
                                      height: item.height,
                                      child: Text(item.id),
                                    ),
                                  ),
                          ),
                      ]),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    testWidgets('pixels < 48 時仍生效，Padding 與 PullUp 子項第一格即固定於目標頂端並於下一格自動清除', (tester) async {
      final controller = ScrollController();
      final anchor = ScrollAnchorController();
      addTearDown(controller.dispose);
      final keys = {'u5': GlobalKey(), 'u6': GlobalKey()};
      var items = [for (var i = 0; i < 20; i++) (id: 'u$i', height: 30.0, topPad: i == 5 ? 8.0 : 0.0, pullUp: i == 6)];
      await tester.pumpWidget(reverseList(items, controller, anchor, keys: keys));
      expect(controller.position.pixels, 0);

      // 固定帶 Padding 的 u5，同時展開 u5（30 -> 110），第 1 格即留在原頂端。
      final u5Before = tester.getRect(find.byKey(keys['u5']!)).top;
      anchor.pinTag('u5', desiredTop: u5Before);
      items = [for (final it in items) it.id == 'u5' ? (id: 'u5', height: 110.0, topPad: 8.0, pullUp: false) : it];
      await tester.pumpWidget(reverseList(items, controller, anchor, keys: keys));
      expect(tester.getRect(find.byKey(keys['u5']!)).top, closeTo(u5Before, 0.1));
      expect(controller.position.pixels, closeTo(80.0, 0.1));

      // 下一格單次固定已自動清除：收回到 0 再展開 u6（帶 PullUp）不指定固定時，pixels < 48 不自動補。
      controller.jumpTo(0);
      await tester.pump();
      final u6Before = tester.getRect(find.byKey(keys['u6']!)).top;
      items = [for (final it in items) it.id == 'u6' ? (id: 'u6', height: 90.0, topPad: 0.0, pullUp: true) : it];
      await tester.pumpWidget(reverseList(items, controller, anchor, keys: keys));
      expect(controller.position.pixels, 0);
      expect(tester.getRect(find.byKey(keys['u6']!)).top, closeTo(u6Before - 60, 0.1));

      // 指定固定帶 PullUp 的 u6 收起（90 -> 30）：第 1 格即留在目標頂端。
      controller.jumpTo(120);
      await tester.pump();
      final u6Top = tester.getRect(find.byKey(keys['u6']!)).top;
      anchor.pinTag('u6', desiredTop: u6Top);
      items = [for (final it in items) it.id == 'u6' ? (id: 'u6', height: 30.0, topPad: 0.0, pullUp: true) : it];
      await tester.pumpWidget(reverseList(items, controller, anchor, keys: keys));
      expect(tester.getRect(find.byKey(keys['u6']!)).top, closeTo(u6Top, 0.1));
      expect(controller.position.pixels, closeTo(60.0, 0.1));
    });

    testWidgets('目標在本次改動後消失時不補捲動位置', (tester) async {
      final controller = ScrollController();
      final anchor = ScrollAnchorController();
      addTearDown(controller.dispose);
      var items = [for (var i = 0; i < 20; i++) (id: 'u$i', height: 30.0, topPad: 0.0, pullUp: false)];
      await tester.pumpWidget(reverseList(items, controller, anchor));
      controller.jumpTo(120);
      await tester.pump();
      anchor.pinTag('u8', desiredTop: 80);
      items = items.where((it) => it.id != 'u8').toList();
      await tester.pumpWidget(reverseList(items, controller, anchor));
      expect(controller.position.pixels, 120);
    });

    testWidgets('收起後內容小於視窗高且使用 BouncingScrollPhysics：同一格壓回 0 且不觸發回彈動畫', (tester) async {
      final controller = ScrollController();
      final anchor = ScrollAnchorController();
      addTearDown(controller.dispose);
      var items = [
        (id: 'bottom', height: 40.0, topPad: 0.0, pullUp: false),
        (id: 'big', height: 600.0, topPad: 0.0, pullUp: false),
        (id: 'top', height: 40.0, topPad: 0.0, pullUp: false),
      ];
      const physics = BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics());
      await tester.pumpWidget(reverseList(items, controller, anchor, physics: physics));
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pump();
      expect(controller.position.pixels, greaterThan(300));

      anchor.pinTag('big', desiredTop: 50, index: () => 1);
      items = [
        (id: 'bottom', height: 40.0, topPad: 0.0, pullUp: false),
        (id: 'big', height: 40.0, topPad: 0.0, pullUp: false),
        (id: 'top', height: 40.0, topPad: 0.0, pullUp: false),
      ];
      await tester.pumpWidget(reverseList(items, controller, anchor, physics: physics));
      expect(controller.position.pixels, 0.0);
      expect(controller.position.isScrollingNotifier.value, isFalse);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(controller.position.pixels, 0.0);
      }
    });

    testWidgets('跨步步數用盡仍找不到目標時，退回該格起始捲動位置不停在半路', (tester) async {
      final controller = ScrollController();
      final anchor = ScrollAnchorController();
      addTearDown(controller.dispose);
      // 75 個畫面高（22500 px，超過 64 步上限）且 target 永遠不在可見範圍內。
      final items = [for (var i = 0; i < 250; i++) (id: 'x$i', height: 100.0, topPad: 0.0, pullUp: false)];
      await tester.pumpWidget(reverseList(items, controller, anchor));
      controller.jumpTo(120);
      await tester.pump();
      expect(controller.position.pixels, 120);

      anchor.pin(target: () => null, desiredTop: 50, index: () => 249);
      await tester.pump();
      // 步數用盡後退回起始的 120，而非停在半路（例如 120 + 64 * 300）。
      expect(controller.position.pixels, closeTo(120.0, 0.5));
    });
  });

  testWidgets('keepTop：反转清单在可见范围中间插入新的一则时，最上面看得见的一则不移动；默认则留住最下面的', (tester) async {
    Future<double> moved({required bool keepTop}) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      // 由下往上排：最下面兩項是固定在底部的，新的一則插在它們上面。
      Widget list(List<String> ids) => Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 240,
            height: 300,
            child: CustomScrollView(
              key: ValueKey(keepTop),
              controller: controller,
              reverse: true,
              shrinkWrap: true,
              slivers: [
                SliverScrollAnchor(
                  minScrollOffset: 48,
                  keepTop: keepTop,
                  sliver: SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (_, i) => ScrollAnchorBox(
                        key: ValueKey(ids[i]),
                        child: SizedBox(height: 60, child: Text(ids[i])),
                      ),
                      childCount: ids.length,
                      findChildIndexCallback: (key) => switch (ids.indexOf((key as ValueKey<String>).value)) {
                        < 0 => null,
                        final at => at,
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      final rows = [for (var i = 12; i > 0; i--) 'm$i'];
      await tester.pumpWidget(list(['wait', 'working', ...rows]));
      controller.jumpTo(60);
      await tester.pump();
      final before = tester.getTopLeft(find.text('m9')).dy;
      expect(before, 0, reason: '最上面看得见的一则');
      await tester.pumpWidget(list(['wait', 'working', 'new', ...rows]));
      await tester.pump();
      return tester.getTopLeft(find.text('m9', skipOffstage: false)).dy - before;
    }

    expect(await moved(keepTop: true), 0);
    expect(await moved(keepTop: false), -60);
  });
}
