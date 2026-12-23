// 手機頂欄的標題左右滑換會話（pages/session/swipe_title.dart）：標題跟著手指走、相鄰的標題從另一邊跟進來；放手照距離
// 與速度切過去或彈回；以上下為主、從螢幕邊緣開始、滑鼠都不算，判定為左右滑之後外層不上下捲；只有一個會話時越拉越緊、
// 不切換；減少動態效果時只淡出、放手就切換。位置跟網頁端量的 swipe 情境比（app/tool/spec/measure.mjs，402 寬的手機），
// 淺色、深色的截圖是往左拉 90 停住的樣子。
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/title_swipe.dart';
import 'package:tap_code/logic/session_order.dart';
import 'package:tap_code/pages/session/swipe_title.dart';
import 'package:tap_code/pages/session/topbar.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/glyph.dart';

import 'golden_tones.dart';
import 'login_test.dart' show phone, wrap;
import 'new_draft_test.dart' show FakeWorkspace;

Session _session(String id, String name) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': 'web-app · Claude Code',
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'createdAt': 0,
  'status': 'running',
  'exitCode': null,
  'name': name,
});

final _prev = _session('a', '上一个会话');
final _next = _session('c', '下一个会话');
const _projects = [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];

class _Harness {
  _Harness({this.neighbours = (prev: null, next: null)});

  final Neighbours neighbours;

  /// 切到了哪些會話、問了幾次相鄰的會話。
  final went = <String>[];
  var asked = 0;

  /// [field]：頂欄底下多一個輸入框（看換過去時焦點怎麼樣）。
  Widget build({Brightness brightness = Brightness.light, bool still = false, bool menu = true, FocusNode? field}) =>
      wrap(
        Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: still),
            child: Align(
              alignment: Alignment.topCenter,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _topbar(context, menu: menu),
                  if (field != null) Material(child: TextField(focusNode: field)),
                ],
              ),
            ),
          ),
        ),
        brightness,
      );

  Widget _topbar(BuildContext context, {required bool menu}) => RepaintBoundary(
    key: const ValueKey('topbar'),
    child: ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: Topbar(
        title: '当前会话',
        state: GlyphState.running,
        link: Link.online,
        subtitle: 'web-app · claude',
        waiting: 0,
        onMenu: menu ? () {} : null,
        onInspector: () {},
        onMore: () {},
        view: StageView.chat,
        onView: (_) {},
        swipe: (
          id: 'b',
          nav: TopbarNav(
            neighbours: (_) {
              asked++;
              return neighbours;
            },
            projects: _projects,
            go: went.add,
          ),
        ),
      ),
    ),
  );
}

/// 標題（或相鄰標題）那一行字的左緣。
double _left(WidgetTester tester, String text) => tester.getTopLeft(find.text(text)).dx;

/// 標題的字從 37.6 開始（左右各留 2、選單鈕 31.6、隔 2、標題左邊留 2；狀態點已併入副標行前）。
const _rest = 37.6;

/// 在標題上按住，一步 6 慢慢往旁邊拉 [dx]（跟 measure.mjs 的 swipe 情境一樣），還沒放開。
Future<TestGesture> _drag(WidgetTester tester, double dx, {Offset from = const Offset(150, 22)}) async {
  final gesture = await tester.startGesture(from);
  final steps = (dx.abs() / 6).round();
  for (var i = 1; i <= steps; i++) {
    await gesture.moveTo(from + Offset(dx * i / steps, 0));
    await tester.pump(const Duration(milliseconds: 16));
  }
  return gesture;
}

void main() {
  for (final brightness in lightOnly) {
    testWidgets('往左拉到一半：標題跟著手指，下一個會話的標題從右邊跟進來（${brightness.name}）', (tester) async {
      await phone(tester);
      final h = _Harness(neighbours: (prev: _prev, next: _next));
      await tester.pumpWidget(h.build(brightness: brightness));
      final gesture = await _drag(tester, -90);
      await expectLater(
        find.byKey(const ValueKey('topbar')),
        matchesGoldenFile('goldens/title_swipe_${brightness.name}.png'),
      );
      await gesture.up();
      await tester.pumpAndSettle();
    });
  }

  testWidgets('標題與右邊一組按鈕：對齊、不重疊且維持固定間距', (tester) async {
    await phone(tester);
    await tester.pumpWidget(_Harness().build());
    expect(_left(tester, '当前会话'), closeTo(_rest, 0.1));
    // 第二行在整合狀態／連線點（8）與間隔（6）後面。
    expect(_left(tester, 'web-app · claude'), closeTo(51.6, 0.1));
    // 舊預期寫死退役 React 網頁無邊框時的絕對座標 270.9；dd2994b5 為 _ViewToggle 加上 1px 邊框後寬度增加 2px（左移至 268.8）。
    // 改為檢查相對排版：標題區右緣與右側按鈕組不重疊並維持 2px 間距，三顆按鈕依序緊接排列、垂直置中對齊，最右按鈕距視窗右緣 2px。
    final titleRect = tester.getRect(find.byType(SwipeTitle));
    final toggle = tester.getRect(find.bySemanticsLabel('显示方式'));
    final inspector = tester.getRect(find.bySemanticsLabel('打开右侧栏（详情、改动、文件、Git、终端）'));
    final more = tester.getRect(find.bySemanticsLabel('更多操作'));
    expect(toggle.left - titleRect.right, closeTo(2, 0.5));
    expect(inspector.left, closeTo(toggle.right, 0.5));
    expect(more.left, closeTo(inspector.right, 0.5));
    expect(402 - more.right, closeTo(2, 0.5));
    expect(inspector.center.dy, closeTo(toggle.center.dy, 0.5));
    expect(more.center.dy, closeTo(toggle.center.dy, 0.5));
  });

  testWidgets('拉過標題寬度的 28% 停住放開：彈簧滑過去，相鄰的標題停在標題的位置才換過去', (tester) async {
    await phone(tester);
    final h = _Harness(neighbours: (prev: _prev, next: _next));
    await tester.pumpWidget(h.build());
    // 舊預期寫死無邊框時的標題內容寬度 231.2；_ViewToggle 加 1px 邊框後 SwipeTitle 寬度縮減 2px（扣掉左側留白 2 為 229.2）。
    // 以實際渲染的 SwipeTitle 寬度驗證相鄰標題位於「當前標題左緣 + (SwipeTitle 寬度 - 左側留白 2) + titleGap 28」的相對位置。
    final innerTitleWidth = tester.getSize(find.byType(SwipeTitle)).width - 2;
    final gesture = await _drag(tester, -90);
    // 扣掉判斷方向的那 10：標題往左 80；下一個會話的標題在它右邊，隔一個標題內容寬度加 28。
    expect(_left(tester, '当前会话'), closeTo(_rest - 80, 0.1));
    expect(_left(tester, '下一个会话'), closeTo(_rest - 80 + innerTitleWidth + 28, 0.2));
    expect(find.text('上一个会话'), findsOneWidget);
    expect(h.asked, 1);
    // 停住再放開：只照距離。放開後的第一格是彈簧的起點。
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(h.went, isEmpty);
    expect(_left(tester, '下一个会话'), inExclusiveRange(_rest, _rest - 80 + innerTitleWidth + 28));
    // 約 0.2 秒到位（網頁端 200 毫秒的過場），到了才換過去。
    await tester.pump(const Duration(milliseconds: 200));
    expect(h.went, ['c']);
    // 這裡沒有真的換會話：換過去之後標題放回原位，相鄰的標題收掉。
    await tester.pumpAndSettle();
    expect(_left(tester, '当前会话'), closeTo(_rest, 0.1));
    expect(find.text('下一个会话'), findsNothing);
  });

  testWidgets('落地前一格：相鄰的標題停在標題原本的位置', (tester) async {
    await phone(tester);
    final h = _Harness(neighbours: (prev: _prev, next: _next));
    await tester.pumpWidget(h.build());
    final gesture = await _drag(tester, -90);
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    // 一格一格走，記下換過去之前最後一格相鄰標題的位置。
    var last = double.nan;
    for (var i = 0; i < 40 && h.went.isEmpty; i++) {
      last = _left(tester, '下一个会话');
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(h.went, ['c']);
    expect(last, closeTo(_rest, 1));
  });

  testWidgets('輸入框有焦點時：彈回不動焦點，換過去時收起鍵盤（網頁端換走的會話藏起來，輸入框失去焦點）', (tester) async {
    await phone(tester);
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final h = _Harness(neighbours: (prev: _prev, next: _next));
    await tester.pumpWidget(h.build(field: focus));
    focus.requestFocus();
    await tester.pump();
    expect(focus.hasFocus, isTrue);
    final small = await _drag(tester, -30);
    await tester.pump(const Duration(milliseconds: 300));
    await small.up();
    await tester.pumpAndSettle();
    expect(h.went, isEmpty);
    expect(focus.hasFocus, isTrue);
    final gesture = await _drag(tester, -90);
    expect(focus.hasFocus, isTrue);
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(h.went, ['c']);
    expect(focus.hasFocus, isFalse);
  });

  testWidgets('拉一點點就停住放開：彈回去，不換會話', (tester) async {
    await phone(tester);
    final h = _Harness(neighbours: (prev: _prev, next: _next));
    await tester.pumpWidget(h.build());
    final gesture = await _drag(tester, -50);
    expect(_left(tester, '当前会话'), closeTo(_rest - 40, 0.1));
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(h.went, isEmpty);
    expect(_left(tester, '当前会话'), closeTo(_rest, 0.1));
    expect(find.text('下一个会话'), findsNothing);
  });

  testWidgets('往右快速一甩：拉得不多也換到上一個', (tester) async {
    await phone(tester);
    final h = _Harness(neighbours: (prev: _prev, next: _next));
    await tester.pumpWidget(h.build());
    await tester.flingFrom(const Offset(150, 22), const Offset(50, 0), 1500);
    await tester.pumpAndSettle();
    expect(h.went, ['a']);
  });

  testWidgets('往左拉過去又拉回來再放開：回到原來的會話', (tester) async {
    await phone(tester);
    final h = _Harness(neighbours: (prev: _prev, next: _next));
    await tester.pumpWidget(h.build());
    final gesture = await _drag(tester, -120);
    for (var x = 30.0; x <= 145; x += 5) {
      await gesture.moveTo(Offset(x, 22));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(h.went, isEmpty);
    expect(_left(tester, '当前会话'), closeTo(_rest, 0.1));
  });

  testWidgets('以上下為主的滑動不算', (tester) async {
    await phone(tester);
    final h = _Harness(neighbours: (prev: _prev, next: _next));
    await tester.pumpWidget(h.build());
    await tester.timedDragFrom(const Offset(150, 22), const Offset(-30, 60), const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(h.asked, 0);
    expect(h.went, isEmpty);
    expect(_left(tester, '当前会话'), closeTo(_rest, 0.1));
  });

  testWidgets('一次手勢只走一個方向：判定為左右滑之後外層不上下捲；先上下捲的標題不動', (tester) async {
    await phone(tester);
    final h = _Harness(neighbours: (prev: _prev, next: _next));
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    // 頂欄放在上下捲的區塊裡（App 裡頂欄不在捲動區裡，這裡看競技場：標題勝出時其他手勢退出）。
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => SingleChildScrollView(
            controller: scroll,
            child: Column(children: [h._topbar(context, menu: true), const SizedBox(height: 2000)]),
          ),
        ),
        Brightness.light,
      ),
    );
    var gesture = await tester.startGesture(const Offset(150, 22));
    for (final move in const [Offset(-14, 3), Offset(-20, -30), Offset(-20, -40)]) {
      await gesture.moveBy(move);
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(_left(tester, '当前会话'), closeTo(_rest - 44, 0.5));
    expect(scroll.offset, 0);
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(scroll.offset, 0);
    expect(h.went, isEmpty);

    gesture = await tester.startGesture(const Offset(150, 22));
    for (final move in const [Offset(-1, -14), Offset(-2, -30), Offset(-2, -30), Offset(-100, -5)]) {
      await gesture.moveBy(move);
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(scroll.offset, greaterThan(20));
    expect(h.asked, 1);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(h.went, isEmpty);
  });

  testWidgets('從螢幕邊緣開始的不算（那裡是拉出會話欄的手勢）', (tester) async {
    await phone(tester);
    // 沒有選單鈕時標題從 12 開始：按在 18（邊緣 24 以內）的不算，按在 60 的照常。
    final h = _Harness(neighbours: (prev: _prev, next: _next));
    await tester.pumpWidget(h.build(menu: false));
    final rest = _left(tester, '当前会话');
    await tester.timedDragFrom(const Offset(18, 22), const Offset(150, 0), const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(h.asked, 0);
    expect(h.went, isEmpty);
    expect(_left(tester, '当前会话'), closeTo(rest, 0.1));
    await tester.timedDragFrom(const Offset(60, 22), const Offset(150, 0), const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(h.went, ['a']);
  });

  testWidgets('滑鼠拖動不算（只認觸控）', (tester) async {
    await phone(tester);
    final h = _Harness(neighbours: (prev: _prev, next: _next));
    await tester.pumpWidget(h.build());
    final gesture = await tester.startGesture(const Offset(150, 22), kind: PointerDeviceKind.mouse);
    for (var i = 1; i <= 20; i++) {
      await gesture.moveTo(Offset(150 - 6.0 * i, 22));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(_left(tester, '当前会话'), closeTo(_rest, 0.1));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(h.asked, 0);
    expect(h.went, isEmpty);
  });

  testWidgets('只有一個會話：越拉越緊、放手彈回，不換會話', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(h.build());
    final gesture = await _drag(tester, -90);
    // 拉了 80，標題只走 80 / (1 + 80 / 60)（網頁端同一個算法）。
    expect(_left(tester, '当前会话'), closeTo(_rest - 80 / (1 + 80 / 60), 0.1));
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(h.asked, 1);
    expect(h.went, isEmpty);
    expect(_left(tester, '当前会话'), closeTo(_rest, 0.1));
  });

  testWidgets('彈回的途中又按住：停在那裡；沒拉就放開時照位置走完', (tester) async {
    await phone(tester);
    final h = _Harness(neighbours: (prev: _prev, next: _next));
    await tester.pumpWidget(h.build());
    final first = await _drag(tester, -50);
    await tester.pump(const Duration(milliseconds: 300));
    await first.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    final caught = _left(tester, '当前会话');
    expect(caught, inExclusiveRange(_rest - 40, _rest));
    final second = await tester.startGesture(const Offset(150, 22));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_left(tester, '当前会话'), closeTo(caught, 0.01));
    await second.up();
    await tester.pumpAndSettle();
    expect(h.went, isEmpty);
    expect(_left(tester, '当前会话'), closeTo(_rest, 0.1));
  });

  testWidgets('減少動態效果：標題不移動、只淡出，放手就換過去', (tester) async {
    await phone(tester);
    final h = _Harness(neighbours: (prev: _prev, next: _next));
    await tester.pumpWidget(h.build(still: true));
    final gesture = await _drag(tester, -90);
    expect(_left(tester, '当前会话'), closeTo(_rest, 0.1));
    expect(find.text('下一个会话'), findsNothing);
    final fade = tester.widget<Opacity>(find.ancestor(of: find.text('当前会话'), matching: find.byType(Opacity)).first);
    expect(fade.opacity, closeTo(0.6, 1e-9));
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pump();
    expect(h.went, ['c']);
  });

  testWidgets('會話欄收起資料夾時記在工作區給的那一份：頂欄的左右滑照它跳過收起的資料夾', (tester) async {
    await phone(tester);
    final workspace = FakeWorkspace();
    workspace.space.sessions = [_prev, _next];
    final NavFolds folds = (collapsed: <String>{}, endedOpen: <String>{});
    await tester.pumpWidget(
      wrap(
        Sidebar(
          workspace: workspace,
          activeId: null,
          openIds: const {},
          onSelect: (_) {},
          onClose: () {},
          onNew: (_) {},
          onMissing: (_) {},
          folds: folds,
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.bySemanticsLabel('web-app'));
    await tester.pump();
    expect(folds.collapsed, {'p1'});
    final order = navOrder(
      NavState(
        sessions: workspace.sessions,
        projects: workspace.projects,
        activeId: null,
        collapsed: [...folds.collapsed],
        endedOpen: [...folds.endedOpen],
      ),
    );
    expect(neighboursOf(order, 'a'), (prev: null, next: null));
    // 會話欄的時鐘停下來。
    await tester.pumpWidget(const SizedBox());
  });
}
