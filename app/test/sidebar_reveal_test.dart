// 會話欄換了正在看的會話之後，把那一列捲進看得到的地方（pages/sidebar.dart 的 _revealActive，
// 對應 web/src/Sidebar.tsx 的 `useEffect(…, [activeId])`）：
// - 那一列在下面看不到：捲到它的下緣離清單底端 8；在上面看不到：捲到它的上緣離清單頂端 8；已經看得到就不動。
// - 第一次畫出會話欄時也捲（網頁端的 effect 在掛上時也跑一次）；離得遠、還沒排出來的那一列一樣捲得到。
// - 電腦（1280×860、滑鼠，272 寬）與手機（340 寬的抽屜）都一樣；電腦上的 8 是 CSS 像素。
// - 捲過之後上面的段落長出來（「等你回应」多了一段）：看得到的那幾列留在原處（網頁端的 `.session-nav` 靠
//   瀏覽器的捲動錨定，App 照它做在 ui/scroll_anchor.dart）；在最上面時不補、錨點下面多的一列照樣往下推，跟網頁端一樣。
import 'dart:convert';

import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:flutter/rendering.dart' show RenderIndexedSemantics;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/scroll_anchor.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'test_now.dart';

int get _now => testNow;

/// 不連後端的 API：歷史對話、清單都是空的。
class _Api extends Api {
  _Api() : super('http://fake', 't');

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    final Object answer = path.startsWith('/history')
        ? {'items': const <Object>[]}
        : (path == '/projects' || path == '/sessions')
        ? const <Object>[]
        : const <String, Object>{};
    return jsonDecode(jsonEncode(answer)) as T;
  }
}

class _Space extends ServerSpace {
  _Space() : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _api = _Api();

  @override
  Api get api => _api;

  @override
  Future<void> refresh() async {}

  @override
  Future<void> reloadProjects() async {}
}

/// 「会话 [i]」：[minutes] 分鐘前開的（資料夾裡新的在上面），CLI 的狀態是 [state]，可選 [pinnedAt] 置頂。
Session _session(Object i, {double? minutes, String state = 'idle', int? pinnedAt}) {
  final at = _now - ((minutes ?? (i as int) + 1) * 60000).round();
  return Session.fromJson({
    'id': 's$i',
    'projectId': 'p1',
    'title': 'claude',
    'topic': '会话 $i',
    'agent': 'claude',
    'createdAt': at,
    'status': 'running',
    'pinnedAt': ?pinnedAt,
    'cli': {'state': state, 'since': at},
  });
}

/// 一個項目裡 [count] 個閒著的會話（「会话 0」最新，排在最上面）。
class _Workspace extends Workspace {
  _Workspace(int count) : super(Servers(MemoryStore())) {
    local
      ..capabilities = {'batch': true}
      ..loaded = true
      ..link = Link.online
      ..projects = [const Project(id: 'p1', name: 'web-app', path: '/srv/web-app')]
      ..sessions = [for (var i = 0; i < count; i++) _session(i)];
  }

  late final local = _Space();

  /// 換掉本機的會話清單（事件連線推來新的狀態）。
  void replace(List<Session> sessions) {
    local.sessions = sessions;
    notifyListeners();
  }

  @override
  List<ServerSpace> get spaces => [local];

  @override
  List<ServerSpace> get relays => const [];

  @override
  List<ServerSpace> get directs => const [];
}

/// 會話欄（電腦 272 寬、手機 340 寬的抽屜），正在看的照 [active]。
Future<void> _show(
  WidgetTester tester,
  _Workspace workspace,
  ValueNotifier<String> active, {
  bool desktop = true,
}) async {
  tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      builder: (context, child) => UiScale(
        touch: !desktop,
        child: TapThemeScope(brightness: Brightness.light, child: child!),
      ),
      home: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: desktop ? 272 * desktopPx : 340,
          child: Overlay(
            initialEntries: [
              OverlayEntry(
                builder: (context) => ValueListenableBuilder(
                  valueListenable: active,
                  builder: (context, id, _) => Sidebar(
                    workspace: workspace,
                    activeId: id,
                    openIds: {id},
                    onSelect: (_) {},
                    onClose: () {},
                    onNew: (_) {},
                    onMissing: (_) {},
                    prefs: Prefs.memory({'swipeHinted': true}),
                    mobile: !desktop,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  await _settle(tester);
}

/// 畫好、捲完（離得遠時要多畫一格把整份清單排出來）。
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump();
  }
}

/// 會話清單（捲動的那一塊）在畫面上的範圍。
Rect _list(WidgetTester tester) =>
    tester.getRect(find.descendant(of: find.byType(Sidebar), matching: find.byType(Scrollable)).first);

ScrollPosition _position(WidgetTester tester) => tester
    .state<ScrollableState>(find.descendant(of: find.byType(Sidebar), matching: find.byType(Scrollable)).first)
    .position;

Rect _row(WidgetTester tester, String title) => tester.getRect(find.bySemanticsLabel(title).first);

/// 兩個範圍一樣（浮點數的尾數不算）。
void _same(Rect actual, Rect expected) {
  expect(actual.top, closeTo(expected.top, 0.01));
  expect(actual.left, closeTo(expected.left, 0.01));
  expect(actual.size.height, closeTo(expected.size.height, 0.01));
  expect(actual.size.width, closeTo(expected.size.width, 0.01));
}

void main() {
  for (final desktop in [true, false]) {
    final name = desktop ? '電腦' : '手機';
    // 畫面上都是 8（電腦上是 CSS 像素，乘過 desktopPx 再放大 14/13）。
    const margin = 8.0;

    testWidgets('$name：換到下面看不到的那一列，捲到它的下緣離底 8；換回上面的，捲到它的上緣離頂 8', (tester) async {
      final active = ValueNotifier('s0');
      await _show(tester, _Workspace(40), active, desktop: desktop);
      expect(_position(tester).pixels, 0, reason: '最上面那一列本來就看得到，不動');
      active.value = 's30';
      await _settle(tester);
      final list = _list(tester);
      final row = _row(tester, '会话 30');
      expect(row.bottom, closeTo(list.bottom - margin, 0.5));
      // 已經看得到的：不動。
      final before = _position(tester).pixels;
      active.value = 's28';
      await _settle(tester);
      expect(_position(tester).pixels, before);
      // 換回最上面的：捲到它的上緣離頂 8。
      active.value = 's2';
      await _settle(tester);
      expect(_row(tester, '会话 2').top, closeTo(_list(tester).top + margin, 0.5));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('$name：第一次畫出會話欄就捲到正在看的那一列；離得很遠（還沒排出來）的一樣捲得到', (tester) async {
      final active = ValueNotifier('s119');
      await _show(tester, _Workspace(120), active, desktop: desktop);
      final list = _list(tester);
      final row = _row(tester, '会话 119');
      expect(row.bottom, closeTo(list.bottom - margin, 0.5));
      // 再換到最上面那一列（也離得很遠）：捲到它的上緣離頂 8（上面還有標題與資料夾那一列，不是捲到最頂）。
      active.value = 's0';
      await _settle(tester);
      expect(_row(tester, '会话 0').top, closeTo(_list(tester).top + margin, 0.5));
      await tester.pumpWidget(const SizedBox());
    });

    // 捲到正在看的那一列之後，上面的段落長出來時避免該列被擠到底部列下面。網頁端的 `.session-nav` 靠瀏覽器
    // 的捲動錨定留在原處（ui/scroll_anchor.dart）。
    testWidgets('$name：捲過之後上面多了「置顶」那一段：看得到的那幾列留在原處，同一格就到位', (tester) async {
      final workspace = _Workspace(40);
      final active = ValueNotifier('s30');
      await _show(tester, workspace, active, desktop: desktop);
      final row = _row(tester, '会话 30');
      final shown = _row(tester, '会话 20');
      expect(row.bottom, closeTo(_list(tester).bottom - margin, 0.5));
      final pixels = _position(tester).pixels;
      expect(pixels, greaterThan(0));
      // 置頂數個新會話：清單頂上多出「置顶」標題與數列（都在看得到的範圍上面），原檢視位置應由捲動錨定保持不跳動。
      workspace.replace([
        for (var i = 0; i < 40; i++) _session(i, state: i == 5 ? 'waiting' : 'idle'),
        _session('p1', minutes: 0.2, pinnedAt: _now),
        _session('p2', minutes: 0.1, pinnedAt: _now + 1),
      ]);
      await tester.pump();
      _same(_row(tester, '会话 30'), row);
      _same(_row(tester, '会话 20'), shown);
      expect(_position(tester).pixels, greaterThan(pixels + 40), reason: '捲動位置補上「置顶」的標題與置頂列');
      final anchor = tester.renderObject<RenderSliverScrollAnchor>(find.byType(SliverScrollAnchor)).anchor;
      expect(anchor, isNot(isA<RenderIndexedSemantics>()));
      _position(tester).jumpTo(0);
      await tester.pump();
      expect(find.text('置顶'), findsOneWidget);
      expect(find.text('待处理 1'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('$name：清單在最上面（捲動位置 0）時上面多了一段：各列照樣往下移（跟網頁端一樣）', (tester) async {
      final workspace = _Workspace(40);
      final active = ValueNotifier('s0');
      await _show(tester, workspace, active, desktop: desktop);
      expect(_position(tester).pixels, 0);
      final row = _row(tester, '会话 1');
      workspace.replace([
        for (var i = 0; i < 40; i++) _session(i),
        _session('p1', minutes: 0.2, pinnedAt: _now),
        _session('p2', minutes: 0.1, pinnedAt: _now + 1),
      ]);
      await tester.pump();
      expect(_position(tester).pixels, 0);
      expect(_row(tester, '会话 1').top, greaterThan(row.top + 40));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('$name：多出來的一列在看得到的範圍裡（正在看的那一列上面）：最上面那幾列不動，下面的往下推', (tester) async {
      final workspace = _Workspace(40);
      final active = ValueNotifier('s30');
      await _show(tester, workspace, active, desktop: desktop);
      final row = _row(tester, '会话 30');
      final shown = _row(tester, '会话 20');
      final pixels = _position(tester).pixels;
      // 新的會話「会话 24a」按名稱自然序排在「会话 24」與「会话 25」之間（錨點是看得到的最上面那一列，在它下面）。
      workspace.replace([for (var i = 0; i < 40; i++) _session(i), _session('24a', minutes: 25.5)]);
      await tester.pump();
      expect(_position(tester).pixels, pixels);
      _same(_row(tester, '会话 20'), shown);
      final added = _row(tester, '会话 24a');
      expect(_row(tester, '会话 30').top, closeTo(row.top + added.height, 0.01));
      await tester.pumpWidget(const SizedBox());
    });
  }
}
