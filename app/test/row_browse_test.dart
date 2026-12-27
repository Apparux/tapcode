// 按住會話欄左邊的記號上下滑翻看會話（lib/pages/row_browse.dart）：什麼時候算開始、放開才打開、怎麼取消、清單跟著捲，
// 以及正文頁上蓋的那一頁。
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/row_browse.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'pages_fakes.dart' show PagesApi, PagesWorkspace;

/// 會話欄 200 寬、一列 40 高，最上面留 20；右邊 600 是正文頁。
class _Board extends StatefulWidget {
  const _Board({super.key, required this.browse, required this.scroll, required this.onOpen});

  final RowBrowse browse;
  final ScrollController scroll;
  final ValueChanged<String> onOpen;

  @override
  State<_Board> createState() => _BoardState();
}

class _BoardState extends State<_Board> {
  final _rows = <String, BuildContext>{};
  var on = true;

  void change(VoidCallback change) => setState(change);

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.ltr,
    child: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: 200,
        child: RowBrowseArea(
          browse: on ? widget.browse : null,
          rows: _rows,
          lead: 40,
          scroll: widget.scroll,
          onOpen: widget.onOpen,
          child: ListView(
            controller: widget.scroll,
            children: [
              const SizedBox(height: 20),
              for (var at = 0; at < 30; at++)
                Container(
                  height: 40,
                  // 第 6 列往內縮（團隊成員那樣）
                  margin: EdgeInsets.only(left: at == 6 ? 30 : 0),
                  child: Builder(
                    builder: (context) {
                      _rows['s$at'] = context;
                      return Text('$at');
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}

void main() {
  late RowBrowse browse;
  late ScrollController scroll;
  late List<String> opened;
  late GlobalKey<_BoardState> board;

  Future<void> show(WidgetTester tester) async {
    browse = RowBrowse(null);
    scroll = ScrollController();
    opened = [];
    board = GlobalKey();
    addTearDown(browse.dispose);
    addTearDown(scroll.dispose);
    await tester.pumpWidget(_Board(key: board, browse: browse, scroll: scroll, onOpen: opened.add));
  }

  /// 第 [row] 列中間的高度。
  double middle(int row) => 20 + 40.0 * row + 20;

  testWidgets('按住記號往下滑：經過哪一列就看哪一列，放開才打開', (tester) async {
    await show(tester);
    final mouse = await tester.startGesture(Offset(12, middle(1)), kind: PointerDeviceKind.mouse);
    await mouse.moveBy(const Offset(0, 7));
    expect(browse.value, null, reason: '只是點一下的抖動不算');
    await mouse.moveTo(Offset(12, middle(2)));
    expect(browse.value, 's2');
    await mouse.moveTo(Offset(150, middle(4)));
    expect(browse.value, 's4', reason: '開始之後不必一直停在記號上');
    expect(opened, isEmpty);
    await mouse.up();
    expect(opened, ['s4']);
    expect(browse.value, null);
  });

  testWidgets('往內縮的列：按在它左邊的空白也算按著記號', (tester) async {
    await show(tester);
    final mouse = await tester.startGesture(Offset(12, middle(6)), kind: PointerDeviceKind.mouse);
    await mouse.moveTo(Offset(12, middle(7)));
    expect(browse.value, 's7');
    await mouse.moveTo(Offset(12, middle(6)));
    expect(browse.value, 's6');
    await mouse.up();
    expect(opened, ['s6']);
  });

  testWidgets('按在標題上、橫著拖、右鍵與觸控都不算翻看', (tester) async {
    await show(tester);
    Future<void> attempt(
      Offset from,
      Offset by, {
      PointerDeviceKind kind = PointerDeviceKind.mouse,
      int buttons = kPrimaryButton,
    }) async {
      final pointer = await tester.startGesture(from, kind: kind, buttons: buttons);
      await pointer.moveBy(by);
      expect(browse.value, null);
      await pointer.up();
      await tester.pump(const Duration(seconds: 1));
    }

    await attempt(Offset(90, middle(1)), const Offset(0, 80));
    await attempt(Offset(12, middle(1)), const Offset(60, 9));
    await attempt(Offset(12, middle(1)), const Offset(0, 80), buttons: kSecondaryButton);
    await attempt(Offset(12, middle(3)), const Offset(0, -80), kind: PointerDeviceKind.touch);
    expect(opened, isEmpty);
  });

  testWidgets('移出會話欄就回到原來的會話，移回來接著看；在外面放開不打開', (tester) async {
    await show(tester);
    final mouse = await tester.startGesture(Offset(12, middle(1)), kind: PointerDeviceKind.mouse);
    await mouse.moveTo(Offset(12, middle(3)));
    await mouse.moveTo(Offset(270, middle(3)));
    expect(browse.value, 's3', reason: '離開不到 80 還算在翻看');
    await mouse.moveTo(Offset(290, middle(3)));
    expect(browse.value, null);
    await mouse.moveTo(Offset(100, middle(5)));
    expect(browse.value, 's5');
    await mouse.moveTo(Offset(400, middle(5)));
    await mouse.up();
    expect(opened, isEmpty);
    expect(browse.value, null);
  });

  testWidgets('按 Esc 取消，這一次按住不再接著翻看', (tester) async {
    await show(tester);
    final mouse = await tester.startGesture(Offset(12, middle(1)), kind: PointerDeviceKind.mouse);
    await mouse.moveTo(Offset(12, middle(3)));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(browse.value, null);
    await mouse.moveTo(Offset(12, middle(4)));
    expect(browse.value, null);
    await mouse.up();
    expect(opened, isEmpty);
  });

  testWidgets('停在最下緣時清單跟著捲，看著的那一列也跟著換', (tester) async {
    await show(tester);
    final mouse = await tester.startGesture(Offset(12, middle(1)), kind: PointerDeviceKind.mouse);
    await mouse.moveTo(const Offset(12, 595));
    final before = browse.value;
    for (var at = 0; at < 30; at++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(scroll.offset, greaterThan(100));
    expect(browse.value, isNot(before));
    final last = browse.value!;
    await mouse.up();
    expect(opened, [last]);
    final stopped = scroll.offset;
    await tester.pump(const Duration(milliseconds: 200));
    expect(scroll.offset, stopped, reason: '放開後不再捲');
  });

  testWidgets('翻看到一半不能翻看了（例如開始選擇多個會話）：回到原來的會話', (tester) async {
    await show(tester);
    final mouse = await tester.startGesture(Offset(12, middle(1)), kind: PointerDeviceKind.mouse);
    await mouse.moveTo(Offset(12, middle(3)));
    board.currentState!.change(() => board.currentState!.on = false);
    await tester.pump();
    expect(browse.value, null);
    await mouse.up();
    expect(opened, isEmpty);
  });

  testWidgets('正文頁蓋上那個會話的最後一問一答，停一會兒才去讀；就是正在看的那一個時不蓋', (tester) async {
    Session session(String id, String name) => Session.fromJson({
      'id': id,
      'projectId': 'p1',
      'name': name,
      'agent': 'claude',
      'status': 'running',
      'createdAt': 0,
    });
    final workspace = PagesWorkspace(PagesApi({}), sessions: [session('a', '首页改版'), session('b', '修复登录')]);
    addTearDown(workspace.dispose);
    final pick = RowBrowse(null);
    addTearDown(pick.dispose);
    final changes = ValueNotifier(0);
    addTearDown(changes.dispose);
    final asked = <String>[];
    ({String? ask, String? reply})? known;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(size: Size(800, 600)),
          child: TapThemeScope(
            brightness: Brightness.light,
            child: UiScale(
              touch: false,
              child: RowBrowseStage(
                browse: pick,
                workspace: workspace,
                activeId: 'a',
                top: 46,
                digests: (changes: changes, of: (_) => known, request: (session) => asked.add(session.id)),
                child: const Text('原来的会话'),
              ),
            ),
          ),
        ),
      ),
    );
    pick.value = 'a';
    await tester.pump();
    expect(find.text('松开打开 · 移回页面取消'), findsNothing);

    pick.value = 'b';
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.text('修复登录'), findsOneWidget);
    expect(asked, isEmpty, reason: '快速滑過的不讀');
    pick.value = 'a';
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(asked, isEmpty);

    pick.value = 'b';
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 130));
    expect(asked, ['b']);
    known = (ask: '登录后跳回哪里？', reply: '跳回登录前的页面。');
    changes.value++;
    await tester.pump();
    expect(find.text('登录后跳回哪里？'), findsOneWidget);
    expect(find.text('跳回登录前的页面。'), findsOneWidget);

    pick.value = null;
    await tester.pump();
    expect(find.text('修复登录'), findsNothing);
    expect(find.text('原来的会话'), findsOneWidget);
  });
}
