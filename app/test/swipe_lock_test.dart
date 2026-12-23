// 一次手勢只走一個方向（ui/swipe_lock.dart）：往右滑返回推入的一頁、從左緣拉出會話欄、會話欄打開時往左推回、會話列往右
// 滑出動作，判定為橫向之後手指下的捲動區不再上下捲（放手也沒有慣性）；先上下捲的，橫向的滑動不啟動。手指下的內容能自己
// 左右捲（往左捲過的橫向捲動區）、自己處理手勢（圖表、框裡的網頁）時讓給內容；長按接手之後不滑。
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/drawer.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/page_sheet.dart';
import 'package:tap_code/ui/swipe_item.dart';
import 'package:tap_code/ui/swipe_yield.dart';

import 'login_test.dart' show phone, wrap;

const _surface = ValueKey('swipe-lock-surface');

/// 打開一頁，內容是 [content]（外面墊一層找得到位置的底）。
Future<void> _openPage(WidgetTester tester, Widget content) async {
  await phone(tester);
  await tester.pumpWidget(
    wrap(
      Builder(
        builder: (context) => GestureDetector(
          onTap: () => showPageSheet<void>(
            context,
            title: '方向测试',
            builder: (_) => SizedBox.expand(key: _surface, child: content),
          ),
          child: const Text('打开'),
        ),
      ),
      Brightness.light,
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
}

double _pageLeft(WidgetTester tester) => tester.getTopLeft(find.byKey(_surface)).dx;

/// 上下捲的清單（一列 50 高）。
Widget _list(ScrollController controller) => ListView.builder(
  controller: controller,
  itemCount: 200,
  itemBuilder: (_, index) => SizedBox(height: 50, child: Text('第 $index 行')),
);

/// 一步一步移（每步 [step] 毫秒，時刻照實給）：[moves] 是每一步的位移。
Future<void> _steps(WidgetTester tester, TestGesture gesture, List<Offset> moves, {int step = 16, int from = 0}) async {
  for (final (index, move) in moves.indexed) {
    await gesture.moveBy(move, timeStamp: Duration(milliseconds: from + step * (index + 1)));
    await tester.pump(Duration(milliseconds: step));
  }
}

void main() {
  group('推入的一頁往右滑返回', () {
    testWidgets('先橫向再斜著往下：頁面跟著手指，清單不上下捲，放手也沒有慣性', (tester) async {
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await _openPage(tester, _list(scroll));
      final gesture = await tester.startGesture(const Offset(60, 400));
      // 先橫著移出 10（判定為往右滑），再斜著往下快速拖（每 16 毫秒往下 40）。
      await _steps(tester, gesture, [const Offset(14, 3), for (var i = 0; i < 6; i++) const Offset(4, 40)]);
      expect(_pageLeft(tester), closeTo(38, 0.5));
      expect(scroll.offset, 0);
      // 往下一甩就放開：沒拉過三分之一、往右的速度不夠，頁面彈回；清單沒有慣性。
      await gesture.up(timeStamp: const Duration(milliseconds: 113));
      await tester.pumpAndSettle();
      expect(_pageLeft(tester), closeTo(0, 0.1));
      expect(scroll.offset, 0);
      expect(find.text('方向测试'), findsOneWidget);
    });

    testWidgets('先上下捲：清單照常捲，之後再往右拖頁面也不動', (tester) async {
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await _openPage(tester, _list(scroll));
      final gesture = await tester.startGesture(const Offset(60, 500));
      await _steps(tester, gesture, const [
        Offset(2, -14),
        Offset(2, -30),
        Offset(2, -40),
        Offset(120, -10),
        Offset(80, 0),
      ]);
      expect(_pageLeft(tester), 0);
      expect(scroll.offset, greaterThan(30));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(_pageLeft(tester), 0);
    });

    testWidgets('直向捲動照 touch slop 開始，跟以前一樣好啟動', (tester) async {
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await _openPage(tester, _list(scroll));
      final gesture = await tester.startGesture(const Offset(200, 500));
      await _steps(tester, gesture, const [Offset(0, -12), Offset(0, -12), Offset(0, -12), Offset(0, -12)]);
      // 移了 48：移過 touch slop（18）就跟著手指，跟以前一樣。
      expect(scroll.offset, greaterThan(20));
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('手指下的橫向捲動區往左捲過：往右拖是捲它，不是返回；捲回最左邊再拖就返回', (tester) async {
      final code = ScrollController();
      final images = ScrollController();
      addTearDown(code.dispose);
      addTearDown(images.dispose);
      await _openPage(
        tester,
        Column(
          children: [
            // 程式碼、表格（SingleChildScrollView）。
            SizedBox(
              height: 100,
              child: SingleChildScrollView(
                key: const ValueKey('code'),
                controller: code,
                scrollDirection: Axis.horizontal,
                child: const SizedBox(width: 1200, height: 100),
              ),
            ),
            // 圖片列（ListView）。
            SizedBox(
              height: 100,
              child: ListView.builder(
                key: const ValueKey('images'),
                controller: images,
                scrollDirection: Axis.horizontal,
                itemCount: 20,
                itemBuilder: (_, _) => const SizedBox(width: 120),
              ),
            ),
          ],
        ),
      );
      code.jumpTo(200);
      images.jumpTo(200);
      await tester.pump();
      for (final (key, controller) in [('code', code), ('images', images)]) {
        final at = tester.getCenter(find.byKey(ValueKey(key)));
        final gesture = await tester.startGesture(at);
        await _steps(tester, gesture, const [Offset(12, 0), Offset(30, 0), Offset(30, 0)]);
        expect(_pageLeft(tester), 0, reason: key);
        expect(controller.offset, lessThan(200), reason: key);
        await gesture.up();
        await tester.pumpAndSettle();
      }
      // 捲回最左邊：往右拖就是返回。
      code.jumpTo(0);
      await tester.pump();
      final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('code'))));
      await _steps(tester, gesture, const [Offset(12, 0), Offset(30, 0), Offset(30, 0)]);
      expect(_pageLeft(tester), closeTo(72, 0.5));
      expect(code.offset, 0);
      await gesture.cancel();
      await tester.pumpAndSettle();
    });

    testWidgets('圖表這類自己處理左右拖動的區塊（SwipeYield）：從那裡開始的往右拖不返回', (tester) async {
      var picks = 0;
      await _openPage(
        tester,
        Align(
          alignment: Alignment.topCenter,
          child: SwipeYield(
            yields: () => true,
            child: GestureDetector(
              key: const ValueKey('chart'),
              behavior: HitTestBehavior.opaque,
              onHorizontalDragUpdate: (_) => picks++,
              child: const SizedBox(width: 300, height: 92),
            ),
          ),
        ),
      );
      final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('chart'))));
      await _steps(tester, gesture, const [Offset(12, 0), Offset(30, 0), Offset(30, 0)]);
      expect(_pageLeft(tester), 0);
      expect(picks, greaterThan(0));
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('長按接手之後再往右拖：不返回，長按照常收到移動', (tester) async {
      var moves = 0;
      await _openPage(
        tester,
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onLongPress: () {},
          onLongPressMoveUpdate: (_) => moves++,
          child: const SizedBox.expand(),
        ),
      );
      final gesture = await tester.startGesture(const Offset(100, 400));
      await tester.pump(const Duration(milliseconds: 600));
      await _steps(tester, gesture, const [Offset(14, 0), Offset(40, 0), Offset(40, 0)], from: 600);
      expect(_pageLeft(tester), 0);
      expect(moves, greaterThan(0));
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('平台的畫面（網頁框）一按下就接手：標了 native 的照舊往右滑返回，沒標的不滑', (tester) async {
      Widget eager({required bool native}) => SwipeYield(
        yields: () => false,
        native: native,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: {
            EagerGestureRecognizer: GestureRecognizerFactoryWithHandlers<EagerGestureRecognizer>(
              EagerGestureRecognizer.new,
              (_) {},
            ),
          },
          child: const SizedBox.expand(),
        ),
      );
      await _openPage(tester, eager(native: true));
      var gesture = await tester.startGesture(const Offset(100, 400));
      await _steps(tester, gesture, const [Offset(12, 0), Offset(30, 0), Offset(30, 0)]);
      expect(_pageLeft(tester), closeTo(72, 0.5));
      await gesture.cancel();
      await tester.pumpAndSettle();

      await tester.pumpWidget(const SizedBox());
      await _openPage(tester, eager(native: false));
      gesture = await tester.startGesture(const Offset(100, 400));
      await _steps(tester, gesture, const [Offset(12, 0), Offset(30, 0), Offset(30, 0)]);
      expect(_pageLeft(tester), 0);
      await gesture.up();
      await tester.pumpAndSettle();
    });
  });

  group('會話欄抽屜', () {
    Widget drawer({required bool open, required Widget panel, required Widget content, VoidCallback? onClose}) => wrap(
      StatefulBuilder(
        builder: (context, setState) => TapDrawer(
          open: open,
          onOpen: () => setState(() => open = true),
          onClose: () => setState(() {
            open = false;
            onClose?.call();
          }),
          panel: panel,
          child: content,
        ),
      ),
      Brightness.light,
    );

    double panelLeft(WidgetTester tester) => tester.getTopLeft(find.byKey(const ValueKey('panel'))).dx;

    testWidgets('從左緣斜著拉出：底下的清單不上下捲', (tester) async {
      await phone(tester);
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        drawer(
          open: false,
          panel: const SizedBox.expand(key: ValueKey('panel')),
          content: _list(scroll),
        ),
      );
      final gesture = await tester.startGesture(const Offset(8, 300));
      await _steps(tester, gesture, const [Offset(14, 3), Offset(40, 40), Offset(40, 80), Offset(40, 80)]);
      // 拉出了 134（扣掉判斷方向的那一小段），清單沒動。
      expect(panelLeft(tester) + 340 * 1.02, inInclusiveRange(110, 140));
      expect(scroll.offset, 0);
      await gesture.up(timeStamp: const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(scroll.offset, 0);
    });

    testWidgets('左緣先上下捲：清單照常捲，抽屜不出來', (tester) async {
      await phone(tester);
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        drawer(
          open: false,
          panel: const SizedBox.expand(key: ValueKey('panel')),
          content: _list(scroll),
        ),
      );
      final gesture = await tester.startGesture(const Offset(8, 500));
      await _steps(tester, gesture, const [Offset(1, -14), Offset(2, -30), Offset(120, -10)]);
      expect(scroll.offset, greaterThan(30));
      expect(panelLeft(tester), lessThan(-340));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(panelLeft(tester), lessThan(-340));
    });

    testWidgets('打開時斜著往左推回：會話欄的清單不上下捲；先上下捲的不推回', (tester) async {
      await phone(tester);
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      var closed = 0;
      await tester.pumpWidget(
        drawer(
          open: true,
          panel: SizedBox.expand(key: const ValueKey('panel'), child: _list(scroll)),
          content: const SizedBox.expand(),
          onClose: () => closed++,
        ),
      );
      await tester.pumpAndSettle();
      var gesture = await tester.startGesture(const Offset(200, 400));
      await _steps(tester, gesture, const [Offset(-20, 4), Offset(-30, 40), Offset(-30, 80)]);
      expect(panelLeft(tester), lessThan(-40));
      expect(scroll.offset, 0);
      // 停住再放開：沒推過三分之一，彈回。
      await tester.pump(const Duration(milliseconds: 200));
      await gesture.up(timeStamp: const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(scroll.offset, 0);
      expect(closed, 0);
      expect(panelLeft(tester), 0);

      gesture = await tester.startGesture(const Offset(200, 500));
      await _steps(tester, gesture, const [Offset(-2, -20), Offset(-2, -30), Offset(-120, -10)]);
      expect(scroll.offset, greaterThan(30));
      expect(panelLeft(tester), 0);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(closed, 0);
    });
  });

  testWidgets('會話列往右斜著滑出動作：清單不上下捲', (tester) async {
    await phone(tester);
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    var open = false;
    await tester.pumpWidget(
      wrap(
        StatefulBuilder(
          builder: (context, setState) => ListView.builder(
            controller: scroll,
            itemCount: 60,
            itemBuilder: (_, index) => SwipeItem(
              actions: [SwipeAction(id: 'pin', label: '置顶', icon: TapIcon.x, tone: SwipeTone.brand, run: () {})],
              open: index == 3 && open,
              onOpen: (value) => setState(() => open = value),
              child: SizedBox(key: ValueKey('row-$index'), height: 44, child: Text('会话 $index')),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    final row = tester.getCenter(find.byKey(const ValueKey('row-3')));
    final gesture = await tester.startGesture(row);
    // 先往右移過 touch slop（列接手），之後越拖越往下。
    await _steps(tester, gesture, const [Offset(20, 3), Offset(30, 20), Offset(30, 30), Offset(4, 60)]);
    expect(tester.getTopLeft(find.byKey(const ValueKey('row-3'))).dx, greaterThan(30));
    expect(scroll.offset, 0);
    await gesture.up(timeStamp: const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(scroll.offset, 0);
  });
}
