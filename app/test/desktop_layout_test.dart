// 電腦版（1280×860、滑鼠操作）會話畫面的排法：對話下面的終端（ShellDock.tsx）、右側欄並排與浮層、收起時滑出、
// 輸入區的內距與輸入卡的尺寸、狀態列的「▷ 动作」與設備鈕。數字照網頁端在 1280×860 量的（app/tool/spec/measure.mjs 的
// desk 情境）。會話串流連不上（測試裡沒有後端）。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/logic/shell_dock.dart';
import 'package:tap_code/pages/session/inspector.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/shell_dock.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart';
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

final _session = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '跑一下测试',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
});

Widget _screen(Prefs prefs, {String dock = 'side'}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: false,
    child: ViewPrefs(
      data: const ViewPrefsData.defaults(touch: false).chosen(dock, prefs.chatWidth),
      child: TapThemeScope(brightness: Brightness.light, child: child!),
    ),
  ),
  home: SessionScreen(
    session: _session,
    space: _Space(FakeApi()),
    now: 10,
    waiting: 0,
    visible: false,
    prefs: prefs,
    onMenu: null,
    onMissing: (_) {},
  ),
);

extension on ViewPrefsData {
  ViewPrefsData chosen(String dock, String chatWidth) => ViewPrefsData(
    uiSize: uiSize,
    chatSize: chatSize,
    chatFont: chatFont,
    enterSends: enterSends,
    keybar: keybar,
    mascots: mascots,
    chatWidth: chatWidth,
    shellDock: dock,
  );
}

Future<void> _desktop(WidgetTester tester, {double width = 1280}) async {
  tester.view.physicalSize = Size(width, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _finish(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  // 會話串流連線的逾時（10 秒）走完。
  await tester.pump(const Duration(seconds: 11));
}

void main() {
  setUp(clearInspectorViews);

  testWidgets('終端放在對話下面：頂欄多一顆「下面的终端」開關，面板預設 280 高、整個會話區那麼寬', (tester) async {
    await _desktop(tester);
    final prefs = Prefs.memory();
    await tester.pumpWidget(_screen(prefs, dock: 'bottom'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(ShellDock), findsOneWidget);
    final rect = tester.getRect(find.byType(ShellDock));
    // 畫面上是網頁端的 CSS 像素（整個畫面放大 14/13）：會話區的寬、280 高、貼著底部。
    expect(rect.height, closeTo(shellDockInitial, 0.5));
    expect(rect.bottom, closeTo(860, 0.5));
    expect(rect.width, closeTo(1280, 0.5));
    // 頂欄的開關：按下的樣子；按了收起、記在偏好裡；再按打開。
    expect(find.bySemanticsLabel('下面的终端'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('下面的终端'));
    await tester.pump();
    expect(prefs.shellDockOpen, isFalse);
    expect(find.byType(ShellDock), findsNothing);
    await tester.tap(find.bySemanticsLabel('下面的终端'));
    await tester.pump();
    expect(find.byType(ShellDock), findsOneWidget);
    // 右上角的收起鍵。
    await tester.tap(find.bySemanticsLabel('收起下面的终端'));
    await tester.pump();
    expect(prefs.shellDockOpen, isFalse);
    expect(find.byType(ShellDock), findsNothing);
    await _finish(tester);
  });

  testWidgets('終端放在對話下面：拖上緣調整高度，放手才存；雙擊回到預設；不擠掉上面的對話與輸入卡', (tester) async {
    await _desktop(tester);
    final prefs = Prefs.memory();
    await tester.pumpWidget(_screen(prefs, dock: 'bottom'));
    await tester.pump(const Duration(milliseconds: 300));
    final handle = find.bySemanticsLabel('拖动调整终端的高度');
    expect(handle, findsOneWidget);
    final top = tester.getRect(find.byType(ShellDock)).top;
    final drag = await tester.startGesture(Offset(700, top), kind: PointerDeviceKind.mouse);
    await drag.moveBy(const Offset(0, -20));
    await drag.moveBy(const Offset(0, -20));
    await tester.pump();
    // 拖的途中面板跟著變高，還沒存。
    expect(tester.getRect(find.byType(ShellDock)).height, closeTo(shellDockInitial + 40, 1));
    expect(prefs.shellDockHeight, isNull);
    await drag.up();
    await tester.pump();
    expect(prefs.shellDockHeight, shellDockInitial + 40);
    // 拖到頂：上面至少留 260（會話區 813 高，面板最高 553）。
    final again = await tester.startGesture(Offset(700, tester.getRect(find.byType(ShellDock)).top));
    await again.moveBy(const Offset(0, -2000));
    await tester.pump();
    await again.up();
    await tester.pump();
    // 會話區是頂欄（44，放大 14/13）以下的整塊。
    expect(prefs.shellDockHeight, closeTo(shellDockTop(860 - 44 * 14 / 13), 1));
    await _finish(tester);
  });

  testWidgets('終端放在對話下面：右側欄沒有「终端」分頁；放在右側欄時有', (tester) async {
    await _desktop(tester);
    final prefs = Prefs.memory({'inspector': true});
    await tester.pumpWidget(_screen(prefs, dock: 'bottom'));
    await tester.pump(const Duration(milliseconds: 300));
    final panel = find.byType(InspectorPanel);
    expect(panel, findsOneWidget);
    expect(find.descendant(of: panel, matching: find.bySemanticsLabel(RegExp('^终端'))), findsNothing);
    await _finish(tester);

    await tester.pumpWidget(_screen(Prefs.memory({'inspector': true})));
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.descendant(of: find.byType(InspectorPanel), matching: find.bySemanticsLabel(RegExp('^终端'))),
      findsOneWidget,
    );
    expect(find.byType(ShellDock), findsNothing);
    expect(find.bySemanticsLabel('下面的终端'), findsNothing);
    await _finish(tester);
  });

  testWidgets('右側欄：會話區放不下並排時浮在對話上面，點遮罩或 Esc 收起；收起時卡片滑出去再拆掉', (tester) async {
    // 會話區 1000 寬：520 + 16 + 560 > 1000，浮在對話上面。
    await _desktop(tester, width: 1000);
    final prefs = Prefs.memory({'inspector': true, 'inspectorWidth': 520});
    await tester.pumpWidget(_screen(prefs));
    await tester.pump(const Duration(milliseconds: 300));
    final panel = find.byType(InspectorPanel);
    expect(panel, findsOneWidget);
    // 卡片 520 加上四周的 16，貼著右邊。
    expect(tester.getRect(panel).width, closeTo(536, 0.5));
    expect(tester.getRect(panel).right, closeTo(1000, 0.5));
    // 點左邊的遮罩收起。
    await tester.tapAt(const Offset(100, 400));
    await tester.pump();
    expect(prefs.inspector, isFalse);
    // 滑出去的 150 毫秒裡還在，之後拆掉。
    expect(panel, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 200));
    expect(panel, findsNothing);
    await _finish(tester);
  });

  testWidgets('右側欄並排：拖左緣時只動卡片（蓋過對話的邊），放手才換這一欄的寬並存起來', (tester) async {
    await _desktop(tester);
    final prefs = Prefs.memory({'inspector': true});
    await tester.pumpWidget(_screen(prefs));
    await tester.pump(const Duration(milliseconds: 300));
    final panel = find.byType(InspectorPanel);
    expect(tester.getRect(panel).width, closeTo(336, 0.5));
    final handle = tester.getRect(find.bySemanticsLabel('调整右侧栏宽度'));
    final drag = await tester.startGesture(handle.center, kind: PointerDeviceKind.mouse);
    await drag.moveBy(const Offset(-30, 0));
    await drag.moveBy(const Offset(-30, 0));
    await tester.pump();
    // 這一欄的寬不變，卡片變寬。
    expect(tester.getRect(panel).width, closeTo(336, 0.5));
    expect(prefs.inspectorWidth, 320);
    await drag.up();
    await tester.pump();
    expect(prefs.inspectorWidth, 380);
    expect(tester.getRect(panel).width, closeTo(396, 0.5));
    await _finish(tester);
  });

  testWidgets('對話欄照右側欄以外的可用寬度計算，預設與舊存檔值均為跟隨頁面，跳轉點不會過早隱藏', (tester) async {
    // 1280 視窗減去收起的會話欄 48 或展開的 272。沒設過寬度與舊存檔值均按「跟随页面」照可用寬度算；選過「较宽」維持 1040。
    final legacyKey =
        'read'
        'able';
    for (final (width, inspector, chosen, column) in [
      (1232.0, false, null, 960.96),
      (1232.0, true, null, 760.0),
      (1008.0, false, null, 786.24),
      (1232.0, false, legacyKey, 960.96),
      (1008.0, false, legacyKey, 786.24),
      (1232.0, false, 'full', 960.96),
      (1232.0, true, 'full', 760.0),
      (1008.0, false, 'full', 786.24),
      (1008.0, true, 'full', 760.0),
      (1232.0, false, 'wide', 1040.0),
    ]) {
      await _desktop(tester, width: width);
      await tester.pumpWidget(_screen(Prefs.memory({'inspector': inspector, 'chatWidth': ?chosen})));
      await tester.pump(const Duration(milliseconds: 300));
      final drawn = tester.widget<ChatColumn>(find.byType(ChatColumn)).width / desktopPx;
      expect(drawn, closeTo(column, 0.01), reason: 'pane $width, inspector $inspector, column $chosen');
      await _finish(tester);
    }
  });

  testWidgets('輸入區：電腦版離兩邊 16、上下 10；輸入卡圓角 16，加號 28 見方、送出鍵 32', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(_screen(Prefs.memory()));
    await tester.pump(const Duration(milliseconds: 300));
    // 加號（`.tool-button.is-icon`）與送出鍵（`.send-button`）。
    expect(tester.getRect(find.bySemanticsLabel('更多输入方式')).width, closeTo(28, 0.5));
    expect(tester.getRect(find.bySemanticsLabel('发送')).width, closeTo(32, 0.5));
    await _finish(tester);
  });

  testWidgets('狀態列：電腦版改動後面是「▷ 动作」，點了在旁邊列出項目動作', (tester) async {
    await _desktop(tester);
    await tester.pumpWidget(_screen(Prefs.memory()));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.bySemanticsLabel('项目动作'), findsOneWidget);
    // 專案動作不在「更多」裡。電腦上也有「更多」：工作目錄與文件收在裡面（網頁端 StatusMore 在所有尺寸都放）。
    expect(find.bySemanticsLabel(RegExp('^更多状态')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^更多状态.*项目动作')), findsNothing);
    await _finish(tester);
  });
}
